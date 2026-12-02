//! Attributes of the SVG elements `Html.Tag` knows. Hand-written:
//! superhtml's tables, which `gen/gen_attrs.zig` turns into
//! `generated_attrs.zig`, cover HTML only.
//!
//! SVG attribute names are case- and hyphen-sensitive, and `writeAttrs`
//! prints a field name as it is, so a field is named exactly as it goes
//! on the wire (`viewBox`, `@"stroke-width"`).

const Aria = @import("generated_attrs.zig").Aria;
const Data = @import("generated_attrs.zig").Data;

pub const svg = struct {
    viewBox: ?[]const u8 = null,
    width: ?[]const u8 = null,
    height: ?[]const u8 = null,
    // Global and presentation attributes, as in every struct below.
    id: ?[]const u8 = null,
    class: ?[]const u8 = null,
    style: ?[]const u8 = null,
    transform: ?[]const u8 = null,
    opacity: ?[]const u8 = null,
    fill: ?[]const u8 = null,
    @"fill-rule": ?[]const u8 = null,
    stroke: ?[]const u8 = null,
    @"stroke-width": ?[]const u8 = null,
    @"stroke-linecap": ?[]const u8 = null,
    @"stroke-linejoin": ?[]const u8 = null,
    aria: Aria = .{},
    data: []const Data = &.{},
};

pub const g = struct {
    id: ?[]const u8 = null,
    class: ?[]const u8 = null,
    style: ?[]const u8 = null,
    transform: ?[]const u8 = null,
    opacity: ?[]const u8 = null,
    fill: ?[]const u8 = null,
    @"fill-rule": ?[]const u8 = null,
    stroke: ?[]const u8 = null,
    @"stroke-width": ?[]const u8 = null,
    @"stroke-linecap": ?[]const u8 = null,
    @"stroke-linejoin": ?[]const u8 = null,
    aria: Aria = .{},
    data: []const Data = &.{},
};

pub const defs = struct {
    id: ?[]const u8 = null,
    class: ?[]const u8 = null,
    style: ?[]const u8 = null,
    transform: ?[]const u8 = null,
    opacity: ?[]const u8 = null,
    fill: ?[]const u8 = null,
    @"fill-rule": ?[]const u8 = null,
    stroke: ?[]const u8 = null,
    @"stroke-width": ?[]const u8 = null,
    @"stroke-linecap": ?[]const u8 = null,
    @"stroke-linejoin": ?[]const u8 = null,
    aria: Aria = .{},
    data: []const Data = &.{},
};

pub const symbol = struct {
    viewBox: ?[]const u8 = null,
    x: ?[]const u8 = null,
    y: ?[]const u8 = null,
    width: ?[]const u8 = null,
    height: ?[]const u8 = null,
    id: ?[]const u8 = null,
    class: ?[]const u8 = null,
    style: ?[]const u8 = null,
    transform: ?[]const u8 = null,
    opacity: ?[]const u8 = null,
    fill: ?[]const u8 = null,
    @"fill-rule": ?[]const u8 = null,
    stroke: ?[]const u8 = null,
    @"stroke-width": ?[]const u8 = null,
    @"stroke-linecap": ?[]const u8 = null,
    @"stroke-linejoin": ?[]const u8 = null,
    aria: Aria = .{},
    data: []const Data = &.{},
};

pub const path = struct {
    d: ?[]const u8 = null,
    id: ?[]const u8 = null,
    class: ?[]const u8 = null,
    style: ?[]const u8 = null,
    transform: ?[]const u8 = null,
    opacity: ?[]const u8 = null,
    fill: ?[]const u8 = null,
    @"fill-rule": ?[]const u8 = null,
    stroke: ?[]const u8 = null,
    @"stroke-width": ?[]const u8 = null,
    @"stroke-linecap": ?[]const u8 = null,
    @"stroke-linejoin": ?[]const u8 = null,
    aria: Aria = .{},
    data: []const Data = &.{},
};

pub const circle = struct {
    cx: ?[]const u8 = null,
    cy: ?[]const u8 = null,
    r: ?[]const u8 = null,
    id: ?[]const u8 = null,
    class: ?[]const u8 = null,
    style: ?[]const u8 = null,
    transform: ?[]const u8 = null,
    opacity: ?[]const u8 = null,
    fill: ?[]const u8 = null,
    @"fill-rule": ?[]const u8 = null,
    stroke: ?[]const u8 = null,
    @"stroke-width": ?[]const u8 = null,
    @"stroke-linecap": ?[]const u8 = null,
    @"stroke-linejoin": ?[]const u8 = null,
    aria: Aria = .{},
    data: []const Data = &.{},
};

pub const ellipse = struct {
    cx: ?[]const u8 = null,
    cy: ?[]const u8 = null,
    rx: ?[]const u8 = null,
    ry: ?[]const u8 = null,
    id: ?[]const u8 = null,
    class: ?[]const u8 = null,
    style: ?[]const u8 = null,
    transform: ?[]const u8 = null,
    opacity: ?[]const u8 = null,
    fill: ?[]const u8 = null,
    @"fill-rule": ?[]const u8 = null,
    stroke: ?[]const u8 = null,
    @"stroke-width": ?[]const u8 = null,
    @"stroke-linecap": ?[]const u8 = null,
    @"stroke-linejoin": ?[]const u8 = null,
    aria: Aria = .{},
    data: []const Data = &.{},
};

pub const rect = struct {
    x: ?[]const u8 = null,
    y: ?[]const u8 = null,
    width: ?[]const u8 = null,
    height: ?[]const u8 = null,
    rx: ?[]const u8 = null,
    ry: ?[]const u8 = null,
    id: ?[]const u8 = null,
    class: ?[]const u8 = null,
    style: ?[]const u8 = null,
    transform: ?[]const u8 = null,
    opacity: ?[]const u8 = null,
    fill: ?[]const u8 = null,
    @"fill-rule": ?[]const u8 = null,
    stroke: ?[]const u8 = null,
    @"stroke-width": ?[]const u8 = null,
    @"stroke-linecap": ?[]const u8 = null,
    @"stroke-linejoin": ?[]const u8 = null,
    aria: Aria = .{},
    data: []const Data = &.{},
};

pub const line = struct {
    x1: ?[]const u8 = null,
    y1: ?[]const u8 = null,
    x2: ?[]const u8 = null,
    y2: ?[]const u8 = null,
    id: ?[]const u8 = null,
    class: ?[]const u8 = null,
    style: ?[]const u8 = null,
    transform: ?[]const u8 = null,
    opacity: ?[]const u8 = null,
    fill: ?[]const u8 = null,
    @"fill-rule": ?[]const u8 = null,
    stroke: ?[]const u8 = null,
    @"stroke-width": ?[]const u8 = null,
    @"stroke-linecap": ?[]const u8 = null,
    @"stroke-linejoin": ?[]const u8 = null,
    aria: Aria = .{},
    data: []const Data = &.{},
};

pub const polyline = struct {
    points: ?[]const u8 = null,
    id: ?[]const u8 = null,
    class: ?[]const u8 = null,
    style: ?[]const u8 = null,
    transform: ?[]const u8 = null,
    opacity: ?[]const u8 = null,
    fill: ?[]const u8 = null,
    @"fill-rule": ?[]const u8 = null,
    stroke: ?[]const u8 = null,
    @"stroke-width": ?[]const u8 = null,
    @"stroke-linecap": ?[]const u8 = null,
    @"stroke-linejoin": ?[]const u8 = null,
    aria: Aria = .{},
    data: []const Data = &.{},
};

pub const polygon = struct {
    points: ?[]const u8 = null,
    id: ?[]const u8 = null,
    class: ?[]const u8 = null,
    style: ?[]const u8 = null,
    transform: ?[]const u8 = null,
    opacity: ?[]const u8 = null,
    fill: ?[]const u8 = null,
    @"fill-rule": ?[]const u8 = null,
    stroke: ?[]const u8 = null,
    @"stroke-width": ?[]const u8 = null,
    @"stroke-linecap": ?[]const u8 = null,
    @"stroke-linejoin": ?[]const u8 = null,
    aria: Aria = .{},
    data: []const Data = &.{},
};

pub const use = struct {
    href: ?[]const u8 = null,
    x: ?[]const u8 = null,
    y: ?[]const u8 = null,
    width: ?[]const u8 = null,
    height: ?[]const u8 = null,
    id: ?[]const u8 = null,
    class: ?[]const u8 = null,
    style: ?[]const u8 = null,
    transform: ?[]const u8 = null,
    opacity: ?[]const u8 = null,
    fill: ?[]const u8 = null,
    @"fill-rule": ?[]const u8 = null,
    stroke: ?[]const u8 = null,
    @"stroke-width": ?[]const u8 = null,
    @"stroke-linecap": ?[]const u8 = null,
    @"stroke-linejoin": ?[]const u8 = null,
    aria: Aria = .{},
    data: []const Data = &.{},
};
