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
};

/// Starts watching `entry`, which must stay alive until `unwatch`.
pub fn watch(w: *Watchdog, io: Io, entry: *Entry, timeout: Io.Duration) void {
    w.mutex.lockUncancelable(io);
    defer w.mutex.unlock(io);
    entry.deadline = Io.Clock.awake.now(io).addDuration(timeout);
    w.entries.append(&entry.node);
}

/// Moves the deadline to `timeout` from now.
pub fn extend(w: *Watchdog, io: Io, entry: *Entry, timeout: Io.Duration) void {
    w.mutex.lockUncancelable(io);
    defer w.mutex.unlock(io);
    entry.deadline = Io.Clock.awake.now(io).addDuration(timeout);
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
        w.expire(io);
    }
}

fn expire(w: *Watchdog, io: Io) void {
    w.mutex.lockUncancelable(io);
    defer w.mutex.unlock(io);
    const now = Io.Clock.awake.now(io);
    var it = w.entries.first;
    while (it) |node| : (it = node.next) {
        const entry: *Entry = @alignCast(@fieldParentPtr("node", node));
        if (entry.deadline.compare(.gt, now)) continue;
        // Already shut down by the peer or by an earlier tick: nothing to do.
        entry.stream.shutdown(io, .both) catch {};
    }
}

test "an expired connection's blocked read returns" {
    const t = std.testing;
    const io = t.io;

    var address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const conn = try listener.accept(io);
    defer conn.close(io);

    var w: Watchdog = .{};
    var entry: Entry = .{ .stream = conn };
    w.watch(io, &entry, .fromMilliseconds(20));
    defer w.unwatch(io, &entry);

    var group: Io.Group = .init;
    defer group.cancel(io);
    group.concurrent(io, run, .{ &w, io, .fromMilliseconds(5) }) catch return error.SkipZigTest;

    // The client never sends: without the watchdog this read blocks forever.
    var buf: [16]u8 = undefined;
    var reader = conn.reader(io, &buf);
    try t.expectError(error.EndOfStream, reader.interface.takeByte());
}

test "a connection whose deadline keeps moving stays open" {
    const t = std.testing;
    const io = t.io;

    var address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const conn = try listener.accept(io);
    defer conn.close(io);

    var w: Watchdog = .{};
    var entry: Entry = .{ .stream = conn };
    w.watch(io, &entry, .fromMilliseconds(50));
    defer w.unwatch(io, &entry);

    for (0..5) |_| {
        try io.sleep(.fromMilliseconds(20), .awake);
        w.extend(io, &entry, .fromMilliseconds(50));
        w.expire(io);
    }

    var cw = client.writer(io, &.{});
    try cw.interface.writeAll("x");
    var buf: [16]u8 = undefined;
    var reader = conn.reader(io, &buf);
    try t.expectEqual(@as(u8, 'x'), try reader.interface.takeByte());
}

test "an expired connection's blocked write returns" {
    const t = std.testing;
    const io = t.io;

    var address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const conn = try listener.accept(io);
    defer conn.close(io);

    var w: Watchdog = .{};
    var entry: Entry = .{ .stream = conn };
    w.watch(io, &entry, .fromMilliseconds(20));
    defer w.unwatch(io, &entry);

    var group: Io.Group = .init;
    defer group.cancel(io);
    group.concurrent(io, run, .{ &w, io, .fromMilliseconds(5) }) catch return error.SkipZigTest;

    // The client never reads: once the socket buffers fill, writes block.
    const chunk: [64 * 1024]u8 = @splat('x');
    var cw = conn.writer(io, &.{});
    while (true) cw.interface.writeAll(&chunk) catch break;
    try t.expect(cw.err != null);
}
