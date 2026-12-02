const Html = @This();
const std = @import("std");
const Writer = std.Io.Writer;
const generated_attrs = @import("generated_attrs.zig");
const svg_attrs = @import("svg_attrs.zig");

writer: *Writer,
scratch: [4096]u8 = undefined,
scratch_used: usize = 0,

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
    // The `?[]const u8` gate skips the non-string `inherited`/`status` fields.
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

pub fn close(h: *Html, comptime tag: Tag) void {
    if (comptime tag.kind() != .normal)
        @compileError("Html.close(." ++ @tagName(tag) ++ "): <" ++ @tagName(tag) ++ "> has no end tag; h.leaf wrote it whole");
    h.writer.print("</{s}>", .{tag.str()}) catch |err| {
        std.log.err("Html.close({s}): {}", .{ tag.str(), err });
    };
}

/// Escaped element content. The content of `script` and `style` is raw
/// text the browser does not unescape (`>` would arrive as `&gt;`), so
/// write it with `raw`.
pub fn text(h: *Html, s: []const u8) !void {
    try escapeText(h.writer, s);
}

pub fn raw(h: *Html, s: []const u8) !void {
    try h.writer.writeAll(s);
}

/// Format with HTML escaping (no intermediate buffer). Escapes like
/// `text`, so not for script or style content either.
pub fn print(h: *Html, comptime f: []const u8, args: anytype) !void {
    var esc: EscapingWriter = .{ .out = h.writer };
    try esc.writer.print(f, args);
}

const EscapingWriter = struct {
    out: *Writer,
    writer: Writer = .{
        .buffer = &.{},
        .vtable = &.{ .drain = drain },
    },

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *EscapingWriter = @alignCast(@fieldParentPtr("writer", w));
        for (data[0 .. data.len - 1]) |chunk| try escapeText(self.out, chunk);
        for (0..splat) |_| try escapeText(self.out, data[data.len - 1]);
        return Writer.countSplat(data, splat);
    }
};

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
