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

/// Checks a request's body framing (RFC 9112 §6) and makes an absent body
/// explicit. std.http's parser is lenient here, and any framing it reads
/// differently from a proxy in front, or reads but then doesn't consume, can
/// turn a body into a second request. Call it before reading the body: it
/// reads header strings, and a handler that reads a body it didn't validate
/// is beyond what the response helpers can check afterwards.
///
/// Returns false, to be answered with `respondAndClose(.bad_request)`, for:
/// - a bare CR or LF in the head. std.http splits header lines on CRLF only, so
///   a header after a bare LF hides inside the previous one from std but not
///   from a proxy that accepts LF;
/// - whitespace between a header name and its colon (RFC 9112 §5.1);
/// - a Content-Length that isn't plain decimal digits (std accepts `+` and `_`);
/// - Transfer-Encoding codings that don't end in exactly one `chunked`, across
///   all header lines (std reads e.g. `gzip` alone as unframed);
/// - Transfer-Encoding together with Content-Length;
/// - a body on GET, HEAD, DELETE and the other methods std.http never reads a
///   body for. It leaves those bytes on the connection.
///
/// A POST-like request with neither header has an empty body. std.http.Server
/// asserts that one of them is set when it discards an unread body before
/// responding, so this records the empty body as `content_length = 0`.
pub fn validateBodyFraming(request: *std.http.Server.Request) bool {
    const head = &request.head;
    const head_bytes = request.head_buffer;
    for (head_bytes, 0..) |c, i| switch (c) {
        '\n' => if (i == 0 or head_bytes[i - 1] != '\r') return false,
        '\r' => if (i + 1 == head_bytes.len or head_bytes[i + 1] != '\n') return false,
        else => {},
    };

    var has_transfer_encoding = false;
    var chunked_count: usize = 0;
    var last_coding_chunked = false;
    var it = request.iterateHeaders();
    while (it.next()) |header| {
        if (std.mem.indexOfAny(u8, header.name, " \t") != null) return false;
        if (std.ascii.eqlIgnoreCase(header.name, "transfer-encoding")) {
            has_transfer_encoding = true;
            var codings = std.mem.splitScalar(u8, header.value, ',');
            while (codings.next()) |raw| {
                const coding = std.mem.trim(u8, raw, " \t");
                if (coding.len == 0) continue;
                last_coding_chunked = std.ascii.eqlIgnoreCase(coding, "chunked");
                if (last_coding_chunked) chunked_count += 1;
            }
        } else if (std.ascii.eqlIgnoreCase(header.name, "content-length")) {
            if (header.value.len == 0) return false;
            for (header.value) |c| if (!std.ascii.isDigit(c)) return false;
        }
    }

    if (!head.method.requestHasBody()) {
        return !has_transfer_encoding and (head.content_length orelse 0) == 0;
    }
    if (has_transfer_encoding) {
        return chunked_count == 1 and last_coding_chunked and head.content_length == null;
    }
    if (head.content_length == null) head.content_length = 0;
    return true;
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
/// std.http asserts when the client ends that body early, and on GET, HEAD
/// and other methods it never reads a body for, a declared one would stay
/// queued and be parsed as the next request. So the connection is reused
/// only when the request provably has no body: framing that passes
/// `validateBodyFraming` (applied here, for callers that skipped it) and
/// declares nothing, or a body already read to the end.
pub fn keepAliveOverUnreadBody(request: *std.http.Server.Request) bool {
    switch (request.server.reader.state) {
        .ready => return true,
        .received_head => {
            // The body won't be read now, so no 100 Continue is owed, and an
            // expectation std doesn't know would make respond() fail without
            // a status line. RFC 9110 §10.1.1 lets a server ignore it.
            request.head.expect = null;
            if (!validateBodyFraming(request)) return false;
            const head = request.head;
            return head.transfer_encoding == .none and (head.content_length orelse 0) == 0;
        },
        // A body reader that hasn't reached the end: std won't drain it.
        else => return false,
    }
}

/// Call before closing a connection the server ended (any reader state but
/// `.ready`), with the response already flushed. Closing a socket that still
/// has unread input makes the kernel send RST, and a client still uploading
/// a body can lose the response to it. So this stops sending, then discards
/// input until the client closes or two seconds pass, whichever is first.
pub fn drainBeforeClose(io: Io, stream: Io.net.Stream) void {
    stream.shutdown(io, .send) catch return;
    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(2), .clock = .awake });
    var buf: [4096]u8 = undefined;
    var data: [1][]u8 = .{&buf};
    // Checked before each read too: a read on a socket that is already
    // readable succeeds even once the timeout has run out.
    while (Io.Clock.Timestamp.now(io, .awake).compare(.lt, deadline)) {
        const result = io.operateTimeout(.{ .net_read = .{
            .socket_handle = stream.socket.handle,
            .data = &data,
        } }, .{ .deadline = deadline }) catch return;
        const read = result.net_read catch return;
        if (read.data_len == 0) return;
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
    // No Content-Length or Transfer-Encoding: an empty body (RFC 9112 §6.3).
    try std.testing.expect((try testKeepAlive("POST / HTTP/1.1\r\n\r\n")).keep_alive);
}

test "keepAliveOverUnreadBody ignores an expectation when no body will be read" {
    const r = try testKeepAlive("GET / HTTP/1.1\r\nExpect: something-else\r\n\r\n");
    try std.testing.expect(r.keep_alive);
    try std.testing.expectEqual(@as(?[]const u8, null), r.expect);
}

test "keepAliveOverUnreadBody closes over any unread body" {
    // A body declared on GET would otherwise be parsed as the next request.
    try std.testing.expect(!(try testKeepAlive("GET / HTTP/1.1\r\nContent-Length: 5\r\n\r\nGET /")).keep_alive);
    try std.testing.expect(!(try testKeepAlive("GET / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n")).keep_alive);
    try std.testing.expect(!(try testKeepAlive("GET / HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n")).keep_alive);
    try std.testing.expect(!(try testKeepAlive("GET / HTTP/1.1\r\nTransfer-Encoding: none\r\n\r\n")).keep_alive);
    // std ignores this Content-Length; a proxy in front might not.
    try std.testing.expect(!(try testKeepAlive("GET / HTTP/1.1\r\nContent-Length : 5\r\n\r\nGET /")).keep_alive);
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

fn testFraming(raw: []const u8) !struct { ok: bool, content_length: ?u64 } {
    var in: std.Io.Reader = .fixed(raw);
    var out_buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var srv = std.http.Server.init(&in, &out);
    var request = try srv.receiveHead();
    const ok = validateBodyFraming(&request);
    return .{ .ok = ok, .content_length = request.head.content_length };
}

test "validateBodyFraming makes an unframed POST body explicitly empty" {
    const r = try testFraming("POST / HTTP/1.1\r\nHost: x\r\n\r\n");
    try std.testing.expect(r.ok);
    try std.testing.expectEqual(@as(?u64, 0), r.content_length);
}

test "validateBodyFraming leaves framed and bodiless requests alone" {
    const cl = try testFraming("POST / HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}");
    try std.testing.expect(cl.ok);
    try std.testing.expectEqual(@as(?u64, 2), cl.content_length);

    const chunked = try testFraming("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n");
    try std.testing.expect(chunked.ok);
    try std.testing.expectEqual(@as(?u64, null), chunked.content_length);

    const get = try testFraming("GET / HTTP/1.1\r\n\r\n");
    try std.testing.expect(get.ok);
    try std.testing.expectEqual(@as(?u64, null), get.content_length);
}

test "validateBodyFraming rejects a Transfer-Encoding that std reads as unframed" {
    try std.testing.expect(!(try testFraming("POST / HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n")).ok);
    try std.testing.expect(!(try testFraming("POST / HTTP/1.1\r\nTransfer-Encoding: none\r\n\r\n")).ok);
}

test "validateBodyFraming rejects a body on methods std.http never reads one for" {
    try std.testing.expect(!(try testFraming("GET / HTTP/1.1\r\nContent-Length: 5\r\n\r\n")).ok);
    try std.testing.expect(!(try testFraming("DELETE / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n")).ok);
    try std.testing.expect((try testFraming("GET / HTTP/1.1\r\nContent-Length: 0\r\n\r\n")).ok);
}

test "validateBodyFraming requires chunked once and last across Transfer-Encoding lines" {
    try std.testing.expect(!(try testFraming("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: gzip\r\n\r\n")).ok);
    try std.testing.expect((try testFraming("POST / HTTP/1.1\r\nTransfer-Encoding: gzip, chunked\r\n\r\n")).ok);
}

test "validateBodyFraming rejects a header hidden behind a bare LF" {
    try std.testing.expect(!(try testFraming("GET / HTTP/1.1\r\nX: a\nContent-Length: 5\r\n\r\nhello")).ok);
}

test "validateBodyFraming rejects lenient Content-Length spellings" {
    try std.testing.expect(!(try testFraming("POST / HTTP/1.1\r\nContent-Length: +2\r\n\r\n{}")).ok);
    try std.testing.expect(!(try testFraming("POST / HTTP/1.1\r\nContent-Length: 0_2\r\n\r\n{}")).ok);
}

test "validateBodyFraming rejects Transfer-Encoding with Content-Length" {
    try std.testing.expect(!(try testFraming("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n")).ok);
}
