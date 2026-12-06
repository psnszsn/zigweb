const std = @import("std");
const Io = std.Io;
const Html = @import("Html.zig");

const log = std.log.scoped(.server);

/// Full-page HTML. `Vary: Cookie` because the body depends on session.
pub const html_page_headers: std.http.Server.Request.RespondOptions = .{
    .extra_headers = &.{
        .{ .name = "content-type", .value = "text/html; charset=utf-8" },
        .{ .name = "cache-control", .value = "no-store, no-cache, must-revalidate" },
        .{ .name = "pragma", .value = "no-cache" },
        .{ .name = "vary", .value = "Cookie" },
    },
};

/// HTMX partial swap response.
pub const html_partial_headers: std.http.Server.Request.RespondOptions = .{
    .extra_headers = &.{
        .{ .name = "content-type", .value = "text/html; charset=utf-8" },
        .{ .name = "cache-control", .value = "no-store" },
    },
};

/// Streaming HTML response with an owned write buffer. Self-referential
/// (`body_writer.writer.buffer` aliases `self.buffer`), so MUST be
/// initialized in place via `init(&self, ...)`.
pub const Response = struct {
    buffer: [8192]u8 = undefined,
    body_writer: std.http.BodyWriter = undefined,

    pub fn init(
        self: *Response,
        request: *std.http.Server.Request,
        options: std.http.Server.Request.RespondStreamingOptions,
    ) !void {
        var opts = options;
        // Called first, unconditionally: it also drops a pending 100 Continue.
        const keep_alive = keepAliveOverUnreadBody(request);
        opts.respond_options.keep_alive = opts.respond_options.keep_alive and keep_alive;
        self.body_writer = try request.respondStreaming(&self.buffer, opts);
    }

    pub fn html(self: *Response) Html {
        return .{ .writer = &self.body_writer.writer };
    }

    pub fn end(self: *Response) !void {
        return self.body_writer.end();
    }
};

/// How long a client gets for each phase of a request. Each deadline is set
/// once when its phase starts and is never extended, so a client trickling
/// bytes can't keep a connection open past it.
pub const Timeouts = struct {
    /// From each `Connection.receiveHead` call (right after accept, or after
    /// the previous response) until the request head has arrived. Also caps
    /// how long a keep-alive connection idles.
    head: Io.Duration = .fromSeconds(10),
    /// From the end of the head, for every read of the request body.
    body: Io.Duration = .fromSeconds(30),
    /// From the end of the head, for every write of the response.
    response: Io.Duration = .fromSeconds(60),
};

/// An HTTP server connection whose socket reads and writes fail once the
/// current phase's deadline (see `Timeouts`) passes: one started after it
/// fails even if the socket is ready. The handler sees `error.ReadFailed`
/// or `error.WriteFailed`, and the caller then closes the stream. A failure
/// can also be absorbed: std's `respond` drains an unread body, and on a
/// timeout there it only drops keep-alive, so check `err` or the reader
/// state rather than relying on an error. A handler that catches a body
/// read failure may still respond, within the response deadline.
/// Self-referential, so it MUST be initialized in place via
/// `init(&self, ...)`.
///
/// std's stream reader and writer take no timeout yet
/// (https://codeberg.org/ziglang/zig/issues/32166); this fills that gap.
///
/// A read returns by the deadline. A write waits, until the deadline, for
/// the socket to report room, and then blocks until it is queued. Each
/// socket write is capped at `max_write` bytes, which usually fits in the
/// room the socket reported, but that isn't guaranteed: if it doesn't fit
/// and the client has stopped reading, that one write blocks past the
/// deadline until the client reads again or the connection drops. This is
/// a std bug (https://codeberg.org/ziglang/zig/issues/37776); once timed
/// writes stop blocking there, the overrun goes away with no change here.
///
/// Needs `std.Io.Threaded` on POSIX. In Zig 0.17, `Io.Threaded` on Windows
/// fails each read and write with `error.ConcurrencyUnavailable`, and
/// `Io.Uring` doesn't implement timed socket operations.
pub const Connection = struct {
    io: Io,
    stream: Io.net.Stream,
    timeouts: Timeouts,
    read_deadline: Io.Timeout = .none,
    write_deadline: Io.Timeout = .none,
    reader: Io.Reader,
    writer: Io.Writer,
    http: std.http.Server,
    /// Why the last read or write failed. `error.Timeout` means a deadline
    /// passed.
    err: ?Error = null,

    pub const Error = Io.Operation.NetRead.Error || Io.Operation.NetWrite.Error || Io.OperateTimeoutError;

    /// Upper bound on the bytes handed to one socket write.
    pub const max_write = 16 * 1024;

    pub fn init(c: *Connection, io: Io, stream: Io.net.Stream, timeouts: Timeouts, recv_buf: []u8, send_buf: []u8) void {
        c.* = .{
            .io = io,
            .stream = stream,
            .timeouts = timeouts,
            .reader = .{
                .vtable = &.{ .stream = streamImpl, .readVec = readVec },
                .buffer = recv_buf,
                .seek = 0,
                .end = 0,
            },
            .writer = .{
                .vtable = &.{ .drain = drain },
                .buffer = send_buf,
            },
            .http = undefined,
        };
        c.http = .init(&c.reader, &c.writer);
    }

    /// Receives the next request head within `timeouts.head`, then starts
    /// the body and response deadlines.
    pub fn receiveHead(c: *Connection) std.http.Server.ReceiveHeadError!std.http.Server.Request {
        c.read_deadline = .{ .deadline = .fromNow(c.io, .{ .raw = c.timeouts.head, .clock = .awake }) };
        const request = try c.http.receiveHead();
        c.read_deadline = .{ .deadline = .fromNow(c.io, .{ .raw = c.timeouts.body, .clock = .awake }) };
        c.write_deadline = .{ .deadline = .fromNow(c.io, .{ .raw = c.timeouts.response, .clock = .awake }) };
        return request;
    }

    fn streamImpl(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const dest = limit.slice(try w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(r, &data);
        w.advance(n);
        return n;
    }

    fn readVec(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const c: *Connection = @alignCast(@fieldParentPtr("reader", r));
        // writableVector may append the reader's own buffer after `data`:
        // leave a slot for it.
        var iovecs: [8][]u8 = undefined;
        // An empty `data[0]` means: read into the reader's own buffer.
        const dest = if (data[0].len == 0) data[0..1] else data[0..@min(data.len, iovecs.len - 1)];
        const dest_n, const data_size = try r.writableVector(&iovecs, dest);
        // No room anywhere, e.g. a zero limit with a full buffer.
        if (dest_n == 0 or iovecs[0].len == 0) return 0;
        const result = c.operate(.{ .net_read = .{
            .socket_handle = c.stream.socket.handle,
            .data = iovecs[0..dest_n],
        } }, c.read_deadline) catch |err| return c.fail(err, error.ReadFailed);
        const n = (result.net_read catch |err| return c.fail(err, error.ReadFailed)).data_len;
        if (n == 0) return error.EndOfStream;
        if (n > data_size) {
            r.end += n - data_size;
            return data_size;
        }
        return n;
    }

    /// Sends the buffer and all of `data` before returning, in socket
    /// writes of at most `max_write` bytes. The Io.Writer contract allows
    /// returning early, but std's writeSplatHeaderLimitFinish (behind
    /// std.http's body writers) then sends later slices before the rest of
    /// earlier ones.
    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const c: *Connection = @alignCast(@fieldParentPtr("writer", w));
        // On error the buffer is left as it was, so rebase keeps the tail it
        // preserves. Chunks already sent stay buffered too: after a failure
        // the caller closes the stream rather than retrying.
        var sent: usize = 0;
        while (sent < w.end) sent += try c.send(w.buffer[sent..w.end][0..@min(w.end - sent, max_write)], 1);
        w.end = 0;
        var total: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try c.sendAll(bytes);
            total += bytes.len;
        }
        const pattern = data[data.len - 1];
        if (pattern.len == 0) return total;
        var left = splat;
        while (left > 0) {
            if (pattern.len > max_write) {
                try c.sendAll(pattern);
                left -= 1;
                continue;
            }
            const n = try c.send(pattern, @min(left, max_write / pattern.len));
            left -= n / pattern.len;
            if (n % pattern.len != 0) {
                try c.sendAll(pattern[n % pattern.len ..]);
                left -= 1;
            }
        }
        return total + pattern.len * splat;
    }

    fn sendAll(c: *Connection, bytes: []const u8) Io.Writer.Error!void {
        var i: usize = 0;
        while (i < bytes.len) i += try c.send(bytes[i..][0..@min(bytes.len - i, max_write)], 1);
    }

    /// One socket write of `bytes` repeated `reps` times. Returns how many
    /// bytes it sent.
    fn send(c: *Connection, bytes: []const u8, reps: usize) Io.Writer.Error!usize {
        const result = c.operate(.{ .net_write = .{
            .socket_handle = c.stream.socket.handle,
            .data = &.{bytes},
            .splat = reps,
        } }, c.write_deadline) catch |err| return c.fail(err, error.WriteFailed);
        return result.net_write catch |err| return c.fail(err, error.WriteFailed);
    }

    /// `Io.operateTimeout`, except that once the deadline has passed it
    /// fails without touching the socket. Past the deadline, Io.Threaded
    /// polls without waiting and still performs the operation if the
    /// socket is ready.
    fn operate(c: *Connection, operation: Io.Operation, deadline: Io.Timeout) Io.OperateTimeoutError!Io.Operation.Result {
        if (deadline.toDurationFromNow(c.io)) |left| {
            if (left.raw.nanoseconds <= 0) return error.Timeout;
        }
        return c.io.operateTimeout(operation, deadline);
    }

    fn fail(c: *Connection, err: Error, comptime as: anytype) @TypeOf(as) {
        c.err = err;
        return as;
    }
};

/// Generate an etag value from random bytes.
/// Returns a quoted 16-character hex string suitable for HTTP ETag headers.
pub fn generateEtag(io: Io) [18]u8 {
    const source = std.Random.IoSource{ .io = io };
    return .{'"'} ++ std.fmt.hex(source.interface().int(u64)) ++ .{'"'};
}

/// Serve a static file with no-cache policy.
pub fn serveFile(request: *std.http.Server.Request, io: Io, dir: Io.Dir, path: []const u8, content_type: []const u8, etag: *const [18]u8) !void {
    return serveFileInner(request, io, dir, path, content_type, "public, no-cache", etag);
}

/// Serve a static file with long-lived cache (24h).
pub fn serveFileCached(request: *std.http.Server.Request, io: Io, dir: Io.Dir, path: []const u8, content_type: []const u8, etag: *const [18]u8) !void {
    return serveFileInner(request, io, dir, path, content_type, "public, max-age=86400", etag);
}

fn serveFileInner(request: *std.http.Server.Request, io: Io, dir: Io.Dir, path: []const u8, content_type: []const u8, cache_control: []const u8, etag: *const [18]u8) !void {
    // Headers are only readable before the body is: skip the ETag check if
    // the caller already started reading it.
    const headers_readable = request.server.reader.state == .received_head;
    const keep_alive = keepAliveOverUnreadBody(request);
    if (headers_readable) {
        var iter = request.iterateHeaders();
        while (iter.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "if-none-match")) {
                if (std.mem.indexOf(u8, header.value, etag[0..18]) != null) {
                    try request.respond("", .{ .status = .not_modified, .keep_alive = keep_alive });
                    return;
                }
            }
        }
    }

    var file = dir.openFile(io, path, .{}) catch |err| {
        log.warn("open {s}: {}", .{ path, err });
        try request.respond("Not Found", .{
            .status = .not_found,
            .keep_alive = keep_alive,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/plain" },
            },
        });
        return;
    };
    defer file.close(io);

    const stat = try file.stat(io);

    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = content_type },
        .{ .name = "cache-control", .value = cache_control },
        .{ .name = "etag", .value = etag },
    };

    var write_buf: [8192]u8 = undefined;
    var body_writer = try request.respondStreaming(&write_buf, .{
        .content_length = stat.size,
        .respond_options = .{
            .keep_alive = keep_alive,
            .extra_headers = &headers,
        },
    });

    var read_buf: [8192]u8 = undefined;
    var file_reader = file.reader(io, &read_buf);
    _ = try file_reader.interface.streamRemaining(&body_writer.writer);
    try body_writer.end();
}

/// Answers an unsupported `Expect` with 417, so handlers can check it before
/// any side effect. respond() would otherwise drop the connection without
/// any response. Every `Expect` line counts: std.http keeps only the last.
/// The one supported expectation, 100-continue, is matched case-insensitively
/// (std.http compares it byte for byte) and normalized for readerExpectContinue.
/// Returns false after responding. Call it before reading the body.
pub fn checkExpect(request: *std.http.Server.Request) !bool {
    var any = false;
    var supported = true;
    var it = request.iterateHeaders();
    while (it.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "expect")) continue;
        any = true;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, header.value, " \t"), "100-continue")) supported = false;
    }
    if (!any) return true;
    if (supported) {
        request.head.expect = "100-continue";
        return true;
    }
    try respondAndClose(request, .expectation_failed, "Unsupported Expect header");
    return false;
}

/// Decides keep-alive for a response sent while the request body may be
/// unread. Every response helper here applies it; pass it as `keep_alive`
/// when responding directly without reading the body. Call it only once
/// the body won't be read: it drops a pending `100 Continue`.
///
/// A response that keeps the connection alive must first drain the body.
/// std.http asserts when the client ends that body early, or when it has no
/// framing at all. So the connection is reused only when the body was read
/// to the end or is declared empty; otherwise it closes.
pub fn keepAliveOverUnreadBody(request: *std.http.Server.Request) bool {
    switch (request.server.reader.state) {
        .ready => return true,
        .received_head => {
            // The body won't be read now, so no 100 Continue is owed, and an
            // expectation std doesn't know would make respond() fail without
            // a status line. RFC 9110 §10.1.1 lets a server ignore it.
            request.head.expect = null;
            const head = request.head;
            if (!head.method.requestHasBody()) return true;
            // Unframed (no length, no transfer coding) counts as unread.
            return head.transfer_encoding == .none and (head.content_length orelse 1) == 0;
        },
        // A body reader that hasn't reached the end: std won't drain it.
        else => return false,
    }
}

/// Responds and ends the connection, even when the request body was fully
/// read and the connection could otherwise serve another request.
pub fn respondAndClose(request: *std.http.Server.Request, status: std.http.Status, body: []const u8) !void {
    // A final status may replace `100 Continue` (RFC 9110 §10.1.1). Without
    // this, respond() refuses to answer an unrecognized expectation at all.
    request.head.expect = null;
    try request.respond(body, .{ .status = status, .keep_alive = false });
    request.server.reader.state = .closing;
}

/// Send a 303 See Other redirect.
pub fn redirect(request: *std.http.Server.Request, location: []const u8) !void {
    try request.respond("", .{
        .status = .see_other,
        .keep_alive = keepAliveOverUnreadBody(request),
        .extra_headers = &.{
            .{ .name = "location", .value = location },
        },
    });
}

/// Send a 404 Not Found response.
pub fn notFound(request: *std.http.Server.Request) !void {
    try request.respond("Not Found", .{
        .status = .not_found,
        .keep_alive = keepAliveOverUnreadBody(request),
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/plain" },
        },
    });
}

/// Parse a numeric ID from the end of a URL path.
/// e.g. parseTrailingId("/feeds/remove/42", "/feeds/remove/") returns 42.
pub fn parseTrailingId(target: []const u8, prefix: []const u8) ?i64 {
    if (!std.mem.startsWith(u8, target, prefix)) return null;
    const id_str = target[prefix.len..];
    return std.fmt.parseInt(i64, id_str, 10) catch null;
}

/// Send sd_notify READY=1 to systemd via the given NOTIFY_SOCKET path.
/// No-op if the path is invalid.
pub fn sdNotify(path: []const u8) void {
    const posix = std.posix;
    if (path.len == 0 or path.len > 107) return;

    const rc = posix.system.socket(posix.AF.UNIX, posix.SOCK.DGRAM, 0);
    if (posix.errno(rc) != .SUCCESS) return;
    const fd: posix.fd_t = @intCast(rc);
    defer _ = posix.system.close(fd);

    var addr: posix.sockaddr.un = .{ .path = undefined };
    if (path[0] == '@') {
        addr.path[0] = 0;
        @memcpy(addr.path[1..path.len], path[1..]);
    } else {
        @memcpy(addr.path[0..path.len], path);
    }
    if (addr.path.len > path.len) {
        addr.path[path.len] = 0;
    }

    const msg = "READY=1";
    _ = posix.system.sendto(fd, msg.ptr, msg.len, 0, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));
    log.info("Notified systemd (NOTIFY_SOCKET={s})", .{path});
}

fn testKeepAlive(raw: []const u8) !struct { keep_alive: bool, expect: ?[]const u8 } {
    var in: std.Io.Reader = .fixed(raw);
    var out_buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var srv = std.http.Server.init(&in, &out);
    var request = try srv.receiveHead();
    const keep_alive = keepAliveOverUnreadBody(&request);
    return .{ .keep_alive = keep_alive, .expect = request.head.expect };
}

test "keepAliveOverUnreadBody keeps bodiless and empty requests alive" {
    try std.testing.expect((try testKeepAlive("GET / HTTP/1.1\r\n\r\n")).keep_alive);
    try std.testing.expect((try testKeepAlive("GET / HTTP/1.1\r\nContent-Length: 0\r\n\r\n")).keep_alive);
    try std.testing.expect((try testKeepAlive("POST / HTTP/1.1\r\nContent-Length: 0\r\n\r\n")).keep_alive);
}

test "keepAliveOverUnreadBody ignores an expectation when no body will be read" {
    const r = try testKeepAlive("GET / HTTP/1.1\r\nExpect: something-else\r\n\r\n");
    try std.testing.expect(r.keep_alive);
    try std.testing.expectEqual(@as(?[]const u8, null), r.expect);
}

test "keepAliveOverUnreadBody closes over any unread body" {
    try std.testing.expect(!(try testKeepAlive("POST / HTTP/1.1\r\n\r\n")).keep_alive);
    try std.testing.expect(!(try testKeepAlive("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n")).keep_alive);
    const r = try testKeepAlive("POST / HTTP/1.1\r\nContent-Length: 5\r\nExpect: 100-continue\r\n\r\n");
    try std.testing.expect(!r.keep_alive);
    try std.testing.expectEqual(@as(?[]const u8, null), r.expect);
}

test "keepAliveOverUnreadBody closes over a partly read body" {
    var in: std.Io.Reader = .fixed("POST / HTTP/1.1\r\nContent-Length: 5\r\n\r\nab");
    var out_buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var srv = std.http.Server.init(&in, &out);
    var request = try srv.receiveHead();
    const body = try request.readerExpectContinue(&.{});
    var got: [2]u8 = undefined;
    try body.readSliceAll(&got);
    try std.testing.expect(!keepAliveOverUnreadBody(&request));
}

/// A connected loopback pair: `.client` and `.server` streams.
fn testStreams(io: Io) !struct { client: Io.net.Stream, server: Io.net.Stream } {
    // See `Connection`: Io.Threaded has no timed socket operations there.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    errdefer client.close(io);
    return .{ .client = client, .server = try listener.accept(io) };
}

fn testElapsedMs(io: Io, start: Io.Clock.Timestamp) i64 {
    return start.untilNow(io).raw.toMilliseconds();
}

test "Connection fails a read once the head deadline passes" {
    const io = std.testing.io;
    const s = try testStreams(io);
    defer s.client.close(io);
    defer s.server.close(io);

    var recv_buf: [1024]u8 = undefined;
    var send_buf: [1024]u8 = undefined;
    var conn: Connection = undefined;
    conn.init(io, s.server, .{ .head = .fromMilliseconds(200) }, &recv_buf, &send_buf);

    var client_writer = s.client.writer(io, &.{});
    try client_writer.interface.writeAll("GET / HTTP/1.1\r\nHost: x\r\n");

    const start: Io.Clock.Timestamp = .now(io, .awake);
    try std.testing.expectError(error.ReadFailed, conn.receiveHead());
    try std.testing.expectEqual(@as(?Connection.Error, error.Timeout), conn.err);
    const ms = testElapsedMs(io, start);
    try std.testing.expect(ms >= 190 and ms < 2000);
}

test "Connection fails a write to a client that stops reading" {
    const io = std.testing.io;
    const s = try testStreams(io);
    defer s.client.close(io);
    defer s.server.close(io);

    var recv_buf: [1024]u8 = undefined;
    var send_buf: [1024]u8 = undefined;
    var conn: Connection = undefined;
    conn.init(io, s.server, .{ .response = .fromMilliseconds(200) }, &recv_buf, &send_buf);

    var client_writer = s.client.writer(io, &.{});
    try client_writer.interface.writeAll("GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    // Taken before the response deadline is set, so it can't overstate it.
    const start: Io.Clock.Timestamp = .now(io, .awake);
    _ = try conn.receiveHead();

    // Far more than loopback socket buffers hold; the client reads none.
    const chunk: [64 * 1024]u8 = @splat('x');
    const result = for (0..4096) |_| {
        conn.writer.writeAll(&chunk) catch |err| break err;
    } else {};
    try std.testing.expectError(error.WriteFailed, result);
    try std.testing.expectEqual(@as(?Connection.Error, error.Timeout), conn.err);
    const ms = testElapsedMs(io, start);
    try std.testing.expect(ms >= 190 and ms < 2000);
}

fn testTrickle(io: Io, stream: Io.net.Stream) void {
    var w = stream.writer(io, &.{});
    const filler: [200]u8 = @splat('a');
    for ("GET / HTTP/1.1\r\nX-Slow: " ++ filler) |byte| {
        w.interface.writeByte(byte) catch return;
        io.sleep(.fromMilliseconds(20), .awake) catch return;
    }
}

test "Connection holds a trickled head to one deadline, not a per-read one" {
    const io = std.testing.io;
    const s = try testStreams(io);
    defer s.client.close(io);
    defer s.server.close(io);

    var recv_buf: [1024]u8 = undefined;
    var send_buf: [1024]u8 = undefined;
    var conn: Connection = undefined;
    conn.init(io, s.server, .{ .head = .fromMilliseconds(300) }, &recv_buf, &send_buf);

    // A byte every 20ms: a 300ms timeout per read would never fire.
    var trickle = try io.concurrent(testTrickle, .{ io, s.client });
    defer trickle.cancel(io);

    const start: Io.Clock.Timestamp = .now(io, .awake);
    try std.testing.expectError(error.ReadFailed, conn.receiveHead());
    try std.testing.expectEqual(@as(?Connection.Error, error.Timeout), conn.err);
    const ms = testElapsedMs(io, start);
    try std.testing.expect(ms >= 290 and ms < 2000);
}

test "Connection fails a read past its deadline even with data waiting" {
    const io = std.testing.io;
    const s = try testStreams(io);
    defer s.client.close(io);
    defer s.server.close(io);

    var recv_buf: [1024]u8 = undefined;
    var send_buf: [1024]u8 = undefined;
    var conn: Connection = undefined;
    conn.init(io, s.server, .{ .body = .zero }, &recv_buf, &send_buf);

    var client_writer = s.client.writer(io, &.{});
    try client_writer.interface.writeAll("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\n");
    var request = try conn.receiveHead();
    try client_writer.interface.writeAll("abc");
    try io.sleep(.fromMilliseconds(50), .awake);

    const body = try request.readerExpectContinue(&.{});
    var got: [3]u8 = undefined;
    try std.testing.expectError(error.ReadFailed, body.readSliceAll(&got));
    try std.testing.expectEqual(@as(?Connection.Error, error.Timeout), conn.err);
}

test "Connection fails a write past its deadline even with room to send" {
    const io = std.testing.io;
    const s = try testStreams(io);
    defer s.client.close(io);
    defer s.server.close(io);

    var recv_buf: [1024]u8 = undefined;
    var conn: Connection = undefined;
    conn.init(io, s.server, .{ .response = .zero }, &recv_buf, &.{});

    var client_writer = s.client.writer(io, &.{});
    try client_writer.interface.writeAll("GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    _ = try conn.receiveHead();

    try std.testing.expectError(error.WriteFailed, conn.writer.writeAll("x"));
    try std.testing.expectEqual(@as(?Connection.Error, error.Timeout), conn.err);
}

test "Connection gives each keep-alive request a fresh head deadline" {
    const io = std.testing.io;
    const s = try testStreams(io);
    defer s.client.close(io);
    defer s.server.close(io);

    var recv_buf: [1024]u8 = undefined;
    var send_buf: [1024]u8 = undefined;
    var conn: Connection = undefined;
    // A zero body deadline: if receiveHead didn't reset the read deadline,
    // reading the second head would fail at once.
    conn.init(io, s.server, .{ .head = .fromMilliseconds(200), .body = .zero }, &recv_buf, &send_buf);

    var client_writer = s.client.writer(io, &.{});
    try client_writer.interface.writeAll("GET /1 HTTP/1.1\r\nHost: x\r\n\r\n");
    var first = try conn.receiveHead();
    // Past the first request's head deadline before the second arrives.
    try io.sleep(.fromMilliseconds(300), .awake);
    try first.respond("ok", .{});
    try client_writer.interface.writeAll("GET /2 HTTP/1.1\r\nHost: x\r\n\r\n");
    var second = try conn.receiveHead();
    try std.testing.expectEqualStrings("/2", second.head.target);
    try second.respond("ok", .{});

    // No third request: the head deadline caps the idle wait.
    const start: Io.Clock.Timestamp = .now(io, .awake);
    try std.testing.expectError(error.ReadFailed, conn.receiveHead());
    try std.testing.expectEqual(@as(?Connection.Error, error.Timeout), conn.err);
    const ms = testElapsedMs(io, start);
    try std.testing.expect(ms >= 190 and ms < 2000);
}

/// Writes a mix of vectors and splats, then shuts down the send side so
/// the client sees EOF whether or not every byte went out.
fn testWriteMixed(conn: *Connection, big: []const u8) Io.Writer.Error!void {
    defer conn.stream.shutdown(conn.io, .send) catch {};
    const w = &conn.writer;
    // writeVecAll and writeSplatAll modify the slice array as they go.
    var vec = [_][]const u8{ "", big, "tail" };
    var splat = [_][]const u8{ "", "ab", "xyz" };
    var no_splat = [_][]const u8{ "q", "never" };
    try w.writeAll("head");
    // Byte by byte, so the writer's own buffer fills up before it drains.
    for (0..20_000) |i| try w.writeByte(@truncate(i *% 7));
    try w.writeAll(big); // Alone, a slice is the splat pattern: longer than `max_write`.
    try w.writeVecAll(&vec);
    try w.splatByteAll('z', 50_000);
    try w.writeSplatAll(&splat, 7000);
    try w.writeSplatAll(&no_splat, 0);
    try w.flush();
}

test "Connection writes the exact bytes through its capped drain" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const big = try gpa.alloc(u8, 40_000);
    defer gpa.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31);

    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(gpa);
    try expected.appendSlice(gpa, "head");
    for (0..20_000) |i| try expected.append(gpa, @truncate(i *% 7));
    try expected.appendSlice(gpa, big);
    try expected.appendSlice(gpa, big);
    try expected.appendSlice(gpa, "tail");
    try expected.appendNTimes(gpa, 'z', 50_000);
    try expected.appendSlice(gpa, "ab");
    for (0..7000) |_| try expected.appendSlice(gpa, "xyz");
    try expected.appendSlice(gpa, "q");

    // Buffers smaller than and larger than `max_write`.
    for ([_]usize{ 1, 17, Connection.max_write + 5 }) |send_len| {
        const s = try testStreams(io);
        defer s.client.close(io);
        defer s.server.close(io);

        const send_buf = try gpa.alloc(u8, send_len);
        defer gpa.free(send_buf);
        var recv_buf: [64]u8 = undefined;
        var conn: Connection = undefined;
        conn.init(io, s.server, .{}, &recv_buf, send_buf);
        conn.write_deadline = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(10), .clock = .awake }) };

        var writing = try io.concurrent(testWriteMixed, .{ &conn, big });
        defer _ = writing.cancel(io) catch {};

        var client_buf: [4096]u8 = undefined;
        var client_reader = s.client.reader(io, &client_buf);
        const got = try client_reader.interface.allocRemaining(gpa, .limited(expected.items.len + 1));
        defer gpa.free(got);
        try writing.await(io);
        try std.testing.expectEqualSlices(u8, expected.items, got);
    }
}

test "Connection keeps order through std.http's vectored body writes" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const s = try testStreams(io);
    defer s.client.close(io);
    defer s.server.close(io);

    var recv_buf: [1024]u8 = undefined;
    var conn: Connection = undefined;
    conn.init(io, s.server, .{}, &recv_buf, &.{});

    var client_writer = s.client.writer(io, &.{});
    try client_writer.interface.writeAll("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
    var request = try conn.receiveHead();

    // std's writeSplatHeaderLimitFinish drains slices eight at a time.
    var parts = [_][]const u8{ "A", "B", "C", "D", "E", "F", "G", "H", "I", "J" };
    var body = try request.respondStreaming(&.{}, .{ .content_length = parts.len });
    try body.writer.writeVecAll(&parts);
    try body.end();
    try s.server.shutdown(io, .send);

    var client_buf: [4096]u8 = undefined;
    var client_reader = s.client.reader(io, &client_buf);
    const got = try client_reader.interface.allocRemaining(gpa, .unlimited);
    defer gpa.free(got);
    try std.testing.expect(std.mem.endsWith(u8, got, "\r\n\r\nABCDEFGHIJ"));
}

test "Connection streams nothing, without reading, when there's no room" {
    const io = std.testing.io;
    const s = try testStreams(io);
    defer s.client.close(io);
    defer s.server.close(io);

    var recv_buf: [4]u8 = undefined;
    var conn: Connection = undefined;
    conn.init(io, s.server, .{}, &recv_buf, &.{});
    conn.read_deadline = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(10), .clock = .awake }) };

    var client_writer = s.client.writer(io, &.{});
    try client_writer.interface.writeAll("abcdefgh");
    try conn.reader.fill(recv_buf.len);

    // A zero limit with the reader's buffer full leaves nowhere to read into.
    var out_buf: [16]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);
    try std.testing.expectEqual(0, try conn.reader.vtable.stream(&conn.reader, &out, .limited(0)));

    var got: [8]u8 = undefined;
    try conn.reader.readSliceAll(&got);
    try std.testing.expectEqualStrings("abcdefgh", &got);
}
