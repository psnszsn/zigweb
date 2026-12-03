const Html = @This();
const std = @import("std");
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

/// Start an element with content. Every `open` has exactly one `close`;
/// an element without one goes through `leaf`.
pub fn open(h: *Html, comptime tag: Tag, attrs: tag.Attrs()) !void {
    if (comptime tag.kind() != .normal)
        @compileError("Html.open(." ++ @tagName(tag) ++ "): <" ++ @tagName(tag) ++ "> has no end tag; use h.leaf");
    try h.writer.print("<{s}", .{tag.str()});
    try writeAttrs(h.writer, attrs);
    try h.writer.writeAll(">");
    h.scratch_used = 0;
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

pub fn close(h: *Html, comptime tag: Tag) void {
    if (comptime tag.kind() != .normal)
        @compileError("Html.close(." ++ @tagName(tag) ++ "): <" ++ @tagName(tag) ++ "> has no end tag; h.leaf wrote it whole");
    h.writer.print("</{s}>", .{tag.str()}) catch |err| {
        std.log.err("Html.close({s}): {}", .{ tag.str(), err });
    };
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
