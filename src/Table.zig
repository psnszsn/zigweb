//! Filterable, paginated HTML table renderer.

const Table = @This();

base_path: []const u8,
table_id: []const u8,
filters_spec: []const FilterSpec,
filter_values: []const FilterValue,
page: usize,
size: usize,
columns: []const ColumnSpec,

rows_ctx: *anyopaque,
next_row: *const fn (rows_ctx: *anyopaque, out: *zqlite.Row) bool,
render_cell: *const fn (row: *zqlite.Row, column: []const u8, h: *Html) anyerror!void,
/// Set via the `rowIdFn` arg to `forRows` to emit `<tr id="…">` for
/// htmx-targeted partial swaps. Returned slice must alias `buf`.
row_id_fn: ?*const fn (buf: []u8, row: *zqlite.Row) []const u8 = null,
/// Set via the `valueCellFn` arg to `forRows` to enable the CSV
/// export link in the footer and `writeCsv`.
value_cell: ?*const fn (row: *zqlite.Row, column: []const u8, w: *std.Io.Writer) anyerror!void = null,
/// Current instant, used to resolve `date_range` filter presets.
/// Null → presets are omitted. Set via `forRows`' `now` option.
now: ?zeit.Instant = null,
/// Set via the `colspan_fn` option to let a cell span multiple columns.
/// Returns how many columns the cell for `column` occupies in this row
/// (1 = normal); the spanned-over columns are skipped for that row.
colspan: ?*const fn (row: *zqlite.Row, column: []const u8) usize = null,

/// `RowT` is the row type of the query that produced `rows`:
/// `database.Row(Q.spec(.x))`.
pub fn forRows(
    comptime RowT: type,
    comptime renderCellFn: fn (RowT, std.meta.FieldEnum(RowT.Cols), *Html) anyerror!void,
    comptime rowIdFn: ?fn (buf: []u8, row: RowT) []const u8,
    comptime valueCellFn: ?fn (RowT, std.meta.FieldEnum(RowT.Cols), *std.Io.Writer) anyerror!void,
    rows: *database.Rows(RowT.spec),
    opts: struct {
        base_path: []const u8,
        table_id: []const u8,
        filters_spec: []const FilterSpec,
        filter_values: []const FilterValue,
        page: usize,
        size: usize,
        columns: []const ColumnSpec,
        now: ?zeit.Instant = null,
        /// Built with `colspanAdapter(RowT, fn)`; lets a cell span columns.
        colspan_fn: ?*const fn (row: *zqlite.Row, column: []const u8) usize = null,
    },
) Table {
    const Iter = database.Rows(RowT.spec);
    const Field = std.meta.FieldEnum(RowT.Cols);
    const adapter = struct {
        fn next(ctx: *anyopaque, out: *zqlite.Row) bool {
            const it: *Iter = @ptrCast(@alignCast(ctx));
            const r = it.next() orelse return false;
            out.* = r.row;
            return true;
        }
        fn cell(slot: *zqlite.Row, column: []const u8, h: *Html) anyerror!void {
            const r: RowT = .{ .row = slot.* };
            const field = std.meta.stringToEnum(Field, column) orelse return error.UnknownColumn;
            try renderCellFn(r, field, h);
        }
        fn rid(buf: []u8, slot: *zqlite.Row) []const u8 {
            const r: RowT = .{ .row = slot.* };
            return rowIdFn.?(buf, r);
        }
        fn val(slot: *zqlite.Row, column: []const u8, w: *std.Io.Writer) anyerror!void {
            const r: RowT = .{ .row = slot.* };
            const field = std.meta.stringToEnum(Field, column) orelse return error.UnknownColumn;
            try valueCellFn.?(r, field, w);
        }
    };
    return .{
        .base_path = opts.base_path,
        .table_id = opts.table_id,
        .filters_spec = opts.filters_spec,
        .filter_values = opts.filter_values,
        .page = opts.page,
        .size = opts.size,
        .columns = opts.columns,
        .rows_ctx = rows,
        .next_row = adapter.next,
        .render_cell = adapter.cell,
        .row_id_fn = if (rowIdFn != null) adapter.rid else null,
        .value_cell = if (valueCellFn != null) adapter.val else null,
        .now = opts.now,
        .colspan = opts.colspan_fn,
    };
}

/// Erases a typed colspan function into the pointer `forRows`' `colspan_fn`
/// option expects. `f` returns how many columns the cell for `field`
/// occupies in a given row (1 = normal).
pub fn colspanAdapter(
    comptime RowT: type,
    comptime f: fn (RowT, std.meta.FieldEnum(RowT.Cols)) usize,
) *const fn (*zqlite.Row, []const u8) usize {
    return struct {
        fn wrap(slot: *zqlite.Row, column: []const u8) usize {
            const r: RowT = .{ .row = slot.* };
            const field = std.meta.stringToEnum(std.meta.FieldEnum(RowT.Cols), column) orelse return 1;
            return f(r, field);
        }
    }.wrap;
}

pub fn render(self: Table, h: *Html, total: usize) !void {
    try renderFilterPanel(h, self.base_path, self.table_id, self.filters_spec, self.filter_values, self.page, self.size, self.value_cell != null, self.now);
    try self.renderTableBody(h);
    try renderSpecPagination(h, self.base_path, self.table_id, self.filters_spec, self.filter_values, self.page, self.size, .{
        .page = self.page,
        .size = self.size,
        .total = total,
    });
}

fn renderTableBody(self: Table, h: *Html) !void {
    try h.open(.div, .{ .class = "table-scroll" });
    defer h.close(.div);
    try h.open(.table, .{});
    defer h.close(.table);

    {
        try h.open(.thead, .{});
        defer h.close(.thead);
        try h.open(.tr, .{});
        defer h.close(.tr);
        for (self.columns) |col| {
            try h.open(.th, .{ .class = col.class });
            defer h.close(.th);
            try h.text(col.header);
        }
    }

    try h.open(.tbody, .{});
    defer h.close(.tbody);

    var slot: zqlite.Row = undefined;
    var any: bool = false;
    while (self.next_row(self.rows_ctx, &slot)) {
        any = true;
        if (self.row_id_fn) |rid_fn| {
            var rid_buf: [64]u8 = undefined;
            try h.open(.tr, .{ .id = rid_fn(&rid_buf, &slot) });
        } else {
            try h.open(.tr, .{});
        }
        defer h.close(.tr);
        var ci: usize = 0;
        while (ci < self.columns.len) {
            const col = self.columns[ci];
            const span: usize = if (self.colspan) |f| @max(1, f(&slot, col.name)) else 1;
            {
                try h.open(.td, .{
                    .class = col.class,
                    .colspan = if (span > 1) try h.fmt("{d}", .{span}) else null,
                });
                defer h.close(.td);
                try self.render_cell(&slot, col.name, h);
            }
            ci += span;
        }
    }

    if (!any) {
        try h.open(.tr, .{ .class = "empty-row" });
        defer h.close(.tr);
        try h.open(.td, .{ .colspan = try h.fmt("{d}", .{self.columns.len}) });
        defer h.close(.td);
        try self.renderEmptyState(h);
    }
}

/// Says which filters left the table empty, defaults included, since a
/// default leaves no pill value to read it from.
fn renderEmptyState(self: Table, h: *Html) !void {
    try h.text("No results");
    var listed: usize = 0;
    var clearable = false;
    for (self.filters_spec, self.filter_values[0..self.filters_spec.len]) |f, v| {
        const selected = filterSelected(f, v);
        if (selected) clearable = true;
        if (!selected and f.default_value == null) continue;
        try h.text(if (listed == 0) " for " else " · ");
        listed += 1;
        try h.text(f.label);
        try h.text(": ");
        if (selected) {
            try renderFilterValueText(h, f, v);
        } else {
            try renderDefaultText(h, f);
        }
    }
    if (!clearable) return;
    var hash_buf: [64]u8 = undefined;
    const hash_target = std.fmt.bufPrint(&hash_buf, "#{s}", .{self.table_id}) catch self.table_id;
    try h.text(". ");
    try h.open(.a, .{
        .href = self.base_path,
        .class = "empty-clear",
        .hx = .{ .get = self.base_path, .target = hash_target, .swap = "outerHTML", .push_url = "true" },
    });
    defer h.close(.a);
    try h.text("Clear filters");
}

pub const PaginationSpec = struct {
    page: usize,
    size: usize,
    total: usize,
};

pub const ChoiceOption = struct {
    value: []const u8,
    label: []const u8,
    description: ?[]const u8 = null,
};

/// Shared tag set for `FilterKind` and `FilterValue` — same variant
/// names so a switch on the kind matches a switch on the value.
pub const FilterTag = enum { choice, text_dropdown, search, date_range };

pub const FilterKind = union(FilterTag) {
    choice: struct {
        options: []const ChoiceOption,
        multi: bool = false,
    },
    text_dropdown: struct { placeholder: []const u8 = "Search…" },
    /// Inline input — no dropdown, renders as a flush search bar.
    search: struct { placeholder: []const u8 = "Search…" },
    date_range,
};

pub const FilterSpec = struct {
    key: []const u8,
    label: []const u8,
    kind: FilterKind,
    /// Pinned filters are always visible; others only appear when set
    /// or when added via "+ Add filter".
    pinned: bool = false,
    /// Treats this value as the default — no pill, and URL omits the key.
    default_value: ?[]const u8 = null,
};

/// Runtime value parallel to a `FilterSpec`. The active variant must
/// match `FilterSpec.kind`; caller passes a `[]const FilterValue`
/// slice the same length as the spec.
pub const FilterValue = union(FilterTag) {
    choice: ?[]const u8, // CSV (`"open,done"`); null = not set
    text_dropdown: ?[]const u8,
    search: ?[]const u8,
    date_range: DateRange,

    pub const DateRange = struct {
        from: ?[]const u8 = null,
        to: ?[]const u8 = null,
    };

    pub fn empty(kind: FilterKind) FilterValue {
        return switch (kind) {
            .choice => .{ .choice = null },
            .text_dropdown => .{ .text_dropdown = null },
            .search => .{ .search = null },
            .date_range => .{ .date_range = .{} },
        };
    }
};

pub const BuildUrlOverride = union(enum) {
    none,
    set_page: usize,
    /// `op = .toggle` flips membership in a multi-choice CSV;
    /// `op = .set` overwrites for any kind.
    set_filter: struct {
        key: []const u8,
        value: ?[]const u8,
        op: enum { set, toggle } = .set,
    },
    /// Overwrite a `date_range` filter's from/to bounds — used by the
    /// preset buttons. An empty string clears that bound.
    set_date_range: struct {
        key: []const u8,
        from: []const u8,
        to: []const u8,
    },
    clear_filter: struct { key: []const u8 },
};

// ── Helpers ─────────────────────────────────────────────────────────

pub fn choiceContains(field: ?[]const u8, value: []const u8) bool {
    const s = field orelse return false;
    if (s.len == 0) return false;
    var it = std.mem.tokenizeScalar(u8, s, ',');
    while (it.next()) |tok| if (std.mem.eql(u8, tok, value)) return true;
    return false;
}

pub fn choiceToggle(buf: []u8, field: ?[]const u8, value: []const u8) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    var first = true;
    var found = false;
    if (field) |s| {
        var it = std.mem.tokenizeScalar(u8, s, ',');
        while (it.next()) |tok| {
            if (std.mem.eql(u8, tok, value)) {
                found = true;
                continue;
            }
            if (!first) w.writeByte(',') catch break;
            w.writeAll(tok) catch break;
            first = false;
        }
    }
    if (!found) {
        if (!first) w.writeByte(',') catch return buf[0..w.end];
        w.writeAll(value) catch return buf[0..w.end];
    }
    return buf[0..w.end];
}

/// Tokens come from untrusted URL input; JSON-escape each so a `"`
/// or `\` doesn't produce malformed JSON (which would `db.fatal`).
pub fn choiceToJsonArray(buf: []u8, csv: ?[]const u8) ?[]const u8 {
    const s = csv orelse return null;
    if (s.len == 0) return null;
    var w = std.Io.Writer.fixed(buf);
    w.writeByte('[') catch return null;
    var it = std.mem.tokenizeScalar(u8, s, ',');
    var first = true;
    while (it.next()) |tok| {
        if (!first) w.writeByte(',') catch return null;
        std.json.Stringify.encodeJsonString(tok, .{}, &w) catch return null;
        first = false;
    }
    w.writeByte(']') catch return null;
    return buf[0..w.end];
}

pub fn isHxRequest(request: *std.http.Server.Request) bool {
    var iter = request.iterateHeaders();
    while (iter.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "hx-request")) {
            return std.mem.eql(u8, h.value, "true");
        }
    }
    return false;
}

pub fn hasFilterKey(spec: []const FilterSpec, key: []const u8) bool {
    for (spec) |f| if (std.mem.eql(u8, f.key, key)) return true;
    return false;
}

/// Decoded text is written into `qp_buf` and returned slices alias
/// it — `qp_buf` must outlive the values. `out.len >= spec.len`.
pub fn parseFilterValues(
    spec: []const FilterSpec,
    query: []const u8,
    qp_buf: []u8,
    out: []FilterValue,
) struct { page: ?usize, size: ?usize } {
    std.debug.assert(out.len >= spec.len);
    for (spec, out[0..spec.len]) |f, *v| v.* = FilterValue.empty(f.kind);

    var page: ?usize = null;
    var size: ?usize = null;
    var cursor: usize = 0;

    var reader = std.Io.Reader.fixed(query);
    var it = query_parse.FormIterator.init(&reader);
    while (it.next() catch null) |pair| {
        if (pair.eql_key("page")) {
            page = decodeUsize(pair) orelse continue;
            continue;
        }
        if (pair.eql_key("size")) {
            size = decodeUsize(pair) orelse continue;
            continue;
        }
        for (spec, out[0..spec.len]) |f, *v| {
            const slot: enum { none, plain, from, to } = blk: {
                switch (f.kind) {
                    .date_range => {
                        var key_buf: [128]u8 = undefined;
                        const fk = std.fmt.bufPrint(&key_buf, "{s}_from", .{f.key}) catch break :blk .none;
                        if (pair.eql_key(fk)) break :blk .from;
                        const tk = std.fmt.bufPrint(&key_buf, "{s}_to", .{f.key}) catch break :blk .none;
                        if (pair.eql_key(tk)) break :blk .to;
                        break :blk .none;
                    },
                    else => break :blk if (pair.eql_key(f.key)) .plain else .none,
                }
            };
            if (slot == .none) continue;

            var w = std.Io.Writer.fixed(qp_buf[cursor..]);
            _ = pair.value_reader.streamRemaining(&w) catch break;
            const decoded = qp_buf[cursor..][0..w.end];
            cursor += w.end;

            switch (f.kind) {
                .choice => v.* = .{ .choice = if (decoded.len == 0) null else decoded },
                .text_dropdown => v.* = .{ .text_dropdown = if (decoded.len == 0) null else decoded },
                .search => v.* = .{ .search = if (decoded.len == 0) null else decoded },
                .date_range => switch (slot) {
                    .from => v.date_range.from = if (decoded.len == 0) null else decoded,
                    .to => v.date_range.to = if (decoded.len == 0) null else decoded,
                    else => unreachable,
                },
            }
            break;
        }
    }
    return .{ .page = page, .size = size };
}

fn decodeUsize(pair: *query_parse.FormIterator.Pair) ?usize {
    var buf: [32]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    _ = pair.value_reader.streamRemaining(&w) catch return null;
    return std.fmt.parseInt(usize, w.buffered(), 10) catch null;
}

// ── URL builder ─────────────────────────────────────────────────────

/// Page resets to 1 on filter mutations and is preserved on `set_page`.
pub fn buildUrlFromSpec(
    buf: []u8,
    base_path: []const u8,
    spec: []const FilterSpec,
    values: []const FilterValue,
    page: usize,
    size: usize,
    override: BuildUrlOverride,
) []const u8 {
    std.debug.assert(values.len >= spec.len);
    var w = std.Io.Writer.fixed(buf);
    w.writeAll(base_path) catch return overflow(base_path, buf.len);
    var sep: u8 = '?';

    for (spec, values[0..spec.len]) |f, v| {
        switch (f.kind) {
            .choice => |c| {
                var toggle_buf: [256]u8 = undefined;
                const cur = v.choice;
                const new_value: ?[]const u8 = blk: {
                    switch (override) {
                        .clear_filter => |cf| if (std.mem.eql(u8, cf.key, f.key)) break :blk null,
                        .set_filter => |sf| if (std.mem.eql(u8, sf.key, f.key)) switch (sf.op) {
                            .set => break :blk sf.value,
                            .toggle => {
                                if (!c.multi) break :blk sf.value;
                                const vv = sf.value orelse break :blk cur;
                                const out = choiceToggle(&toggle_buf, cur, vv);
                                if (out.len == 0) break :blk null;
                                break :blk out;
                            },
                        },
                        else => {},
                    }
                    break :blk cur;
                };
                writeFilterParam(&w, &sep, base_path, buf.len, f, new_value) orelse return overflow(base_path, buf.len);
            },
            .text_dropdown => {
                const cur = v.text_dropdown;
                const new_value: ?[]const u8 = blk: {
                    switch (override) {
                        .clear_filter => |cf| if (std.mem.eql(u8, cf.key, f.key)) break :blk null,
                        .set_filter => |sf| if (std.mem.eql(u8, sf.key, f.key)) break :blk sf.value,
                        else => {},
                    }
                    break :blk cur;
                };
                writeFilterParam(&w, &sep, base_path, buf.len, f, new_value) orelse return overflow(base_path, buf.len);
            },
            .search => {
                const cur = v.search;
                const new_value: ?[]const u8 = blk: {
                    switch (override) {
                        .clear_filter => |cf| if (std.mem.eql(u8, cf.key, f.key)) break :blk null,
                        .set_filter => |sf| if (std.mem.eql(u8, sf.key, f.key)) break :blk sf.value,
                        else => {},
                    }
                    break :blk cur;
                };
                writeFilterParam(&w, &sep, base_path, buf.len, f, new_value) orelse return overflow(base_path, buf.len);
            },
            .date_range => {
                var from_v: []const u8 = if (v.date_range.from) |s| s else "";
                var to_v: []const u8 = if (v.date_range.to) |s| s else "";
                switch (override) {
                    .clear_filter => |cf| if (std.mem.eql(u8, cf.key, f.key)) continue,
                    .set_date_range => |sd| if (std.mem.eql(u8, sd.key, f.key)) {
                        from_v = sd.from;
                        to_v = sd.to;
                    },
                    else => {},
                }
                if (from_v.len > 0) {
                    w.writeByte(sep) catch return overflow(base_path, buf.len);
                    sep = '&';
                    w.print("{s}_from=", .{f.key}) catch return overflow(base_path, buf.len);
                    writeEncodedTo(&w, from_v);
                }
                if (to_v.len > 0) {
                    w.writeByte(sep) catch return overflow(base_path, buf.len);
                    sep = '&';
                    w.print("{s}_to=", .{f.key}) catch return overflow(base_path, buf.len);
                    writeEncodedTo(&w, to_v);
                }
            },
        }
    }

    const eff_page: usize = switch (override) {
        .set_page => |p| p,
        .none => page,
        else => 1,
    };
    w.print("{c}page={d}&size={d}", .{ sep, eff_page, size }) catch return overflow(base_path, buf.len);

    return buf[0..w.end];
}

fn writeFilterParam(
    w: *std.Io.Writer,
    sep: *u8,
    base_path: []const u8,
    cap: usize,
    f: FilterSpec,
    value: ?[]const u8,
) ?void {
    _ = base_path;
    _ = cap;
    const v = value orelse return {};
    if (v.len == 0) return {};
    if (f.default_value) |dv| if (std.mem.eql(u8, v, dv)) return {};
    w.writeByte(sep.*) catch return null;
    sep.* = '&';
    w.writeAll(f.key) catch return null;
    w.writeByte('=') catch return null;
    writeEncodedTo(w, v);
    return {};
}

fn writeEncodedTo(w: *std.Io.Writer, raw: []const u8) void {
    (std.Uri.Component{ .raw = raw }).formatEscaped(w) catch {};
}

fn overflow(base: []const u8, cap: usize) []const u8 {
    std.log.warn("table.buildUrlFromSpec: URL exceeds {d}-byte buffer; falling back to '{s}'", .{ cap, base });
    return base;
}

// ── CSV export ──────────────────────────────────────────────────────

/// True if the query string contains `export=csv`.
pub fn isCsvExportRequest(query: []const u8) bool {
    var reader = std.Io.Reader.fixed(query);
    var it = query_parse.FormIterator.init(&reader);
    while (it.next() catch null) |pair| {
        if (!pair.eql_key("export")) continue;
        var buf: [16]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        _ = pair.value_reader.streamRemaining(&w) catch return false;
        return std.mem.eql(u8, w.buffered(), "csv");
    }
    return false;
}

/// RFC 4180: quote a field if it contains `,`, `"`, `\r`, or `\n`;
/// double up internal quotes.
fn writeCsvField(w: *std.Io.Writer, raw: []const u8) !void {
    var needs_quote = false;
    for (raw) |b| switch (b) {
        ',', '"', '\r', '\n' => {
            needs_quote = true;
            break;
        },
        else => {},
    };
    if (!needs_quote) {
        try w.writeAll(raw);
        return;
    }
    try w.writeByte('"');
    for (raw) |b| {
        if (b == '"') try w.writeAll("\"\"") else try w.writeByte(b);
    }
    try w.writeByte('"');
}

/// Streams the full table contents as CSV. Iterates `next_row` and
/// calls `value_cell` for each column; caller must ensure the row
/// iterator is the unfiltered/unpaginated source they want exported.
/// Errors with `error.NoValueCell` if `value_cell` was not set.
pub fn writeCsv(self: Table, w: *std.Io.Writer) !void {
    if (self.value_cell == null) return error.NoValueCell;

    for (self.columns, 0..) |col, i| {
        if (i > 0) try w.writeByte(',');
        try writeCsvField(w, col.header);
    }
    try w.writeAll("\r\n");

    var slot: zqlite.Row = undefined;
    while (self.next_row(self.rows_ctx, &slot)) {
        var field_buf: [4096]u8 = undefined;
        for (self.columns, 0..) |col, i| {
            if (i > 0) try w.writeByte(',');
            var fw = std.Io.Writer.fixed(&field_buf);
            try self.value_cell.?(&slot, col.name, &fw);
            try writeCsvField(w, fw.buffered());
        }
        try w.writeAll("\r\n");
    }
}

// ── Filter-state predicates ─────────────────────────────────────────

fn choiceLabelOf(options: []const ChoiceOption, value: []const u8) []const u8 {
    for (options) |opt| {
        if (std.mem.eql(u8, opt.value, value)) return opt.label;
    }
    return value;
}

fn filterSelected(f: FilterSpec, v: FilterValue) bool {
    return switch (f.kind) {
        .choice => blk: {
            const s = v.choice orelse break :blk false;
            if (s.len == 0) break :blk false;
            if (f.default_value) |dv| if (std.mem.eql(u8, s, dv)) break :blk false;
            break :blk true;
        },
        .text_dropdown => blk: {
            const s = v.text_dropdown orelse break :blk false;
            if (s.len == 0) break :blk false;
            if (f.default_value) |dv| if (std.mem.eql(u8, s, dv)) break :blk false;
            break :blk true;
        },
        .search => blk: {
            const s = v.search orelse break :blk false;
            if (s.len == 0) break :blk false;
            if (f.default_value) |dv| if (std.mem.eql(u8, s, dv)) break :blk false;
            break :blk true;
        },
        .date_range => blk: {
            const dr = v.date_range;
            const from_set = if (dr.from) |s| s.len > 0 else false;
            const to_set = if (dr.to) |s| s.len > 0 else false;
            break :blk from_set or to_set;
        },
    };
}

fn filterVisible(f: FilterSpec, v: FilterValue) bool {
    if (f.pinned) return true;
    return filterSelected(f, v);
}

// ── Spec-driven render functions ────────────────────────────────────

pub fn renderFilterPanel(
    h: *Html,
    base_path: []const u8,
    table_id: []const u8,
    spec: []const FilterSpec,
    values: []const FilterValue,
    page: usize,
    size: usize,
    export_available: bool,
    now: ?zeit.Instant,
) !void {
    try h.open(.div, .{ .class = "filter-bar" });
    defer h.close(.div);

    var any_hidden = false;
    for (spec, values[0..spec.len], 0..) |f, v, i| {
        if (filterVisible(f, v)) {
            try renderFilterPill(h, base_path, table_id, spec, values, page, size, i, now);
        } else {
            any_hidden = true;
        }
    }

    if (any_hidden) try renderAddFilter(h, base_path, table_id, spec, values, page, size);

    if (export_available) try renderExportPill(h, base_path);
}

fn renderExportPill(h: *Html, base_path: []const u8) !void {
    try h.open(.a, .{
        .class = "filter-pill export-pill",
        .href = try h.fmt("{s}?export=csv", .{base_path}),
        .download = "",
        .title = "Export all data (ignores filters)",
        .aria = .{ .label = "Export CSV" },
    });
    defer h.close(.a);
    try h.open(.svg, .{
        .width = "16",
        .height = "16",
        .viewBox = "0 0 24 24",
        .fill = "none",
        .stroke = "currentColor",
        .@"stroke-width" = "2",
        .@"stroke-linecap" = "round",
        .@"stroke-linejoin" = "round",
        .aria = .{ .hidden = "true" },
    });
    defer h.close(.svg);
    try h.leaf(.path, .{ .d = "M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4" });
    try h.leaf(.polyline, .{ .points = "7 10 12 15 17 10" });
    try h.leaf(.line, .{ .x1 = "12", .y1 = "15", .x2 = "12", .y2 = "3" });
}

pub fn renderOneFilterPill(
    h: *Html,
    base_path: []const u8,
    table_id: []const u8,
    spec: []const FilterSpec,
    values: []const FilterValue,
    page: usize,
    size: usize,
    key: []const u8,
    now: ?zeit.Instant,
) !void {
    for (spec, 0..) |f, i| {
        if (std.mem.eql(u8, f.key, key)) {
            try renderFilterPill(h, base_path, table_id, spec, values, page, size, i, now);
            try h.open(.span, .{
                .id = try h.fmt("add-filter-menu-{s}-{s}", .{ table_id, f.key }),
                .hx = .{ .swap_oob = "delete" },
            });
            h.close(.span);
            return;
        }
    }
}

fn renderFilterPill(
    h: *Html,
    base_path: []const u8,
    table_id: []const u8,
    spec: []const FilterSpec,
    values: []const FilterValue,
    page: usize,
    size: usize,
    idx: usize,
    now: ?zeit.Instant,
) !void {
    const f = spec[idx];
    const v = values[idx];

    if (f.kind == .search) {
        try renderSearchPill(h, base_path, table_id, spec, values, size, idx);
        return;
    }

    if (f.kind == .choice and !f.kind.choice.multi) {
        try renderChoiceSelectPill(h, base_path, table_id, spec, values, page, size, idx);
        return;
    }

    var hash_buf: [64]u8 = undefined;
    const hash_target = std.fmt.bufPrint(&hash_buf, "#{s}", .{table_id}) catch table_id;

    const selected = filterSelected(f, v);
    const wrap_class: []const u8 = if (selected) "filter-pill is-selected" else "filter-pill";
    try h.open(.div, .{ .class = wrap_class });
    defer h.close(.div);

    var name_buf: [80]u8 = undefined;
    const details_name = std.fmt.bufPrint(&name_buf, "filter-bar-{s}", .{table_id}) catch "filter-bar";

    const multi = f.kind == .choice and f.kind.choice.multi;
    {
        try h.open(.details, .{
            .class = "filter-details",
            .name = details_name,
            .id = if (multi) try h.fmt("filter-pop-{s}-{s}", .{ table_id, f.key }) else null,
        });
        defer h.close(.details);

        {
            try h.open(.summary, .{ .class = "pill-body" });
            defer h.close(.summary);
            try renderPillSummaryText(h, f, v, selected);
        }

        try renderPillPopover(h, base_path, hash_target, spec, values, page, size, idx, now);
    }

    // Touch devices collapse a <select multiple> to one row and open their
    // own picker for it, so the popover would only be an extra tap. This
    // second select is laid invisibly over the pill by the stylesheet under
    // `@media (pointer: coarse)` (and hidden otherwise): a tap on the pill
    // opens the native picker directly and the popover is never reached.
    if (multi) {
        try h.open(.form, .{ .class = "pill-native-multi" });
        defer h.close(.form);
        try renderMultiSelect(h, base_path, hash_target, f, v, .{ .class = "pill-native-select" });
        try renderHiddenFilterInputs(h, spec, values, f.key);
        try renderHiddenPagination(h, size);
    }

    if (selected) {
        var url_buf: [512]u8 = undefined;
        const clear_url = buildUrlFromSpec(&url_buf, base_path, spec, values, page, size, .{ .clear_filter = .{ .key = f.key } });
        try h.open(.a, .{
            .class = "pill-clear",
            .href = clear_url,
            .hx = .{
                .get = clear_url,
                .target = hash_target,
                .swap = "outerHTML",
                .push_url = "true",
            },
            .title = "Remove filter",
        });
        defer h.close(.a);
        try h.text("×");
    }
}

fn renderSearchPill(
    h: *Html,
    base_path: []const u8,
    table_id: []const u8,
    spec: []const FilterSpec,
    values: []const FilterValue,
    size: usize,
    idx: usize,
) !void {
    const f = spec[idx];
    const v = values[idx];
    const sx = f.kind.search;

    var hash_buf: [64]u8 = undefined;
    const hash_target = std.fmt.bufPrint(&hash_buf, "#{s}", .{table_id}) catch table_id;

    try h.open(.form, .{
        .class = "filter-pill search-pill",
        .hx = .{
            .get = base_path,
            .target = hash_target,
            .swap = "outerHTML",
            .push_url = "true",
        },
    });
    defer h.close(.form);

    try h.leaf(.input, .{
        .type = "search",
        .name = f.key,
        .value = v.search orelse "",
        .placeholder = sx.placeholder,
    });
    try renderHiddenFilterInputs(h, spec, values, f.key);
    try renderHiddenPagination(h, size);
}

fn renderChoiceSelectPill(
    h: *Html,
    base_path: []const u8,
    table_id: []const u8,
    spec: []const FilterSpec,
    values: []const FilterValue,
    page: usize,
    size: usize,
    idx: usize,
) !void {
    const f = spec[idx];
    const v = values[idx];
    const c = f.kind.choice;

    var hash_buf: [64]u8 = undefined;
    const hash_target = std.fmt.bufPrint(&hash_buf, "#{s}", .{table_id}) catch table_id;

    const selected = filterSelected(f, v);
    const cls: []const u8 = if (selected) "filter-pill choice-pill is-selected" else "filter-pill choice-pill";
    try h.open(.form, .{ .class = cls });
    defer h.close(.form);

    // The <select> always leads the pill so its native dropdown stays
    // anchored to the pill's left edge in both states. When a value is set,
    // the "Label:" prefix is overlaid on the select's left padding (absolute,
    // see CSS) rather than pushing the select — and its dropdown — rightward.
    if (selected) {
        try h.open(.span, .{ .class = "pill-label" });
        defer h.close(.span);
        try h.text(f.label);
    }

    {
        try h.open(.select, .{
            .name = f.key,
            .class = "choice-pill-select",
            .style = if (selected) try h.fmt("padding-left: calc({d}ch + 0.15rem);", .{f.label.len + 1}) else null,
            .aria = .{ .label = try h.fmt("Filter by {s}", .{f.label}) },
            // Morph the swap (like the multi-select) so changing the value
            // updates the pill in place instead of replacing the whole table
            // region — avoids the flicker a plain outerHTML swap causes.
            .hx = .{
                .get = base_path,
                .target = hash_target,
                .swap = "outerMorph",
                .push_url = "true",
                .include = "closest form",
            },
        });
        defer h.close(.select);

        // Unset: a placeholder showing the field name keeps the closed
        // <select> readable (not an empty box) while staying out of the open
        // list — clearing is done with the ✕ below, not an "All" entry.
        if (f.default_value == null and !selected) {
            try h.open(.option, .{ .value = "", .selected = true, .disabled = true, .hidden = "" });
            defer h.close(.option);
            try h.text(f.label);
        }

        for (c.options) |opt| {
            const active = if (v.choice) |s| std.mem.eql(u8, s, opt.value) else false;
            try h.open(.option, .{
                .value = opt.value,
                .selected = if (active) true else null,
                .title = opt.description,
            });
            defer h.close(.option);
            try h.text(opt.label);
        }
    }

    if (selected) {
        var url_buf: [512]u8 = undefined;
        const clear_url = buildUrlFromSpec(&url_buf, base_path, spec, values, page, size, .{ .clear_filter = .{ .key = f.key } });
        try h.open(.a, .{
            .class = "pill-clear",
            .href = clear_url,
            .hx = .{
                .get = clear_url,
                .target = hash_target,
                .swap = "outerMorph",
                .push_url = "true",
            },
            .title = "Remove filter",
        });
        defer h.close(.a);
        try h.text("×");
    }

    try renderHiddenFilterInputs(h, spec, values, f.key);
    try renderHiddenPagination(h, size);
}

fn renderPillSummaryText(h: *Html, f: FilterSpec, v: FilterValue, selected: bool) !void {
    if (!selected) {
        try h.text(f.label);
        if (f.default_value != null) {
            try h.text(":");
            try h.open(.span, .{ .class = "pill-default" });
            defer h.close(.span);
            try renderDefaultText(h, f);
        }
        return;
    }
    {
        try h.open(.span, .{ .class = "pill-label" });
        defer h.close(.span);
        try h.text(f.label);
        try h.text(":");
    }
    try h.text(" ");
    try renderFilterValueText(h, f, v);
}

fn renderDefaultText(h: *Html, f: FilterSpec) !void {
    const dv = f.default_value.?;
    switch (f.kind) {
        .choice => |c| try renderChoiceLabels(h, c.options, dv),
        else => try h.text(dv),
    }
}

fn renderChoiceLabels(h: *Html, options: []const ChoiceOption, csv: []const u8) !void {
    var it = std.mem.tokenizeScalar(u8, csv, ',');
    var n: usize = 0;
    var shown: usize = 0;
    while (it.next()) |tok| : (n += 1) {
        if (shown < 2) {
            if (shown > 0) try h.text(", ");
            try h.text(choiceLabelOf(options, tok));
            shown += 1;
        }
    }
    if (n > shown) try h.print(", +{d}", .{n - shown});
}

fn renderFilterValueText(h: *Html, f: FilterSpec, v: FilterValue) !void {
    switch (f.kind) {
        .choice => |c| try renderChoiceLabels(h, c.options, v.choice.?),
        .text_dropdown => try h.text(v.text_dropdown.?),
        .search => try h.text(v.search.?),
        .date_range => {
            const from = v.date_range.from orelse "";
            const to = v.date_range.to orelse "";
            if (from.len > 0) try h.text(from);
            if (from.len > 0 and to.len > 0) try h.text(" – ");
            if (to.len > 0) try h.text(to);
        },
    }
}

/// The `<select multiple>` of a multi-choice filter; applies on change.
fn renderMultiSelect(
    h: *Html,
    base_path: []const u8,
    hash_target: []const u8,
    f: FilterSpec,
    v: FilterValue,
    opts: struct { class: []const u8, size: ?[]const u8 = null },
) !void {
    try h.open(.select, .{
        .name = f.key,
        .multiple = true,
        .size = opts.size,
        .class = opts.class,
        .aria = .{ .label = try h.fmt("Filter by {s}", .{f.label}) },
        .hx = .{
            .get = base_path,
            .target = hash_target,
            .swap = "outerMorph",
            .replace_url = "true",
            .include = "closest form",
            .trigger = "change delay:200ms",
            .sync = "this:replace",
        },
    });
    defer h.close(.select);
    for (f.kind.choice.options) |opt| {
        try h.open(.option, .{
            .value = opt.value,
            .selected = if (choiceContains(v.choice, opt.value)) true else null,
            .title = opt.description,
        });
        defer h.close(.option);
        try h.text(opt.label);
    }
}

fn renderPillPopover(
    h: *Html,
    base_path: []const u8,
    hash_target: []const u8,
    spec: []const FilterSpec,
    values: []const FilterValue,
    page: usize,
    size: usize,
    idx: usize,
    now: ?zeit.Instant,
) !void {
    const f = spec[idx];
    const v = values[idx];
    switch (f.kind) {
        .choice => |c| {
            std.debug.assert(c.multi);
            try h.open(.form, .{ .class = "filter-form filter-form-choice" });
            defer h.close(.form);

            try renderMultiSelect(h, base_path, hash_target, f, v, .{
                .class = "filter-select filter-select-multi",
                .size = try h.fmt("{d}", .{@min(c.options.len, 8)}),
            });

            try renderHiddenFilterInputs(h, spec, values, f.key);
            try renderHiddenPagination(h, size);
        },
        .text_dropdown => |tx| {
            try h.open(.form, .{
                .hx = .{
                    .get = base_path,
                    .target = hash_target,
                    .swap = "outerHTML",
                    .push_url = "true",
                },
                .class = "filter-form",
                .style = "flex-direction: row; gap: 0.5rem; align-items: stretch;",
            });
            defer h.close(.form);

            try h.leaf(.input, .{
                .id = try h.fmt("filter-input-{s}-{s}", .{ hash_target[1..], f.key }),
                .hx = .{ .preserve = "true" },
                .type = "search",
                .name = f.key,
                .value = v.text_dropdown orelse "",
                .placeholder = tx.placeholder,
            });
            try renderHiddenFilterInputs(h, spec, values, f.key);
            try renderHiddenPagination(h, size);
        },
        .search => unreachable,
        .date_range => {
            try h.open(.form, .{
                .hx = .{
                    .get = base_path,
                    .target = hash_target,
                    .swap = "outerHTML",
                    .push_url = "true",
                },
                .class = "filter-form",
            });
            defer h.close(.form);

            // Quick-select presets, resolved against `now`. Each is an
            // hx-get link that sets this filter's from/to via the
            // `set_date_range` URL override.
            if (now) |inst| {
                var fba_buf: [256]u8 = undefined;
                var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
                const presets = try date_range.presets(fba.allocator(), inst);
                const cur_from = v.date_range.from orelse "";
                const cur_to = v.date_range.to orelse "";

                try h.open(.div, .{ .style = "display: flex; flex-wrap: wrap; gap: 0.35rem;" });
                defer h.close(.div);
                for (presets) |p| {
                    const active = std.mem.eql(u8, p.from, cur_from) and std.mem.eql(u8, p.to, cur_to);
                    var url_buf: [512]u8 = undefined;
                    const url = buildUrlFromSpec(&url_buf, base_path, spec, values, page, size, .{
                        .set_date_range = .{ .key = f.key, .from = p.from, .to = p.to },
                    });
                    try h.open(.a, .{
                        .class = if (active) "btn btn-primary" else "btn",
                        .style = "padding: 4px 10px; font-size: 0.8rem;",
                        .href = url,
                        .hx = .{ .get = url, .target = hash_target, .swap = "outerHTML", .push_url = "true" },
                    });
                    defer h.close(.a);
                    try h.text(p.label);
                }
            }

            {
                try h.open(.div, .{ .style = "display: flex; gap: 0.5rem; align-items: end;" });
                defer h.close(.div);
                try h.leaf(.input, .{
                    .type = "date",
                    .name = try h.fmt("{s}_from", .{f.key}),
                    .value = v.date_range.from orelse "",
                });
                try h.leaf(.input, .{
                    .type = "date",
                    .name = try h.fmt("{s}_to", .{f.key}),
                    .value = v.date_range.to orelse "",
                });
                try h.open(.button, .{ .class = "btn btn-primary", .type = "submit" });
                defer h.close(.button);
                try h.text("Apply");
            }
            try renderHiddenFilterInputs(h, spec, values, f.key);
            try renderHiddenPagination(h, size);
        },
    }
}

fn renderHiddenPagination(h: *Html, size: usize) !void {
    try h.leaf(.input, .{ .type = "hidden", .name = "page", .value = "1" });
    try h.leaf(.input, .{ .type = "hidden", .name = "size", .value = try h.fmt("{d}", .{size}) });
}

fn renderHiddenFilterInputs(
    h: *Html,
    spec: []const FilterSpec,
    values: []const FilterValue,
    exclude_key: []const u8,
) !void {
    for (spec, values[0..spec.len]) |f, v| {
        if (std.mem.eql(u8, f.key, exclude_key)) continue;
        switch (f.kind) {
            .choice => if (v.choice) |s| if (s.len > 0) {
                try h.leaf(.input, .{ .type = "hidden", .name = f.key, .value = s });
            },
            .text_dropdown => if (v.text_dropdown) |s| if (s.len > 0) {
                try h.leaf(.input, .{ .type = "hidden", .name = f.key, .value = s });
            },
            .search => if (v.search) |s| if (s.len > 0) {
                try h.leaf(.input, .{ .type = "hidden", .name = f.key, .value = s });
            },
            .date_range => {
                if (v.date_range.from) |s| if (s.len > 0) {
                    try h.leaf(.input, .{
                        .type = "hidden",
                        .name = try h.fmt("{s}_from", .{f.key}),
                        .value = s,
                    });
                };
                if (v.date_range.to) |s| if (s.len > 0) {
                    try h.leaf(.input, .{
                        .type = "hidden",
                        .name = try h.fmt("{s}_to", .{f.key}),
                        .value = s,
                    });
                };
            },
        }
    }
}

pub const ColumnSpec = struct {
    name: []const u8,
    header: []const u8,
    /// Set on the column's `<th>` and every `<td>`, e.g. for alignment.
    class: ?[]const u8 = null,
};

pub fn renderSpecPagination(
    h: *Html,
    base_path: []const u8,
    table_id: []const u8,
    spec: []const FilterSpec,
    values: []const FilterValue,
    page: usize,
    size: usize,
    p: PaginationSpec,
) !void {
    if (p.total == 0) return;

    var hash_buf: [64]u8 = undefined;
    const hash_target = std.fmt.bufPrint(&hash_buf, "#{s}", .{table_id}) catch table_id;

    try h.open(.div, .{
        .class = "pagination",
        .style = "display: flex; gap: 0.75rem; align-items: center; justify-content: space-between; margin-top: 1rem;",
    });
    defer h.close(.div);

    const last_page: usize = (p.total + p.size - 1) / p.size;
    const has_prev = p.page > 1;
    const has_next = p.page < last_page;

    try renderPageButton(h, "« First", if (has_prev) 1 else null, base_path, spec, values, page, size, hash_target);

    {
        try h.open(.div, .{
            .class = "pagination-center",
            .style = "display: flex; gap: 0.75rem; align-items: center;",
        });
        defer h.close(.div);

        try renderPageButton(h, "Prev", if (has_prev) p.page - 1 else null, base_path, spec, values, page, size, hash_target);

        {
            try h.open(.span, .{
                .class = "pagination-label",
                .style = "color: #666; font-size: 0.85rem;",
            });
            defer h.close(.span);
            const n: usize = (p.page - 1) * p.size + 1;
            const m: usize = @min(p.page * p.size, p.total);
            try h.print("Showing {d}–{d} of {d}", .{ n, m, p.total });
        }

        try renderPageButton(h, "Next", if (has_next) p.page + 1 else null, base_path, spec, values, page, size, hash_target);
    }

    try renderPageButton(h, "Last »", if (has_next) last_page else null, base_path, spec, values, page, size, hash_target);
}

fn renderPageButton(
    h: *Html,
    label: []const u8,
    target_page: ?usize,
    base_path: []const u8,
    spec: []const FilterSpec,
    values: []const FilterValue,
    page: usize,
    size: usize,
    hash_target: []const u8,
) !void {
    if (target_page) |tp| {
        var url_buf: [512]u8 = undefined;
        const href = buildUrlFromSpec(&url_buf, base_path, spec, values, page, size, .{ .set_page = tp });
        try h.open(.a, .{
            .href = href,
            .class = "btn",
            .hx = .{
                .get = href,
                .target = hash_target,
                .swap = "outerHTML",
                .push_url = "true",
            },
        });
        defer h.close(.a);
        try h.text(label);
    } else {
        try h.open(.button, .{ .class = "btn", .type = "button", .disabled = true });
        defer h.close(.button);
        try h.text(label);
    }
}

pub fn renderAddFilter(
    h: *Html,
    base_path: []const u8,
    table_id: []const u8,
    spec: []const FilterSpec,
    values: []const FilterValue,
    page: usize,
    size: usize,
) !void {
    try h.open(.div, .{ .class = "filter-pill add-filter" });
    defer h.close(.div);

    var name_buf: [80]u8 = undefined;
    const details_name = std.fmt.bufPrint(&name_buf, "filter-bar-{s}", .{table_id}) catch "filter-bar";
    try h.open(.details, .{ .class = "filter-details", .name = details_name });
    defer h.close(.details);

    {
        try h.open(.summary, .{ .class = "pill-body" });
        defer h.close(.summary);
        try h.text("+ Add filter");
    }

    try h.open(.div, .{ .class = "dropdown-menu" });
    defer h.close(.div);

    var qs_buf: [512]u8 = undefined;
    const qs_url = buildUrlFromSpec(&qs_buf, base_path, spec, values, page, size, .none);
    const qs: []const u8 = blk: {
        const q_start = std.mem.findScalar(u8, qs_url, '?') orelse break :blk "";
        break :blk qs_url[q_start..];
    };

    for (spec, values[0..spec.len]) |f, v| {
        if (!filterVisible(f, v)) {
            const url = try h.fmt("{s}/add-pill/{s}{s}", .{ base_path, f.key, qs });
            try h.open(.a, .{
                .id = try h.fmt("add-filter-menu-{s}-{s}", .{ table_id, f.key }),
                .class = "menu-item",
                .href = url,
                .hx = .{
                    .get = url,
                    .target = "closest .filter-pill.add-filter",
                    .swap = "beforebegin",
                },
            });
            defer h.close(.a);
            try h.text(f.label);
        }
    }
}

// ── Tests ───────────────────────────────────────────────────────────

test "writeCsvField: plain / comma / quote / newline / empty" {
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);

    try writeCsvField(&w, "");
    try writeCsvField(&w, ",");
    w.writeByte('|') catch unreachable;
    try writeCsvField(&w, "plain");
    w.writeByte('|') catch unreachable;
    try writeCsvField(&w, "a,b");
    w.writeByte('|') catch unreachable;
    try writeCsvField(&w, "say \"hi\"");
    w.writeByte('|') catch unreachable;
    try writeCsvField(&w, "line1\nline2");

    try std.testing.expectEqualStrings(
        "\",\"|plain|\"a,b\"|\"say \"\"hi\"\"\"|\"line1\nline2\"",
        w.buffered(),
    );
}

test "isCsvExportRequest" {
    try std.testing.expect(isCsvExportRequest("export=csv"));
    try std.testing.expect(isCsvExportRequest("page=2&export=csv&size=10"));
    try std.testing.expect(!isCsvExportRequest(""));
    try std.testing.expect(!isCsvExportRequest("page=2"));
    try std.testing.expect(!isCsvExportRequest("export=json"));
}

test "choiceContains: empty / single / multi / no match" {
    try std.testing.expect(!choiceContains(null, "x"));
    try std.testing.expect(!choiceContains("", "x"));
    try std.testing.expect(choiceContains("x", "x"));
    try std.testing.expect(!choiceContains("x", "y"));
    try std.testing.expect(choiceContains("a,b,c", "b"));
    try std.testing.expect(!choiceContains("a,b,c", "d"));
}

test "choiceToggle: add / remove / last value clears" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a", choiceToggle(&buf, null, "a"));
    try std.testing.expectEqualStrings("a,b", choiceToggle(&buf, "a", "b"));
    try std.testing.expectEqualStrings("a", choiceToggle(&buf, "a,b", "b"));
    try std.testing.expectEqualStrings("", choiceToggle(&buf, "a", "a"));
    try std.testing.expectEqualStrings("b,c", choiceToggle(&buf, "a,b,c", "a"));
    try std.testing.expectEqualStrings("a,c", choiceToggle(&buf, "a,b,c", "b"));
}

test "choiceToJsonArray: null / empty / single / multi" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), choiceToJsonArray(&buf, null));
    try std.testing.expectEqual(@as(?[]const u8, null), choiceToJsonArray(&buf, ""));
    try std.testing.expectEqualStrings("[\"x\"]", choiceToJsonArray(&buf, "x").?);
    try std.testing.expectEqualStrings("[\"a\",\"b\",\"c\"]", choiceToJsonArray(&buf, "a,b,c").?);
}

test "buildUrlFromSpec: choice single set / clear / preserve" {
    const spec: []const FilterSpec = &.{
        .{ .key = "status", .label = "Status", .pinned = true, .kind = .{
            .choice = .{ .multi = false, .options = &.{
                .{ .value = "open", .label = "Open" },
                .{ .value = "closed", .label = "Closed" },
            } },
        } },
    };
    const values: []const FilterValue = &.{.{ .choice = "open" }};
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "/x?status=open&page=1&size=50",
        buildUrlFromSpec(&buf, "/x", spec, values, 1, 50, .none),
    );
    try std.testing.expectEqualStrings(
        "/x?page=1&size=50",
        buildUrlFromSpec(&buf, "/x", spec, values, 1, 50, .{ .clear_filter = .{ .key = "status" } }),
    );
    try std.testing.expectEqualStrings(
        "/x?status=closed&page=1&size=50",
        buildUrlFromSpec(&buf, "/x", spec, values, 1, 50, .{ .set_filter = .{ .key = "status", .value = "closed" } }),
    );
}

test "buildUrlFromSpec: multi-choice toggle" {
    const spec: []const FilterSpec = &.{
        .{ .key = "types", .label = "Types", .pinned = true, .kind = .{
            .choice = .{ .multi = true, .options = &.{
                .{ .value = "a", .label = "A" },
                .{ .value = "b", .label = "B" },
            } },
        } },
    };
    const values: []const FilterValue = &.{.{ .choice = "a" }};
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "/x?types=a%2Cb&page=1&size=50",
        buildUrlFromSpec(&buf, "/x", spec, values, 1, 50, .{ .set_filter = .{ .key = "types", .value = "b", .op = .toggle } }),
    );
    try std.testing.expectEqualStrings(
        "/x?page=1&size=50",
        buildUrlFromSpec(&buf, "/x", spec, values, 1, 50, .{ .set_filter = .{ .key = "types", .value = "a", .op = .toggle } }),
    );
}

test "buildUrlFromSpec: date_range emits _from / _to" {
    const spec: []const FilterSpec = &.{
        .{ .key = "created_at", .label = "Created", .pinned = true, .kind = .date_range },
    };
    const values: []const FilterValue = &.{.{ .date_range = .{ .from = "2026-01-01", .to = "2026-01-31" } }};
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "/x?created_at_from=2026-01-01&created_at_to=2026-01-31&page=1&size=50",
        buildUrlFromSpec(&buf, "/x", spec, values, 1, 50, .none),
    );
}

test "buildUrlFromSpec: set_date_range override" {
    const spec: []const FilterSpec = &.{
        .{ .key = "created_at", .label = "Created", .pinned = true, .kind = .date_range },
    };
    const values: []const FilterValue = &.{.{ .date_range = .{} }};
    var buf: [256]u8 = undefined;
    // A preset sets the bounds and resets to page 1.
    try std.testing.expectEqualStrings(
        "/x?created_at_from=2026-05-01&page=1&size=50",
        buildUrlFromSpec(&buf, "/x", spec, values, 3, 50, .{ .set_date_range = .{ .key = "created_at", .from = "2026-05-01", .to = "" } }),
    );
    // The "All" preset (empty from+to) clears both bounds.
    try std.testing.expectEqualStrings(
        "/x?page=1&size=50",
        buildUrlFromSpec(&buf, "/x", spec, values, 3, 50, .{ .set_date_range = .{ .key = "created_at", .from = "", .to = "" } }),
    );
}

const std = @import("std");
const zqlite = @import("zqlite");
const zeit = @import("zeit");
const Html = @import("Html.zig");
const database = @import("database.zig");
const query_parse = @import("query_parse.zig");
const date_range = @import("date_range.zig");
