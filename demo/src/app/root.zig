const zigweb = @import("zigweb");
const std = @import("std");
const Io = std.Io;
const App = @import("../main.zig").App;

pub const Html = struct {
    inner: *zigweb.Html,
    app: *const App,
    io: Io,
    session: ?i64,

    pub fn open(h: Html, comptime tag: zigweb.Html.Tag, attrs: tag.Attrs()) !void {
        try h.inner.open(tag, attrs);
    }

    pub fn leaf(h: Html, comptime tag: zigweb.Html.Tag, attrs: tag.Attrs()) !void {
        try h.inner.leaf(tag, attrs);
    }

    pub fn close(h: Html, comptime tag: zigweb.Html.Tag) void {
        h.inner.close(tag);
    }

    pub fn text(h: Html, s: []const u8) !void {
        try h.inner.text(s);
    }

    pub fn print(h: Html, comptime fmt: []const u8, args: anytype) !void {
        try h.inner.print(fmt, args);
    }
};

pub fn renderPage(inner: *zigweb.Html, comptime page: fn (Html) anyerror!void, session: ?i64, io: Io, app: *const App) !void {
    try renderChrome(inner, session, io, app, page, void, {});
}

pub fn renderPageWith(
    comptime Arg: type,
    inner: *zigweb.Html,
    comptime page: fn (Html, Arg) anyerror!void,
    arg: Arg,
    session: ?i64,
    io: Io,
    app: *const App,
) !void {
    try renderChrome(inner, session, io, app, page, Arg, arg);
}

fn renderChrome(
    inner: *zigweb.Html,
    session: ?i64,
    io: Io,
    app: *const App,
    comptime page: anytype,
    comptime Arg: type,
    arg: Arg,
) !void {
    const h: Html = .{ .inner = inner, .app = app, .io = io, .session = session };

    try h.inner.doctype();
    try h.open(.html, .{ .lang = "en" });
    defer h.close(.html);

    {
        try h.open(.head, .{});
        defer h.close(.head);

        try h.leaf(.meta, .{ .charset = "utf-8" });
        try h.leaf(.meta, .{ .name = "viewport", .content = "width=device-width, initial-scale=1" });

        {
            try h.open(.title, .{});
            defer h.close(.title);
            try h.text("ZigWeb Demo");
        }

        try h.leaf(.link, .{ .rel = "stylesheet", .href = "/style.css" });
    }

    {
        try h.open(.body, .{});
        defer h.close(.body);

        if (h.session != null) {
            try h.open(.nav, .{});
            defer h.close(.nav);

            {
                try h.open(.a, .{ .href = "/" });
                defer h.close(.a);
                try h.text("Home");
            }
            {
                try h.open(.a, .{ .href = "/notes" });
                defer h.close(.a);
                try h.text("Notes");
            }
            {
                try h.open(.button, .{ .id = "btn-add-passkey" });
                defer h.close(.button);
                try h.text("Add passkey");
            }
            {
                try h.open(.button, .{ .id = "btn-logout" });
                defer h.close(.button);
                try h.text("Logout");
            }
        }

        {
            try h.open(.main, .{});
            defer h.close(.main);
            if (Arg == void) {
                try page(h);
            } else {
                try page(h, arg);
            }
        }

        {
            try h.open(.script, .{ .src = "https://unpkg.com/htmx.org@1.9.12" });
            h.close(.script);
        }
        {
            try h.open(.script, .{ .src = "/auth.js" });
            h.close(.script);
        }
    }
}
