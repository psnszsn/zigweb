//! Closes connections whose deadline has passed. A client that stops sending
//! its request, or stops reading the response, otherwise holds its handler
//! (and whatever the handler acquired, such as a database slot) forever.
//!
//! Each connection registers an `Entry` and moves its deadline as it goes
//! (waiting for a request, then serving it). `run` checks every `tick` and
//! shuts down the socket of each expired entry. Shutting a socket down
//! wakes a read or write blocked on it, which then fails, so the handler
//! unwinds through its usual error path.
//!
//!     var entry: Watchdog.Entry = .{ .stream = stream };
//!     watchdog.watch(io, &entry, idle_timeout);
//!     defer watchdog.unwatch(io, &entry);
const Watchdog = @This();

const std = @import("std");
const Io = std.Io;
const net = Io.net;

mutex: Io.Mutex = .init,
entries: std.DoublyLinkedList = .{},

pub const Entry = struct {
    stream: net.Stream,
    deadline: Io.Timestamp = undefined,
    node: std.DoublyLinkedList.Node = .{},

    /// Whether the deadline has passed. Only the connection that owns the
    /// entry may ask, since only it moves the deadline. A handler blocked on
    /// something other than the socket (such as a full database pool) isn't
    /// woken by the shutdown, so check before starting work that has effects.
    pub fn expired(entry: *const Entry, io: Io) bool {
        return entry.deadline.compare(.lte, Io.Clock.awake.now(io));
    }
};

/// Starts watching `entry`, which must stay alive until `unwatch`.
pub fn watch(w: *Watchdog, io: Io, entry: *Entry, timeout: Io.Duration) void {
    w.mutex.lockUncancelable(io);
    defer w.mutex.unlock(io);
    entry.deadline = Io.Clock.awake.now(io).addDuration(timeout);
    w.entries.append(&entry.node);
}

/// Moves the deadline to `timeout` from now. Fails if the current deadline
/// has already passed: `run` may have shut the socket down already, and a
/// read can still return bytes that were buffered before that, so a request
/// that arrives this way must not start with a fresh deadline.
pub fn extend(w: *Watchdog, io: Io, entry: *Entry, timeout: Io.Duration) error{Timeout}!void {
    w.mutex.lockUncancelable(io);
    defer w.mutex.unlock(io);
    const now = Io.Clock.awake.now(io);
    if (entry.deadline.compare(.lte, now)) return error.Timeout;
    entry.deadline = now.addDuration(timeout);
}

/// Must come before the stream is closed: once the descriptor is closed it
/// can be reused by another connection, which `run` must not shut down.
pub fn unwatch(w: *Watchdog, io: Io, entry: *Entry) void {
    w.mutex.lockUncancelable(io);
    defer w.mutex.unlock(io);
    w.entries.remove(&entry.node);
}

/// Runs until canceled.
pub fn run(w: *Watchdog, io: Io, tick: Io.Duration) Io.Cancelable!void {
    while (true) {
        try io.sleep(tick, .awake);
        try w.expire(io);
    }
}

fn expire(w: *Watchdog, io: Io) Io.Cancelable!void {
    w.mutex.lockUncancelable(io);
    defer w.mutex.unlock(io);
    const now = Io.Clock.awake.now(io);
    var it = w.entries.first;
    while (it) |node| : (it = node.next) {
        const entry: *Entry = @alignCast(@fieldParentPtr("node", node));
        if (entry.deadline.compare(.gt, now)) continue;
        entry.stream.shutdown(io, .both) catch |err| switch (err) {
            // Delivered only once: swallowing it would keep `run` going and
            // hang whoever is canceling it.
            error.Canceled => return error.Canceled,
            // Already shut down by the peer or by an earlier tick.
            else => {},
        };
    }
}

const TestPair = struct {
    listener: net.Server,
    client: net.Stream,
    conn: net.Stream,

    fn init(p: *TestPair, io: Io) !void {
        var address: net.IpAddress = .{ .ip4 = .loopback(0) };
        p.listener = try address.listen(io, .{});
        errdefer p.listener.deinit(io);
        p.client = try p.listener.socket.address.connect(io, .{ .mode = .stream });
        errdefer p.client.close(io);
        p.conn = try p.listener.accept(io);
    }

    fn deinit(p: *TestPair, io: Io) void {
        p.conn.close(io);
        p.client.close(io);
        p.listener.deinit(io);
    }
};

/// Lets the server side block, then expires its entry. If that doesn't
/// unblock it within a second, shuts the server side down itself and
/// records that, so a broken watchdog fails the test instead of hanging it.
/// (Shutting the client down wouldn't do: a write blocked on a peer that
/// stopped reading stays blocked.)
fn expireLater(w: *Watchdog, io: Io, entry: *Entry, fell_back: *bool) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(50), .awake);
    w.mutex.lockUncancelable(io);
    entry.deadline = Io.Clock.awake.now(io);
    w.mutex.unlock(io);
    try w.expire(io);
    try io.sleep(.fromSeconds(1), .awake);
    fell_back.* = true;
    entry.stream.shutdown(io, .both) catch {};
}

test "expiring a connection wakes its blocked read" {
    const t = std.testing;
    const io = t.io;
    var p: TestPair = undefined;
    try p.init(io);
    defer p.deinit(io);

    var w: Watchdog = .{};
    var entry: Entry = .{ .stream = p.conn };
    w.watch(io, &entry, .fromSeconds(60));
    defer w.unwatch(io, &entry);

    var fell_back = false;
    var group: Io.Group = .init;
    defer group.cancel(io);
    group.concurrent(io, expireLater, .{ &w, io, &entry, &fell_back }) catch return error.SkipZigTest;

    // The client never sends: only the shutdown can end this read.
    var buf: [16]u8 = undefined;
    var reader = p.conn.reader(io, &buf);
    const got = reader.interface.takeByte();
    group.cancel(io); // joins the helper before reading `fell_back`
    try t.expect(!fell_back);
    try t.expectError(error.EndOfStream, got);
}

test "expiring a connection wakes its blocked write" {
    const t = std.testing;
    const io = t.io;
    var p: TestPair = undefined;
    try p.init(io);
    defer p.deinit(io);

    var w: Watchdog = .{};
    var entry: Entry = .{ .stream = p.conn };
    w.watch(io, &entry, .fromSeconds(60));
    defer w.unwatch(io, &entry);

    var fell_back = false;
    var group: Io.Group = .init;
    defer group.cancel(io);
    group.concurrent(io, expireLater, .{ &w, io, &entry, &fell_back }) catch return error.SkipZigTest;

    // The client never reads: once the socket buffers fill, writes block.
    const chunk: [64 * 1024]u8 = @splat('x');
    var cw = p.conn.writer(io, &.{});
    while (true) cw.interface.writeAll(&chunk) catch break;
    group.cancel(io); // joins the helper before reading `fell_back`
    try t.expect(!fell_back);
    // Writing after our own shutdown, not a reset from the peer.
    try t.expectEqual(@as(?net.Stream.Writer.Error, error.SocketUnconnected), cw.err);
}

test "a connection whose deadline keeps moving stays open" {
    const t = std.testing;
    const io = t.io;
    var p: TestPair = undefined;
    try p.init(io);
    defer p.deinit(io);

    var w: Watchdog = .{};
    var entry: Entry = .{ .stream = p.conn };
    w.watch(io, &entry, .fromMilliseconds(200));
    defer w.unwatch(io, &entry);

    // Fifteen ticks span 300ms, past the first 200ms deadline; each renewal
    // still has 180ms of slack for a slow runner.
    for (0..15) |_| {
        try io.sleep(.fromMilliseconds(20), .awake);
        try w.extend(io, &entry, .fromMilliseconds(200));
        try w.expire(io);
    }
    try t.expect(!entry.expired(io));

    var cw = p.client.writer(io, &.{});
    try cw.interface.writeAll("x");
    var buf: [16]u8 = undefined;
    var reader = p.conn.reader(io, &buf);
    try t.expectEqual(@as(u8, 'x'), try reader.interface.takeByte());
}

test "run stops when canceled while expired entries remain" {
    const t = std.testing;
    const io = t.io;
    var p: TestPair = undefined;
    try p.init(io);
    defer p.deinit(io);

    var w: Watchdog = .{};
    var entry: Entry = .{ .stream = p.conn };
    w.watch(io, &entry, .zero);
    defer w.unwatch(io, &entry);

    // Every tick shuts the same socket down again, so cancellation often
    // lands inside `shutdown` rather than `sleep`.
    for (0..50) |_| {
        var group: Io.Group = .init;
        group.concurrent(io, run, .{ &w, io, .fromMicroseconds(10) }) catch return error.SkipZigTest;
        try io.sleep(.fromMicroseconds(300), .awake);
        group.cancel(io);
    }
}

test "an entry past its deadline can't be extended" {
    const t = std.testing;
    const io = t.io;
    var p: TestPair = undefined;
    try p.init(io);
    defer p.deinit(io);

    var w: Watchdog = .{};
    var entry: Entry = .{ .stream = p.conn };
    w.watch(io, &entry, .zero);
    defer w.unwatch(io, &entry);
    try t.expectError(error.Timeout, w.extend(io, &entry, .fromSeconds(60)));
    try t.expect(entry.expired(io));
}
