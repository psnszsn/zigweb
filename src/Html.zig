const Html = @This();
const std = @import("std");
const builtin = @import("builtin");
const Writer = std.Io.Writer;
const generated_attrs = @import("generated_attrs.zig");
const svg_attrs = @import("svg_attrs.zig");

/// Where the page goes. Page code writes through the methods below,
/// never here: this writer skips escaping. Text that a function wants
/// to write to a `*Writer` (a date, an amount) goes to `textWriter()`.
writer: *Writer,
scratch: [4096]u8 = undefined,
scratch_used: usize = 0,
text_writer: Writer = .{
    .buffer = &.{},
    .vtable = &.{ .drain = drainText, .rebase = Writer.failingRebase },
},
/// The elements open now, checked by `close` and `assertBalanced`.
/// Debug builds only; zero-size otherwise.
balance: Balance = .{},

/// How deep elements may nest. A page's deepest path is a few dozen
/// elements; past this `open` panics.
pub const max_depth = 64;

/// Debug only, not ReleaseSafe: a release server that missed an
/// imbalance in testing is better off sending the browser a markup slip
/// it repairs than panicking.
const check_balance = builtin.mode == .debug;

const Balance = if (check_balance) struct {
    open: [max_depth]Tag = undefined,
    depth: std.math.IntFittingRange(0, max_depth) = 0,
    /// The first `close` that ended an element other than the innermost
    /// open one. Reported by `assertBalanced`, not at once: when a `try`
    /// fails, deferred closes still run but plain ones are skipped, so
    /// an outer deferred `close` legitimately finds an inner element
    /// open on a response that is thrown away.
    mismatch: ?Mismatch = null,
    /// Where that `close` was called from; empty where the build has no
    /// stack traces.
    trace: [24]usize = undefined,
    trace_len: usize = 0,
    trace_skipped: std.debug.SkippedAddresses = .none,

    const Mismatch = struct { closed: Tag, innermost: Tag };

    fn push(b: *Balance, tag: Tag) error{TooDeep}!void {
        if (b.depth == max_depth) return error.TooDeep;
        b.open[b.depth] = tag;
        b.depth += 1;
    }

    /// `error.NothingOpen` and `error.NotOpen` are bugs on any path;
    /// ending an outer element is recorded as `mismatch` instead.
    fn pop(b: *Balance, tag: Tag, ret_addr: usize) error{ NothingOpen, NotOpen }!void {
        if (b.depth == 0) return error.NothingOpen;
        const innermost = b.open[b.depth - 1];
        if (innermost == tag) {
            b.depth -= 1;
            return;
        }
        const at = std.mem.findScalarLast(Tag, b.open[0..b.depth], tag) orelse return error.NotOpen;
        if (b.mismatch == null) {
            b.mismatch = .{ .closed = tag, .innermost = innermost };
            const st = std.debug.captureCurrentStackTrace(.{ .first_address = ret_addr }, &b.trace);
            b.trace_len = st.return_addresses.len;
            b.trace_skipped = st.skipped;
        }
        b.depth = @intCast(at);
    }

    fn openTags(b: *const Balance) []const Tag {
        return b.open[0..b.depth];
    }

    /// Panics, with the trace of that close, if a mismatch was recorded.
    fn panicOnMismatch(b: *const Balance) void {
        const m = b.mismatch orelse return;
        var trace = b.trace;
        if (b.trace_len > 0)
            std.debug.dumpStackTrace(&.{ .return_addresses = trace[0..b.trace_len], .skipped = b.trace_skipped });
        std.debug.panic("Html.close(.{t}) while <{t}> was still open inside it{s}", .{
            m.closed, m.innermost, if (b.trace_len > 0) " (trace of that close above)" else "",
        });
    }

    const Problem = union(enum) { mismatch: Mismatch, unclosed: Tag };

    fn problem(b: *const Balance) ?Problem {
        if (b.mismatch) |m| return .{ .mismatch = m };
        if (b.depth != 0) return .{ .unclosed = b.open[b.depth - 1] };
        return null;
    }
} else struct {};

/// A custom data attribute for an element's `data` field:
/// `.data = &.{.{ .name = "price", .value = "12.50" }}` writes
/// `data-price="12.50"`. A name appears once per element: the browser
/// keeps the first of two. A name `Html` refuses (see `isDataName`)
/// panics, so one built from runtime data has to be known good.
pub const Data = generated_attrs.Data;

// -- Tag enum --

pub const Tag = enum {
    html,
    head,
    title,
    meta,
    link,
    body,
    div,
    span,
    p,
    a,
    button,
    input,
    br,
    hr,
    ul,
    ol,
    li,
    h1,
    h2,
    h3,
    section,
    nav,
    header,
    footer,
    main,
    form,
    label,
    table,
    tr,
    td,
    th,
    thead,
    tbody,
    script,
    img,
    textarea,
    select,
    option,
    time,
    article,
    small,
    details,
    summary,
    strong,
    em,
    b,
    i,
    u,
    s,
    code,
    pre,
    kbd,
    mark,
    abbr,
    sup,
    sub,
    dl,
    dt,
    dd,
    h4,
    blockquote,
    address,
    aside,
    figure,
    figcaption,
    fieldset,
    legend,
    datalist,
    optgroup,
    output,
    progress,
    meter,
    caption,
    tfoot,
    /// No body: Html writes none (see `text`), so a stylesheet is a
    /// `link`.
    style,
    noscript,
    template,
    dialog,
    iframe,
    picture,
    source,
    canvas,
    // SVG, for inline icons. Its `title` is left out: it would clash
    // with HTML's.
    svg,
    g,
    defs,
    symbol,
    path,
    circle,
    ellipse,
    rect,
    line,
    polyline,
    polygon,
    use,

    pub fn str(self: Tag) []const u8 {
        return @tagName(self);
    }

    pub const Kind = enum {
        /// Has content and an end tag: `open`, then `close`.
        normal,
        /// HTML void element, written whole by `leaf` as `<tag …>`.
        void,
        /// SVG element without content, written whole by `leaf` as
        /// `<tag …/>`. In SVG no element is void: without the `/>` it
        /// stays open and swallows the next sibling.
        self_closing,
    };

    pub fn kind(self: Tag) Kind {
        return switch (self) {
            .input, .br, .hr, .meta, .link, .img, .source => .void,
            .path, .circle, .ellipse, .rect, .line, .polyline, .polygon, .use => .self_closing,
            else => .normal,
        };
    }

    pub fn Attrs(comptime tag: Tag) type {
        if (@hasDecl(svg_attrs, @tagName(tag))) return @field(svg_attrs, @tagName(tag));
        return @field(generated_attrs, @tagName(tag));
    }
};

// -- Element API --

/// Start an element with content. Every `open` has exactly one `close`,
/// innermost first (checked in Debug builds, see `close`); an
/// element without one goes through `leaf`.
pub fn open(h: *Html, comptime tag: Tag, attrs: tag.Attrs()) !void {
    if (comptime tag.kind() != .normal)
        @compileError("Html.open(." ++ @tagName(tag) ++ "): <" ++ @tagName(tag) ++ "> has no end tag; use h.leaf");
    try h.writer.print("<{s}", .{tag.str()});
    try writeAttrs(h.writer, attrs);
    try h.writer.writeAll(">");
    h.scratch_used = 0;
    if (comptime check_balance) h.balance.push(tag) catch
        std.debug.panic("Html.open(.{t}): more than {d} elements open", .{ tag, max_depth });
}

/// Write a whole element that has no content and no `close`: an HTML
/// void element (`<input …>`) or an SVG shape (`<path …/>`).
pub fn leaf(h: *Html, comptime tag: Tag, attrs: tag.Attrs()) !void {
    const end = comptime switch (tag.kind()) {
        .normal => @compileError("Html.leaf(." ++ @tagName(tag) ++ "): <" ++ @tagName(tag) ++ "> has content; use h.open and h.close"),
        .void => ">",
        .self_closing => "/>",
    };
    try h.writer.print("<{s}", .{tag.str()});
    try writeAttrs(h.writer, attrs);
    try h.writer.writeAll(end);
    h.scratch_used = 0;
}

/// Format into an internal scratch buffer and return a slice into
/// it. The slice stays valid until the next `h.open(...)` or
/// `h.leaf(...)` call, which resets the buffer. Intended for computing
/// strings to pass as attribute values.
pub fn fmt(h: *Html, comptime f: []const u8, args: anytype) ![]const u8 {
    const s = try std.fmt.bufPrint(h.scratch[h.scratch_used..], f, args);
    h.scratch_used += s.len;
    return s;
}

fn writeAttrs(w: *Writer, attrs: anytype) !void {
    inline for (@typeInfo(@TypeOf(attrs)).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "hx")) {
            try writeHxAttrs(w, @field(attrs, name));
            continue;
        }
        if (comptime std.mem.eql(u8, name, "aria")) {
            try writeAriaAttrs(w, @field(attrs, name));
            continue;
        }
        if (comptime std.mem.eql(u8, name, "on")) {
            try writeOnAttrs(w, @field(attrs, name));
            continue;
        }
        if (comptime std.mem.eql(u8, name, "data")) {
            try writeDataAttrs(w, @field(attrs, name));
            continue;
        }
        if (@field(attrs, name)) |val| {
            if (@TypeOf(val) == bool) {
                if (val) try w.print(" {s}", .{name});
            } else {
                try w.print(" {s}=\"", .{name});
                try escapeAttr(w, val);
                try w.writeAll("\"");
            }
        }
    }
}

fn writeHxAttrs(w: *Writer, hx: generated_attrs.Hx) !void {
    // The `?[]const u8` gate skips the fields that are not one plain
    // attribute (`inherited`, `status`, `on`, `sse`).
    inline for (@typeInfo(generated_attrs.Hx).@"struct".field_names) |name| {
        if (comptime @TypeOf(@field(hx, name)) == ?[]const u8) {
            if (@field(hx, name)) |val| {
                const wire = comptime blk: {
                    var arr: [3 + name.len]u8 = ("hx-" ++ name).*;
                    std.mem.replaceScalar(u8, &arr, '_', '-');
                    break :blk arr;
                };
                try w.print(" {s}", .{&wire});
                if (comptime @hasField(generated_attrs.Inherited, name)) {
                    if (@field(hx.inherited, name)) try w.writeAll(":inherited");
                }
                try w.writeAll("=\"");
                try escapeAttr(w, val);
                try w.writeAll("\"");
            }
        }
    }
    for (hx.status) |rule| {
        try w.print(" hx-status:{s}=\"", .{rule[0]});
        try escapeAttr(w, rule[1]);
        try w.writeAll("\"");
    }
    for (hx.on) |rule| {
        // As with a data attribute name: a bad event is a bug in the
        // source, so it panics in every build mode.
        if (!isOnEvent(rule[0]))
            std.debug.panic("Html: invalid hx-on event \"{s}\"", .{rule[0]});
        try w.print(" hx-on:{s}=\"", .{rule[0]});
        try escapeAttr(w, rule[1]);
        try w.writeAll("\"");
    }
    inline for (@typeInfo(generated_attrs.Sse).@"struct".field_names) |name| {
        if (@field(hx.sse, name)) |val| {
            try w.writeAll(" hx-sse:" ++ name ++ "=\"");
            try escapeAttr(w, val);
            try w.writeAll("\"");
        }
    }
}

/// The event of an `hx-on:<event>` attribute (`OnRule`).
fn isOnEvent(event: []const u8) bool {
    if (event.len == 0) return false;
    for (event) |c| switch (c) {
        'a'...'z', '0'...'9', '-', '.', '_', ':' => {},
        else => return false,
    };
    return true;
}

fn writeAriaAttrs(w: *Writer, aria: generated_attrs.Aria) !void {
    inline for (@typeInfo(generated_attrs.Aria).@"struct".field_names) |name| {
        if (@field(aria, name)) |val| {
            const wire = comptime blk: {
                var arr: [5 + name.len]u8 = ("aria-" ++ name).*;
                std.mem.replaceScalar(u8, &arr, '_', '-');
                break :blk arr;
            };
            try w.print(" {s}=\"", .{&wire});
            try escapeAttr(w, val);
            try w.writeAll("\"");
        }
    }
}

fn writeOnAttrs(w: *Writer, on: generated_attrs.On) !void {
    inline for (@typeInfo(generated_attrs.On).@"struct".field_names) |name| {
        if (@field(on, name)) |val| {
            try w.print(" on{s}=\"", .{name});
            try escapeAttr(w, val);
            try w.writeAll("\"");
        }
    }
}

fn writeDataAttrs(w: *Writer, data: []const Data) !void {
    for (data) |d| {
        // A name is written in the source, so a bad one is a bug: panic
        // in every build mode, which also keeps `open`'s errors
        // `Writer.Error` in all of them.
        if (!isDataName(d.name))
            std.debug.panic("Html: invalid custom data attribute name \"data-{s}\"", .{d.name});
        try w.print(" data-{s}=\"", .{d.name});
        try escapeAttr(w, d.value);
        try w.writeAll("\"");
    }
}

/// The part after `data-` of a custom data attribute name: at least one
/// character and no ASCII upper alpha, as HTML requires, and
/// XML-compatible, which `Html` requires on top: the current HTML
/// standard accepts any valid attribute local name, a superset
/// (`data-a@b`). So every code point is an XML NameChar other than `:`
/// (the `data-` before it already starts the Name), and no
/// noncharacter (a parse error in HTML). Valid UTF-8 only; anything
/// else, `"`, `=`, `>` and spaces included, fails, so a name can never
/// end the attribute early.
fn isDataName(name: []const u8) bool {
    if (name.len == 0) return false;
    const view = std.unicode.Utf8View.init(name) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        const ok = switch (cp) {
            'a'...'z', '0'...'9', '-', '.', '_' => true,
            0xB7, 0xC0...0xD6, 0xD8...0xF6, 0xF8...0x37D, 0x37F...0x1FFF => true,
            0x200C, 0x200D, 0x203F, 0x2040, 0x2070...0x218F, 0x2C00...0x2FEF => true,
            0x3001...0xD7FF, 0xF900...0xFDCF, 0xFDF0...0xFFFD, 0x10000...0xEFFFF => true,
            else => false,
        };
        // U+FFFE/U+FFFF of each plane; U+FDD0..U+FDEF and the BMP pair
        // are already outside the ranges above.
        if (!ok or cp & 0xFFFE == 0xFFFE) return false;
    }
    return true;
}

/// End the innermost open element, which must be a `tag`. In a Debug
/// build a `close` with no `tag` open panics at once. One that
/// ends a `tag` with another element still open inside it closes both
/// (in the check; the page gets only `</tag>`), and `assertBalanced`
/// reports it: on a failed `try` that is the deferred closes running
/// past skipped plain ones, not a bug.
pub fn close(h: *Html, comptime tag: Tag) void {
    if (comptime tag.kind() != .normal)
        @compileError("Html.close(." ++ @tagName(tag) ++ "): <" ++ @tagName(tag) ++ "> has no end tag; h.leaf wrote it whole");
    if (comptime check_balance) h.balance.pop(tag, @returnAddress()) catch |err| {
        // An earlier mismatch popped elements this close may have been
        // meant for: that one is the bug to report.
        h.balance.panicOnMismatch();
        switch (err) {
            error.NothingOpen => std.debug.panic("Html.close(.{t}) with no element open", .{tag}),
            error.NotOpen => std.debug.panic("Html.close(.{t}) with no <{t}> open; innermost open element: <{t}>", .{
                tag, tag, h.balance.open[h.balance.depth - 1],
            }),
        }
    };
    h.writer.print("</{s}>", .{tag.str()}) catch |err| {
        std.log.err("Html.close({s}): {}", .{ tag.str(), err });
    };
}

/// Panic unless every element opened has been closed in order: call it
/// where a page or fragment has been written in full, never on the path
/// of an error (see `close`). Does nothing outside Debug builds.
pub fn assertBalanced(h: *const Html) void {
    if (comptime !check_balance) return;
    const b = &h.balance;
    switch (b.problem() orelse return) {
        .mismatch => b.panicOnMismatch(),
        .unclosed => |tag| {
            var path_buf: [max_depth * 16]u8 = undefined;
            var path: Writer = .fixed(&path_buf);
            for (b.openTags(), 0..) |t, i| path.print("{s}{t}", .{ if (i == 0) "" else " > ", t }) catch break;
            std.debug.panic("Html: <{t}> never closed; still open: {s}", .{ tag, path.buffered() });
        },
    }
}

/// `<!DOCTYPE html>`, the first thing on a page.
pub fn doctype(h: *Html) !void {
    try h.writer.writeAll("<!DOCTYPE html>");
}

/// Escaped element content. Html writes no `script` or `style` body:
/// the browser does not unescape one (`>` would arrive as `&gt;`).
/// Scripts and stylesheets are files (`src`, `href`), and the data a
/// script needs goes in `data` attributes.
pub fn text(h: *Html, s: []const u8) !void {
    try escapeText(h.writer, s);
}

/// Format with HTML escaping (no intermediate buffer). Escapes like
/// `text`.
pub fn print(h: *Html, comptime f: []const u8, args: anytype) !void {
    try h.textWriter().print(f, args);
}

/// A writer that escapes like `text`, for a function that writes to a
/// `*Writer` (`fmt.writeDate(h.textWriter(), …)`). It has no buffer:
/// what is written is on the page, so it mixes with the other methods
/// in any order. A call that asks for buffer space (`writableSlice`,
/// `ensureUnusedCapacity`) fails with `error.WriteFailed`;
/// `sendFileAll` asserts a buffer, so it is not for this writer.
pub fn textWriter(h: *Html) *Writer {
    return &h.text_writer;
}

fn drainText(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
    const h: *Html = @alignCast(@fieldParentPtr("text_writer", w));
    for (data[0 .. data.len - 1]) |chunk| try escapeText(h.writer, chunk);
    for (0..splat) |_| try escapeText(h.writer, data[data.len - 1]);
    return Writer.countSplat(data, splat);
}

// -- Escaping --

fn escapeText(w: *Writer, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '&' => try w.writeAll("&amp;"),
            else => try w.writeByte(c),
        }
    }
}

test "print escapes formatted values" {
    var buf: [128]u8 = undefined;
    var out = Writer.fixed(&buf);
    var h: Html = .{ .writer = &out };
    try h.print("name={s} count={d}", .{ "<a&b>", 42 });
    try std.testing.expectEqualStrings("name=&lt;a&amp;b&gt; count=42", out.buffered());
}

fn escapeAttr(w: *Writer, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("&quot;"),
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            else => try w.writeByte(c),
        }
    }
}

// gen_attrs emits an empty struct for a tag superhtml does not know, so
// a misspelled tag name would surface only as a "no field" error at a
// call site. Every known tag carries the global `class`.
test "every tag has generated attrs" {
    inline for (@typeInfo(Tag).@"enum".field_names) |name| {
        const tag = @field(Tag, name);
        try std.testing.expect(@hasField(tag.Attrs(), "class"));
    }
}

test "open and close the added tags" {
    var buf: [256]u8 = undefined;
    var out = Writer.fixed(&buf);
    var h: Html = .{ .writer = &out };
    try h.open(.dl, .{ .class = "kv" });
    try h.open(.dt, .{});
    try h.text("AWB");
    h.close(.dt);
    try h.open(.dd, .{});
    try h.open(.strong, .{ .id = "awb" });
    try h.text("123");
    h.close(.strong);
    h.close(.dd);
    h.close(.dl);
    try h.open(.datalist, .{ .id = "sizes" });
    try h.open(.option, .{ .value = "42" });
    h.close(.option);
    h.close(.datalist);
    try h.open(.picture, .{});
    try h.leaf(.source, .{ .srcset = "a.webp", .type = "image/webp" });
    h.close(.picture);
    try h.open(.dialog, .{ .open = true });
    h.close(.dialog);
    try std.testing.expectEqualStrings(
        "<dl class=\"kv\"><dt>AWB</dt><dd><strong id=\"awb\">123</strong></dd></dl>" ++
            "<datalist id=\"sizes\"><option value=\"42\"></option></datalist>" ++
            "<picture><source type=\"image/webp\" srcset=\"a.webp\"></picture>" ++
            "<dialog open></dialog>",
        out.buffered(),
    );
}

test "leaf ends an SVG shape with /> and an HTML void element with >" {
    var buf: [256]u8 = undefined;
    var out = Writer.fixed(&buf);
    var h: Html = .{ .writer = &out };
    try h.leaf(.input, .{ .type = "checkbox", .checked = true });
    try h.leaf(.br, .{});
    try h.leaf(.path, .{ .d = "M0 0" });
    try h.leaf(.use, .{ .href = "#i" });
    try std.testing.expectEqualStrings(
        "<input type=\"checkbox\" checked><br>" ++
            "<path d=\"M0 0\"/><use href=\"#i\"/>",
        out.buffered(),
    );
}

test "inline SVG icon with self-closing shapes" {
    var buf: [512]u8 = undefined;
    var out = Writer.fixed(&buf);
    var h: Html = .{ .writer = &out };
    try h.open(.svg, .{
        .class = "icon",
        .width = "18",
        .height = "18",
        .viewBox = "0 0 24 24",
        .fill = "none",
        .stroke = "currentColor",
        .@"stroke-width" = "1.5",
        .@"stroke-linecap" = "round",
        .@"stroke-linejoin" = "round",
        .aria = .{ .hidden = "true" },
    });
    try h.open(.g, .{ .transform = "translate(1 1)" });
    try h.leaf(.circle, .{ .cx = "11", .cy = "11", .r = "7" });
    try h.leaf(.path, .{ .d = "m20 20-4-4", .@"fill-rule" = "evenodd" });
    try h.leaf(.rect, .{ .x = "1", .y = "2", .width = "3", .height = "4", .rx = "1" });
    try h.leaf(.line, .{ .x1 = "0", .y1 = "0", .x2 = "5", .y2 = "5" });
    try h.leaf(.polyline, .{ .points = "0,0 1,1" });
    h.close(.g);
    h.close(.svg);
    try std.testing.expectEqualStrings(
        "<svg viewBox=\"0 0 24 24\" width=\"18\" height=\"18\" class=\"icon\" fill=\"none\"" ++
            " stroke=\"currentColor\" stroke-width=\"1.5\" stroke-linecap=\"round\"" ++
            " stroke-linejoin=\"round\" aria-hidden=\"true\">" ++
            "<g transform=\"translate(1 1)\">" ++
            "<circle cx=\"11\" cy=\"11\" r=\"7\"/>" ++
            "<path d=\"m20 20-4-4\" fill-rule=\"evenodd\"/>" ++
            "<rect x=\"1\" y=\"2\" width=\"3\" height=\"4\" rx=\"1\"/>" ++
            "<line x1=\"0\" y1=\"0\" x2=\"5\" y2=\"5\"/>" ++
            "<polyline points=\"0,0 1,1\"/>" ++
            "</g></svg>",
        out.buffered(),
    );
}

test "hx-on handlers, hx-config and the SSE extension's attributes" {
    var buf: [512]u8 = undefined;
    var out: Writer = .fixed(&buf);
    var h: Html = .{ .writer = &out };
    try h.open(.form, .{ .hx = .{
        .post = "/scan",
        .config = "sse.pauseOnBackground:false",
        .on = &.{
            .{ "htmx:after:request", "if (ctx.response.status < 400) this.reset()" },
            .{ ":config:request", "a && b" },
        },
        .sse = .{ .connect = "/job/7/stream", .close = "done" },
    } });
    h.close(.form);
    try std.testing.expectEqualStrings(
        "<form hx-post=\"/scan\" hx-config=\"sse.pauseOnBackground:false\"" ++
            " hx-on:htmx:after:request=\"if (ctx.response.status &lt; 400) this.reset()\"" ++
            " hx-on::config:request=\"a &amp;&amp; b\"" ++
            " hx-sse:connect=\"/job/7/stream\" hx-sse:close=\"done\"></form>",
        out.buffered(),
    );
}

test "hx-on events are lowercase attribute-name pieces" {
    try std.testing.expect(isOnEvent("click"));
    try std.testing.expect(isOnEvent("htmx:after:request"));
    try std.testing.expect(isOnEvent("::after:request"));
    try std.testing.expect(!isOnEvent(""));
    try std.testing.expect(!isOnEvent("myEvent"));
    try std.testing.expect(!isOnEvent("click\" onload=\"x"));
    try std.testing.expect(!isOnEvent("a b"));
}

test "data attributes: several, escaped, on open and on leaf" {
    var buf: [512]u8 = undefined;
    var out = Writer.fixed(&buf);
    var h: Html = .{ .writer = &out };
    try h.open(.table, .{ .id = "items", .data = &.{
        .{ .name = "max-pairs", .value = "12" },
        .{ .name = "title", .value = "Air \"Max\" <1> & co" },
    } });
    h.close(.table);
    try h.leaf(.input, .{ .type = "hidden", .data = &.{.{ .name = "price", .value = "12.50" }} });
    try h.open(.svg, .{ .data = &.{.{ .name = "kind", .value = "icon" }} });
    try h.leaf(.path, .{ .d = "M0 0", .data = &.{.{ .name = "variant", .value = "a" }} });
    h.close(.svg);
    try h.open(.div, .{ .data = &.{} });
    h.close(.div);
    try std.testing.expectEqualStrings(
        "<table id=\"items\" data-max-pairs=\"12\" data-title=\"Air &quot;Max&quot; &lt;1&gt; &amp; co\"></table>" ++
            "<input type=\"hidden\" data-price=\"12.50\">" ++
            "<svg data-kind=\"icon\"><path d=\"M0 0\" data-variant=\"a\"/></svg>" ++
            "<div></div>",
        out.buffered(),
    );
}

test "a data attribute carries JSON longer than the scratch buffer" {
    var json: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json.deinit();
    try json.writer.writeAll("{\"prices\":[");
    for (0..1000) |i| try json.writer.print("{s}{{\"id\":{d},\"name\":\"a<b>&'\"}}", .{ if (i == 0) "" else ",", i });
    try json.writer.writeAll("]}");
    const value = json.written();
    try std.testing.expect(value.len > 4096);

    var page: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer page.deinit();
    var h: Html = .{ .writer = &page.writer };
    try h.leaf(.input, .{ .type = "hidden", .data = &.{.{ .name = "contents", .value = value }} });

    // What the browser's attribute parser would hand to JSON.parse.
    const html = page.written();
    const prefix = "<input type=\"hidden\" data-contents=\"";
    try std.testing.expectStringStartsWith(html, prefix);
    try std.testing.expectStringEndsWith(html, "\">");
    const escaped = html[prefix.len .. html.len - 2];
    try std.testing.expect(std.mem.findScalar(u8, escaped, '"') == null);
    var decoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer decoded.deinit();
    var rest = escaped;
    while (rest.len > 0) {
        const entities = [_]struct { []const u8, u8 }{ .{ "&quot;", '"' }, .{ "&amp;", '&' }, .{ "&lt;", '<' }, .{ "&gt;", '>' } };
        const matched = for (entities) |e| {
            if (std.mem.startsWith(u8, rest, e[0])) {
                try decoded.writer.writeByte(e[1]);
                rest = rest[e[0].len..];
                break true;
            }
        } else false;
        if (!matched) {
            try decoded.writer.writeByte(rest[0]);
            rest = rest[1..];
        }
    }
    try std.testing.expectEqualStrings(value, decoded.written());
}

test "custom data attribute names are XML-compatible" {
    for ([_][]const u8{
        "price", "max-pairs", "x", "a.b_c-1", "0", "-",
        "prix-été",
        "名前",
        "a\u{B7}b", // middle dot: NameChar, not NameStartChar
        "e\u{301}", // combining acute
        "x\u{EFFFD}",
    }) |name|
        try std.testing.expect(isDataName(name));
    for ([_][]const u8{
        "", "Price", "maxPairs", "a:b", "a b", "a\"b", "a=b", "a>b", "a/b", "a'b", "a\x00b",
        "\xff", // not UTF-8
        "a\u{D7}b", // ×, outside NameChar
        "x\u{FFFE}", "x\u{1FFFE}", "x\u{EFFFF}", // noncharacters
        "x\u{F0000}", // past the last NameChar range
        "x\xED\xA0\x80", // a surrogate, CESU-8 encoded
    }) |name|
        try std.testing.expect(!isDataName(name));
}

test "data does not change the error set of open and leaf" {
    const page = struct {
        fn f(h: *Html) Writer.Error!void {
            try h.open(.div, .{ .data = &.{.{ .name = "kind", .value = "a" }} });
            try h.leaf(.br, .{ .data = &.{.{ .name = "kind", .value = "b" }} });
            h.close(.div);
        }
    }.f;
    var buf: [64]u8 = undefined;
    var out = Writer.fixed(&buf);
    var h: Html = .{ .writer = &out };
    try page(&h);
    try std.testing.expectEqualStrings("<div data-kind=\"a\"><br data-kind=\"b\"></div>", out.buffered());
}

test "doctype" {
    var buf: [64]u8 = undefined;
    var out = Writer.fixed(&buf);
    var h: Html = .{ .writer = &out };
    try h.doctype();
    try h.open(.html, .{ .lang = "en" });
    h.close(.html);
    try std.testing.expectEqualStrings("<!DOCTYPE html><html lang=\"en\"></html>", out.buffered());
}

test "textWriter escapes and keeps its place among the other methods" {
    var buf: [256]u8 = undefined;
    var out = Writer.fixed(&buf);
    var h: Html = .{ .writer = &out };
    const writeDate = struct {
        fn f(w: *Writer, s: []const u8) !void {
            try w.writeAll(s[0..10]);
            try w.writeByte(' ');
            try w.print("<{d:0>2}h> {d:.2} {t}", .{ 7, 1.5, Tag.svg });
            try w.splatByteAll('&', 2);
        }
    }.f;
    try h.open(.td, .{});
    try writeDate(h.textWriter(), "2026-12-02T10:00:00Z");
    try h.text(" & ");
    try h.textWriter().writeAll("<b>");
    h.close(.td);
    try std.testing.expectError(error.WriteFailed, h.textWriter().writableSlice(1));
    try std.testing.expectEqualStrings(
        "<td>2026-12-02 &lt;07h&gt; 1.50 svg&amp;&amp; &amp; &lt;b&gt;</td>",
        out.buffered(),
    );
}

test "the tag stack follows open and close; leaf and text leave it alone" {
    if (!check_balance) return error.SkipZigTest;
    var buf: [256]u8 = undefined;
    var out = Writer.fixed(&buf);
    var h: Html = .{ .writer = &out };
    try h.doctype();
    try h.open(.html, .{});
    try h.open(.body, .{});
    try h.open(.table, .{});
    try h.open(.tr, .{});
    try std.testing.expectEqualSlices(Tag, &.{ .html, .body, .table, .tr }, h.balance.openTags());
    try h.leaf(.input, .{ .type = "checkbox" });
    try h.leaf(.br, .{});
    try h.text("x");
    try h.print("{d}", .{1});
    try h.textWriter().writeAll("y");
    try std.testing.expectEqualSlices(Tag, &.{ .html, .body, .table, .tr }, h.balance.openTags());
    h.close(.tr);
    h.close(.table);
    try std.testing.expectEqualSlices(Tag, &.{ .html, .body }, h.balance.openTags());
    try std.testing.expect(h.balance.problem() != null);
    h.close(.body);
    h.close(.html);
    try std.testing.expectEqual(null, h.balance.problem());
    h.assertBalanced();
}

test "close with nothing open, or with its tag not open, is an error" {
    if (!check_balance) return error.SkipZigTest;
    var b: Balance = .{};
    try std.testing.expectError(error.NothingOpen, b.pop(.div, @returnAddress()));
    try b.push(.div);
    try b.push(.span);
    try std.testing.expectError(error.NotOpen, b.pop(.p, @returnAddress()));
    try std.testing.expectEqualSlices(Tag, &.{ .div, .span }, b.openTags());
    try std.testing.expectEqual(null, b.mismatch);
}

test "closing an outer element with an inner one open is a mismatch at the end" {
    if (!check_balance) return error.SkipZigTest;
    var buf: [128]u8 = undefined;
    var out = Writer.fixed(&buf);
    var h: Html = .{ .writer = &out };
    try h.open(.section, .{});
    try h.open(.div, .{});
    try h.open(.span, .{});
    try h.open(.b, .{});
    h.close(.div);
    // The check pops through the `div`, as if `</div>` had ended both;
    // the first mismatch stays recorded.
    try std.testing.expectEqualSlices(Tag, &.{.section}, h.balance.openTags());
    h.close(.section);
    try std.testing.expectEqual(Balance.Problem{ .mismatch = .{ .closed = .div, .innermost = .b } }, h.balance.problem().?);
}

test "an element left open is unbalanced" {
    if (!check_balance) return error.SkipZigTest;
    var buf: [64]u8 = undefined;
    var out = Writer.fixed(&buf);
    var h: Html = .{ .writer = &out };
    try h.open(.ul, .{});
    try h.open(.li, .{});
    h.close(.li);
    try std.testing.expectEqual(Balance.Problem{ .unclosed = .ul }, h.balance.problem().?);
}

test "a failed write runs the deferred closes past a skipped plain one" {
    if (!check_balance) return error.SkipZigTest;
    // Passes writes on to `out`, except the one write after `fail_next`
    // is set, like a client that went away for a moment.
    const Flaky = struct {
        w: Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },
        out: Writer,
        fail_next: bool = false,

        fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
            const f: *@This() = @alignCast(@fieldParentPtr("w", w));
            if (f.fail_next) {
                f.fail_next = false;
                return error.WriteFailed;
            }
            return f.out.writeSplat(data, splat);
        }
    };
    const page = struct {
        fn f(h: *Html, flaky: *Flaky) !void {
            try h.open(.table, .{});
            defer h.close(.table);
            try h.open(.tbody, .{});
            try h.open(.tr, .{});
            defer h.close(.tr);
            try h.open(.td, .{});
            try h.text("a");
            flaky.fail_next = true;
            try h.open(.b, .{});
            h.close(.b);
            h.close(.td);
            h.close(.tbody);
        }
    }.f;
    var buf: [128]u8 = undefined;
    var flaky: Flaky = .{ .out = .fixed(&buf) };
    var h: Html = .{ .writer = &flaky.w };
    // No panic on the way out: the response is thrown away and
    // `assertBalanced` is not called on it. The failed `<b>` never went
    // on the stack.
    try std.testing.expectError(error.WriteFailed, page(&h, &flaky));
    try std.testing.expectEqualStrings("<table><tbody><tr><td>a</tr></table>", flaky.out.buffered());
    try std.testing.expectEqual(0, h.balance.openTags().len);
    try std.testing.expectEqual(Balance.Problem{ .mismatch = .{ .closed = .tr, .innermost = .td } }, h.balance.problem().?);
}

test "a close ends the innermost of two open elements of its tag" {
    if (!check_balance) return error.SkipZigTest;
    var b: Balance = .{};
    try b.push(.div);
    try b.push(.div);
    try b.push(.span);
    try b.pop(.div, @returnAddress());
    // The outer div stays open, for the deferred close that ends it.
    try std.testing.expectEqualSlices(Tag, &.{.div}, b.openTags());
    try b.pop(.div, @returnAddress());
    try std.testing.expectEqual(Balance.Problem{ .mismatch = .{ .closed = .div, .innermost = .span } }, b.problem().?);
}

test "the first mismatch is the one reported" {
    if (!check_balance) return error.SkipZigTest;
    var b: Balance = .{};
    try b.push(.ul);
    try b.push(.li);
    try b.push(.b);
    try b.pop(.li, @returnAddress());
    try b.push(.p);
    try b.push(.i);
    try b.pop(.ul, @returnAddress());
    try std.testing.expectEqual(Balance.Problem{ .mismatch = .{ .closed = .li, .innermost = .b } }, b.problem().?);
}

test "the stack holds max_depth elements" {
    if (!check_balance) return error.SkipZigTest;
    var b: Balance = .{};
    for (0..max_depth) |_| try b.push(.div);
    try std.testing.expectError(error.TooDeep, b.push(.span));
    for (0..max_depth) |_| try b.pop(.div, @returnAddress());
    try std.testing.expectEqual(null, b.problem());
}

test "the check takes no space outside Debug" {
    if (check_balance) return error.SkipZigTest;
    try std.testing.expectEqual(0, @sizeOf(Balance));
}
