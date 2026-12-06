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
        self.body_writer = try request.respondStreaming(&self.buffer, options);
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
    var iter = request.iterateHeaders();
    while (iter.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "if-none-match")) {
            if (std.mem.indexOf(u8, header.value, etag[0..18]) != null) {
                try request.respond("", .{ .status = .not_modified });
                return;
            }
        }
    }

    var file = dir.openFile(io, path, .{}) catch |err| {
        log.warn("open {s}: {}", .{ path, err });
        try request.respond("Not Found", .{
            .status = .not_found,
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
            .extra_headers = &headers,
        },
    });

    var read_buf: [8192]u8 = undefined;
    var file_reader = file.reader(io, &read_buf);
    _ = try file_reader.interface.streamRemaining(&body_writer.writer);
    try body_writer.end();
}

/// Send a 303 See Other redirect.
/// A request with neither Content-Length nor Transfer-Encoding has an empty
/// body (RFC 9112 §6.3), but std.http.Server asserts one of them is set when
/// it discards an unread POST body before responding. Call this before
/// responding to a POST to record the empty body explicitly.
pub fn normalizeEmptyBody(request: *std.http.Server.Request) void {
    const head = &request.head;
    if (head.method.requestHasBody() and head.transfer_encoding == .none and head.content_length == null) {
        head.content_length = 0;
    }
}

pub fn redirect(request: *std.http.Server.Request, location: []const u8) !void {
    try request.respond("", .{
        .status = .see_other,
        .extra_headers = &.{
            .{ .name = "location", .value = location },
        },
    });
}

/// Send a 404 Not Found response.
pub fn notFound(request: *std.http.Server.Request) !void {
    try request.respond("Not Found", .{
        .status = .not_found,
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
