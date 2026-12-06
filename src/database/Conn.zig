//! One SQLite connection with every statement it can run already prepared:
//! the library's `zigweb.Query` and the app's query enum given to
//! `Pool.init`. Statements run through their enum, `Q.run(.x, conn, args)`,
//! which calls `run` here.
const Conn = @This();
const std = @import("std");
const builtin = @import("builtin");
const zqlite = @import("zqlite");
const c = zqlite.c;
const database = @import("../database.zig");
const Spec = database.Spec;
const Query = @import("../queries.zig").Query;

const log = std.log.scoped(.db);

/// The zqlite connection, for SQL that no query enum declares.
raw: zqlite.Conn,
lib: std.EnumArray(Query, *c.sqlite3_stmt),
/// In the order the app enum declares its tags.
app: []*c.sqlite3_stmt,
/// Identifies the app's query enum, which `run` checks in safe builds.
app_query: *const anyopaque,
app_query_name: []const u8,

/// Prepares every statement of `zigweb.Query` and of `Q` on `raw`, which
/// must already be configured and migrated. Takes ownership of `raw`
/// only on success.
pub fn init(raw: zqlite.Conn, comptime Q: type, gpa: std.mem.Allocator) !Conn {
    comptime checkQueryEnum(Q);
    const lib_tags = comptime std.enums.values(Query);
    const app_tags = comptime std.enums.values(Q);
    // Each tag unrolls a prepare and a copy of the errdefer below.
    @setEvalBranchQuota(1000 + 100 * (lib_tags.len + app_tags.len));
    const app = try gpa.alloc(*c.sqlite3_stmt, app_tags.len);
    errdefer gpa.free(app);

    var conn: Conn = .{
        .raw = raw,
        .lib = undefined,
        .app = app,
        .app_query = typeToken(Q),
        .app_query_name = @typeName(Q),
    };
    var lib_done: usize = 0;
    var app_done: usize = 0;
    errdefer {
        for (lib_tags[0..lib_done]) |q| _ = c.sqlite3_finalize(conn.lib.get(q));
        for (app[0..app_done]) |stmt| _ = c.sqlite3_finalize(stmt);
    }
    inline for (lib_tags) |q| {
        conn.lib.set(q, try conn.prepare(Query, q));
        lib_done += 1;
    }
    // Declaration order, as `appIndex` counts.
    inline for (app_tags, 0..) |q, i| {
        app[i] = try conn.prepare(Q, q);
        app_done += 1;
    }
    return conn;
}

/// Finalizes the statements, then closes the connection: SQLite won't
/// close one that still has prepared statements.
pub fn deinit(conn: *Conn, gpa: std.mem.Allocator) void {
    for (conn.lib.values) |stmt| _ = c.sqlite3_finalize(stmt);
    for (conn.app) |stmt| _ = c.sqlite3_finalize(stmt);
    gpa.free(conn.app);
    conn.raw.close();
}

/// Runs `q`, a tag of `zigweb.Query` or of the app enum given to
/// `Pool.init`. Called by each enum's `run`. Errors that leave the
/// connection unusable panic, naming the query.
pub fn run(conn: *Conn, comptime Q: type, comptime q: Q, args: database.Args(Q.spec(q))) database.Result(Q.spec(q)) {
    const s = comptime Q.spec(q);
    const name = comptime queryName(Q, q);
    const stmt: zqlite.Stmt = .{ .conn = conn.raw.conn, .stmt = @ptrCast(conn.statement(Q, q)) };

    bind(s, name, conn, stmt, args);

    switch (s.kind) {
        .row => {
            const one_row = stmt.step() catch conn.fatal(name);
            if (!one_row) {
                stmt.reset() catch conn.fatal(name);
                return null;
            }
            return .{ .row = .{ .stmt = stmt } };
        },
        .rows => return .{ .rows = .{ .stmt = stmt, .err = null } },
        .exec => {
            // Reset so a failed step doesn't poison the next bind().
            defer stmt.reset() catch {};
            try stmt.stepToCompletion();
        },
        .returning => {
            // Reset before returning, as `.exec` does: a statement left
            // mid-step keeps a transaction from committing (#73).
            defer stmt.reset() catch {};
            if (!try stmt.step()) return error.NoRows;
            const r: database.Row(s) = .{ .row = .{ .stmt = stmt } };
            var out: s.cols = undefined;
            inline for (@typeInfo(s.cols).@"struct".field_names) |field| {
                const C = @FieldType(s.cols, field);
                const Value = switch (@typeInfo(C)) {
                    .optional => |opt| opt.child,
                    else => C,
                };
                if (Value == void)
                    @compileError(name ++ ": .returning column `" ++ field ++ "` needs a concrete type, not void");
                if (Value == []const u8 or Value == []u8)
                    @compileError(name ++ ": a .returning column can't be text: the statement is reset before it returns. Return the row's id and read the text with a .row query");
                @field(out, field) = r.get(@field(std.meta.FieldEnum(s.cols), field));
            }
            // Step to the end even past a second row: an error SQLite
            // reports when the statement finishes comes first.
            var more = false;
            while (try stmt.step()) more = true;
            if (more) return error.MultipleRows;
            return out;
        },
    }
}

/// Open a top-level write transaction. Inside an open one this is a
/// mistake (its commit would not commit): Debug builds panic, others get
/// `error.TransactionOpen`. Take the caller's `Tx` and use `savepoint`.
pub fn begin(conn: *Conn) !database.Tx {
    try conn.assertNoTransaction("conn.begin() inside an open transaction: take the caller's Tx and use tx.savepoint(), or end the beginRead() snapshot first");
    try conn.raw.execNoArgs("BEGIN IMMEDIATE");
    return .{ .conn = conn, .kind = .write };
}

/// Open a read-only snapshot: every read until `end()` sees the committed
/// state as of this call (or as of a read cursor still open on the
/// connection, whose snapshot it keeps), and no writer lock is taken. Not for writes: one
/// cannot upgrade if another connection committed meanwhile
/// (SQLITE_BUSY_SNAPSHOT), and Debug builds panic on any. Top level only,
/// like `begin`.
pub fn beginRead(conn: *Conn) !database.Tx {
    try conn.assertNoTransaction("conn.beginRead() inside an open transaction: read through the caller's Tx");
    // A deferred BEGIN takes its snapshot at the first read; take it now, so
    // the snapshot is this moment and a write anywhere in the block is one
    // over a read snapshot, which the Debug check flags.
    try conn.raw.execNoArgs("BEGIN");
    errdefer conn.raw.rollback(); // no Tx to end() if the read fails
    try conn.raw.execNoArgs("SELECT 1 FROM sqlite_schema LIMIT 1");
    return .{ .conn = conn, .kind = .read };
}

/// Runs SQL that takes no arguments and returns no rows, unprepared.
pub fn exec(conn: *Conn, sql: [:0]const u8) !void {
    try conn.raw.execNoArgs(sql);
}

pub fn lastError(conn: *Conn) [:0]const u8 {
    return std.mem.span(conn.raw.lastError());
}

fn assertNoTransaction(conn: *Conn, comptime message: []const u8) !void {
    if (c.sqlite3_get_autocommit(conn.raw.conn) != 0) return;
    if (builtin.mode == .debug) std.debug.panic(message, .{});
    return error.TransactionOpen;
}

fn fatal(conn: *Conn, comptime name: []const u8) noreturn {
    std.debug.panic("{s}: fatal db error: {s}", .{ name, conn.raw.lastError() });
}

/// An address unique to `T`. `@typeName` is not: it leaves out the
/// module, so the library's `queries.Query` and an app's share a name.
fn typeToken(comptime T: type) *const anyopaque {
    return &struct {
        comptime {
            _ = T;
        }
        var token: u8 = 0;
    }.token;
}

fn queryName(comptime Q: type, comptime q: Q) []const u8 {
    return (if (Q == Query) "zigweb.Query" else @typeName(Q)) ++ "." ++ @tagName(q);
}

fn checkQueryEnum(comptime Q: type) void {
    if (Q == Query) @compileError("zigweb.Query is always prepared; pass the app's own query enum");
    if (@typeInfo(Q) != .@"enum") @compileError(@typeName(Q) ++ " is not a query enum");
    // A value outside the named tags would have no statement.
    if (@typeInfo(Q).@"enum".mode == .nonexhaustive) @compileError(@typeName(Q) ++ " must be exhaustive");
    if (std.enums.values(Q).len > 0 and !@hasDecl(Q, "spec"))
        @compileError(@typeName(Q) ++ " needs `pub fn spec(comptime q: " ++ @typeName(Q) ++ ") database.Spec`");
}

/// Prepares `q`'s SQL, which must be exactly one statement: SQLite
/// prepares only the first and ignores any after it.
fn prepare(conn: *Conn, comptime Q: type, comptime q: Q) !*c.sqlite3_stmt {
    const name = comptime queryName(Q, q);
    comptime {
        // SQLite stops reading at a NUL, so whatever follows it would go unchecked.
        @setEvalBranchQuota(1000 + 2 * Q.spec(q).sql.len);
        if (std.mem.indexOfScalar(u8, Q.spec(q).sql, 0) != null) @compileError(name ++ ": SQL contains a NUL byte");
    }
    var stmt: ?*c.sqlite3_stmt = null;
    var tail: [*c]const u8 = null;
    if (c.sqlite3_prepare_v2(conn.raw.conn, Q.spec(q).sql, -1, &stmt, &tail) != c.SQLITE_OK) {
        logPrepareFailure("{s} does not prepare: {s}", .{ name, conn.raw.lastError() });
        return error.QueryDoesNotPrepare;
    }
    errdefer _ = c.sqlite3_finalize(stmt);
    // Scanned, not prepared: preparing some PRAGMAs already applies them.
    if (!onlyTrivia(std.mem.span(@as([*:0]const u8, @ptrCast(tail))))) {
        logPrepareFailure("{s} has more than one statement", .{name});
        return error.MultipleStatements;
    }
    const prepared = stmt orelse {
        logPrepareFailure("{s} has no statement", .{name});
        return error.EmptyStatement;
    };
    // Columns are read by position; one past the end reads as NULL or 0.
    const declared = @typeInfo(Q.spec(q).cols).@"struct".field_names.len;
    const returned: usize = @intCast(c.sqlite3_column_count(prepared));
    if (declared > returned) {
        logPrepareFailure("{s} declares {d} columns but returns {d}", .{ name, declared, returned });
        return error.MissingColumns;
    }
    // Without columns a `.row` or `.returning` would run the statement and
    // report no row, which reads as nothing having happened.
    if (Q.spec(q).kind != .exec and returned == 0) {
        logPrepareFailure("{s} is a .{t} query but returns no columns", .{ name, Q.spec(q).kind });
        return error.NoColumns;
    }
    return prepared;
}

/// Whether `sql` holds only whitespace, `;` and comments, which SQLite may
/// leave after a statement without there being a second one. Follows
/// SQLite's tokenizer, so anything it would read as a token is not trivia.
fn onlyTrivia(sql: []const u8) bool {
    var i: usize = 0;
    while (i < sql.len) {
        switch (sql[i]) {
            ';' => i += 1,
            // A vertical tab can't start a run of whitespace, only continue one.
            ' ', '\t', '\n', '\x0c', '\r' => {
                i += 1;
                while (i < sql.len and std.ascii.isWhitespace(sql[i])) i += 1;
            },
            // A UTF-8 byte order mark reads as a space.
            0xEF => {
                if (!std.mem.startsWith(u8, sql[i..], "\xEF\xBB\xBF")) return false;
                i += 3;
            },
            '-' => {
                if (i + 1 >= sql.len or sql[i + 1] != '-') return false;
                i = std.mem.indexOfScalarPos(u8, sql, i, '\n') orelse return true;
            },
            '/' => {
                // A bare `/*` at the end is the `/` operator, not a comment.
                if (i + 2 >= sql.len or sql[i + 1] != '*') return false;
                // An unterminated comment ends at the end of the input.
                i = (std.mem.indexOfPos(u8, sql, i + 2, "*/") orelse return true) + 2;
            },
            else => return false,
        }
    }
    return true;
}

test onlyTrivia {
    try std.testing.expect(onlyTrivia(""));
    try std.testing.expect(onlyTrivia(" ;\n;; -- done\n/* note */ /* open"));
    try std.testing.expect(onlyTrivia("\xEF\xBB\xBF -- c"));
    try std.testing.expect(onlyTrivia("/* x"));
    try std.testing.expect(!onlyTrivia("; SELECT 2"));
    try std.testing.expect(!onlyTrivia("-- c\nPRAGMA soft_heap_limit=1"));
    try std.testing.expect(!onlyTrivia("/* c */x"));
    try std.testing.expect(!onlyTrivia("/*"));
    try std.testing.expect(!onlyTrivia("-"));
    try std.testing.expect(onlyTrivia("; \xEF\xBB\xBF"));
    try std.testing.expect(onlyTrivia(" \x0b"));
    try std.testing.expect(!onlyTrivia("\x0b"));
    try std.testing.expect(!onlyTrivia(";\x0b"));
    try std.testing.expect(!onlyTrivia("\xEF\xBB"));
}

/// An error, except under `zig test`: its runner fails any test that logs
/// one, and the tests of these failures cause them on purpose.
fn logPrepareFailure(comptime format: []const u8, args: anytype) void {
    if (builtin.is_test) log.warn(format, args) else log.err(format, args);
}

fn statement(conn: *Conn, comptime Q: type, comptime q: Q) *c.sqlite3_stmt {
    if (Q == Query) return conn.lib.get(q);
    if (std.debug.runtime_safety and conn.app_query != typeToken(Q)) {
        std.debug.panic("{s} run on a pool prepared for {s}", .{ @typeName(Q), conn.app_query_name });
    }
    return conn.app[comptime appIndex(Q, q)];
}

/// `q`'s position among `Q`'s tags as declared, which is where `init`
/// puts its statement. Not `EnumIndexer`: it overflows on some tag values.
fn appIndex(comptime Q: type, comptime q: Q) usize {
    const declared = @typeInfo(Q).@"enum".field_values;
    @setEvalBranchQuota(1000 + 2 * declared.len);
    for (declared, 0..) |value, i| if (value == @backingInt(q)) return i;
    unreachable;
}

fn bind(comptime s: Spec, comptime name: []const u8, conn: *Conn, stmt: zqlite.Stmt, args: s.args) void {
    stmt.reset() catch conn.fatal(name);
    switch (parameterMode(name, stmt)) {
        .positional => {
            if (!isTuple(s.args)) {
                std.debug.panic("{s}: positional ? SQL parameters require tuple args", .{name});
            }
            inline for (@typeInfo(s.args).@"struct".field_names, 0..) |field, idx| {
                bindField(s, name, conn, stmt, args, field, idx);
            }
        },
        .named => {
            if (isTuple(s.args)) {
                std.debug.panic("{s}: named :name SQL parameters require struct args", .{name});
            }
            validateNamedParameters(name, stmt, s.args);
            inline for (@typeInfo(s.args).@"struct".field_names) |field| {
                const bound = bindNamedArg(s, name, conn, stmt, args, field);
                if (bound == 0) {
                    std.debug.panic("{s}: named SQL parameter :{s} has no matching placeholder in query", .{ name, field });
                }
            }
        },
    }
}

const ParameterMode = enum { positional, named };

fn isTuple(T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| blk: {
            if (info.is_tuple) break :blk true;
            inline for (info.field_names, 0..) |field, i| {
                const idx = std.fmt.parseInt(usize, field, 10) catch break :blk false;
                if (idx != i) break :blk false;
            }
            break :blk info.field_names.len != 0 or @sizeOf(T) == 0;
        },
        else => false,
    };
}

fn sqliteStmtPtr(stmt: zqlite.Stmt) ?*c.sqlite3_stmt {
    return @ptrCast(stmt.stmt);
}

fn parameterMode(comptime name: []const u8, stmt: zqlite.Stmt) ParameterMode {
    const count = c.sqlite3_bind_parameter_count(sqliteStmtPtr(stmt));
    var has_named = false;
    var has_positional = false;
    var i: c_int = 1;
    while (i <= count) : (i += 1) {
        const name_z = c.sqlite3_bind_parameter_name(sqliteStmtPtr(stmt), i);
        if (name_z == null) {
            has_positional = true;
            continue;
        }
        const param = std.mem.span(name_z);
        switch (param[0]) {
            ':' => has_named = true,
            '@', '$' => std.debug.panic("{s}: only :name SQL parameters are supported, found {s}", .{ name, param }),
            '?' => has_positional = true,
            else => std.debug.panic("{s}: unsupported SQL parameter syntax: {s}", .{ name, param }),
        }
    }
    if (has_named and has_positional) {
        std.debug.panic("{s}: cannot mix positional ? and named :name SQL parameters in one query", .{name});
    }
    return if (has_named) .named else .positional;
}

fn validateNamedParameters(comptime name: []const u8, stmt: zqlite.Stmt, Args: type) void {
    const count = c.sqlite3_bind_parameter_count(sqliteStmtPtr(stmt));
    var i: c_int = 1;
    while (i <= count) : (i += 1) {
        const name_z = c.sqlite3_bind_parameter_name(sqliteStmtPtr(stmt), i) orelse continue;
        const param = std.mem.span(name_z);
        if (param.len < 2 or param[0] != ':') {
            std.debug.panic("{s}: only :name SQL parameters are supported, found {s}", .{ name, param });
        }
        if (!hasArgField(Args, param[1..])) {
            std.debug.panic("{s}: named SQL parameter {s} has no matching arg field", .{ name, param });
        }
    }
}

fn hasArgField(Args: type, field: []const u8) bool {
    inline for (@typeInfo(Args).@"struct".field_names) |field_name| {
        if (std.mem.eql(u8, field_name, field)) return true;
    }
    return false;
}

fn bindNamedArg(comptime s: Spec, comptime name: []const u8, conn: *Conn, stmt: zqlite.Stmt, args: s.args, comptime field: []const u8) usize {
    var parameter_name: [field.len + 2]u8 = undefined;
    parameter_name[0] = ':';
    @memcpy(parameter_name[1 .. 1 + field.len], field);
    parameter_name[parameter_name.len - 1] = 0;

    var bound: usize = 0;
    const count = c.sqlite3_bind_parameter_count(sqliteStmtPtr(stmt));
    var i: c_int = 1;
    while (i <= count) : (i += 1) {
        const name_z = c.sqlite3_bind_parameter_name(sqliteStmtPtr(stmt), i) orelse continue;
        if (std.mem.eql(u8, std.mem.span(name_z), parameter_name[0 .. parameter_name.len - 1])) {
            bindField(s, name, conn, stmt, args, field, @intCast(i - 1));
            bound += 1;
        }
    }
    return bound;
}

/// Bind `args.<field>` to the 0-based parameter `index`.
fn bindField(comptime s: Spec, comptime name: []const u8, conn: *Conn, stmt: zqlite.Stmt, args: s.args, comptime field: []const u8, index: usize) void {
    bindValue(@FieldType(s.args, field), name, conn, stmt, @field(args, field), index);
}

fn bindValue(comptime T: type, comptime name: []const u8, conn: *Conn, stmt: zqlite.Stmt, value: T, index: usize) void {
    switch (@typeInfo(T)) {
        .@"enum" => stmt.bindValue(@backingInt(value), index) catch conn.fatal(name),
        .optional => |opt| switch (@typeInfo(opt.child)) {
            .@"enum" => {
                if (value) |v| {
                    stmt.bindValue(@backingInt(v), index) catch conn.fatal(name);
                } else {
                    stmt.bindValue(null, index) catch conn.fatal(name);
                }
            },
            else => stmt.bindValue(value, index) catch conn.fatal(name),
        },
        .@"struct" => |info| {
            if (info.layout != .@"packed" or info.backing_integer == null) {
                stmt.bindValue(value, index) catch conn.fatal(name);
                return;
            }
            const Int = info.backing_integer.?;
            const int_value: Int = @bitCast(value);
            stmt.bindValue(int_value, index) catch conn.fatal(name);
        },
        else => stmt.bindValue(value, index) catch conn.fatal(name),
    }
}

test "type tokens tell apart types with the same name" {
    const a = struct {
        const Query = enum { x };
    };
    const b = struct {
        const Query = enum { x };
    };
    try std.testing.expect(typeToken(a.Query) != typeToken(b.Query));
    try std.testing.expect(typeToken(a.Query) == typeToken(a.Query));
}
