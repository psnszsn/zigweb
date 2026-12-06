//! SQLite access. Statements are declared as a query enum, one tag per
//! statement:
//!
//!     pub const Query = enum {
//!         insert_note,
//!         pub fn spec(comptime q: Query) database.Spec {
//!             return switch (q) {
//!                 .insert_note => .{ .sql = "INSERT INTO notes (content) VALUES (?)", .kind = .exec, .args = struct { []const u8 } },
//!             };
//!         }
//!         pub fn run(comptime q: Query, conn: *database.Conn, args: database.Args(spec(q))) database.Result(spec(q)) {
//!             return conn.run(Query, q, args);
//!         }
//!     };
//!
//!     try Query.run(.insert_note, conn, .{"hello"});
//!
//! `Pool.init` prepares every statement of the library's `zigweb.Query` and
//! of the app's enum on each connection, so SQL that doesn't prepare fails
//! at startup.
const std = @import("std");
const assert = std.debug.assert;
const zqlite = @import("zqlite");

pub const Conn = @import("database/Conn.zig");
pub const Pool = @import("database/Pool.zig");
pub const tables = @import("database/tables.zig");
pub const debug_checks = @import("database/debug_checks.zig");

pub const open_flags = zqlite.OpenFlags.Create | zqlite.OpenFlags.ReadWrite | zqlite.OpenFlags.EXResCode;

/// Installs the Debug checks and sets the pragmas every connection needs.
pub fn configure(conn: zqlite.Conn) !void {
    debug_checks.install(conn);
    try conn.execNoArgs(
        \\PRAGMA foreign_keys = true;
        \\PRAGMA journal_mode = WAL;
        \\PRAGMA synchronous = NORMAL;
        \\PRAGMA temp_store = memory;
        \\PRAGMA busy_timeout = 5000;
    );
}

/// One statement: its SQL, what running it returns, and the types of its
/// arguments and columns. Arguments are a tuple for `?` parameters or a
/// struct for `:name` ones. A column typed `void` is read with `getAs`.
pub const Spec = struct {
    sql: [:0]const u8,
    kind: Kind,
    cols: type = struct {},
    args: type = struct {},

    pub const Kind = enum {
        exec,
        row,
        rows,
        /// An INSERT with a RETURNING clause: runs, reads its row into
        /// `cols` and resets the statement before returning, so it is safe
        /// inside a transaction about to commit. Returns `error.NoRows` or
        /// `error.MultipleRows` unless it returns exactly one row; with
        /// `MultipleRows` the statement has still run, so roll back the
        /// enclosing transaction to undo it. Its columns are integers,
        /// floats, bools or enums, each optionally null; not text, which
        /// would point into the reset statement.
        returning,
    };
};

pub fn Args(comptime s: Spec) type {
    return s.args;
}

pub fn Result(comptime s: Spec) type {
    return switch (s.kind) {
        .exec => anyerror!void,
        .row => ?Row(s),
        .rows => Rows(s),
        .returning => anyerror!s.cols,
    };
}

/// A write transaction, opened by `Conn.begin`:
///
///     var tx = try conn.begin();
///     defer tx.end(); // rolls back unless committed
///     ...queries run on `tx.conn`...
///     try tx.commit();
///
/// `begin` is `BEGIN IMMEDIATE` and only opens a top-level transaction: the
/// writer slot is taken before the first read, so a transaction that reads
/// first can never fail to upgrade (SQLITE_BUSY_SNAPSHOT), and after
/// `commit` the writes are committed and visible to other connections. A
/// helper that runs inside its caller's transaction takes `tx: *const Tx`
/// (it queries on `tx.conn` but cannot commit or end it); one that must stay
/// atomic within it opens `tx.savepoint()`, whose commit is only a release.
/// `Conn.beginRead` opens a read-only snapshot instead.
pub const Tx = struct {
    conn: *Conn,
    kind: Kind,
    open: bool = true,

    pub const Kind = enum { write, savepoint, read };

    /// A savepoint inside this transaction: its own `commit`/`end`, undone
    /// with everything else if the enclosing transaction rolls back.
    pub fn savepoint(tx: *const Tx) !Tx {
        assert(tx.open and tx.kind != .read);
        // SQLite rolls a transaction back by itself on some errors (FULL,
        // IOERR, NOMEM, INTERRUPT); a SAVEPOINT then would open a new one.
        if (zqlite.c.sqlite3_get_autocommit(tx.conn.raw.conn) != 0) return error.TransactionRolledBack;
        try tx.conn.raw.execNoArgs("SAVEPOINT zigweb_tx");
        return .{ .conn = tx.conn, .kind = .savepoint };
    }

    pub fn commit(tx: *Tx) !void {
        assert(tx.open and tx.kind != .read); // a snapshot has nothing to commit: end() it
        if (tx.kind == .savepoint) try tx.conn.raw.execNoArgs("RELEASE zigweb_tx") else try tx.conn.raw.commit();
        tx.open = false;
    }

    /// Roll back unless `commit` succeeded. Meant for `defer`.
    pub fn end(tx: *Tx) void {
        if (!tx.open) return;
        tx.open = false;
        switch (tx.kind) {
            .write, .read => tx.conn.raw.rollback(),
            .savepoint => {
                tx.conn.raw.execNoArgs("ROLLBACK TO zigweb_tx") catch {};
                tx.conn.raw.execNoArgs("RELEASE zigweb_tx") catch {};
            },
        }
    }
};

pub fn Rows(comptime s: Spec) type {
    return struct {
        rows: zqlite.Rows,

        pub fn next(self: *@This()) ?Row(s) {
            return .{ .row = self.rows.next() orelse return null };
        }

        /// Reset the underlying cached stmt so the read-transaction (WAL
        /// snapshot) doesn't stay pinned past this query's scope.
        pub fn deinit(self: *const @This()) void {
            self.rows.stmt.reset() catch {};
        }
    };
}

/// A row of a `.row` or `.rows` statement. It points into the statement,
/// so it is valid until the next `next()` or the `deinit` of it or its rows.
pub fn Row(comptime s: Spec) type {
    return struct {
        const Self = @This();

        row: zqlite.Row,

        pub const spec = s;
        pub const Cols = s.cols;

        /// Reset the underlying cached stmt so the read-transaction (WAL
        /// snapshot) doesn't stay pinned past this row's scope.
        ///
        /// Callers that do SELECT-then-write on the SAME connection must
        /// narrow the `.row` scope (e.g. a block expression) so this
        /// `deinit` fires BEFORE the subsequent write. Otherwise a
        /// concurrent commit on another connection can invalidate the
        /// snapshot and the write fails with SQLITE_BUSY_SNAPSHOT (517),
        /// which `busy_timeout` does not retry.
        pub fn deinit(r: Self) void {
            r.row.stmt.reset() catch {};
        }

        pub fn get(r: Self, comptime col: std.meta.FieldEnum(s.cols)) ColType(col) {
            const C = ColType(col);
            if (C == void) {
                @compileError("column doesn't specify type, use .getAs()");
            }
            return r.coerce(C, @backingInt(col));
        }

        pub fn getAs(r: Self, T: type, comptime col: std.meta.FieldEnum(s.cols)) T {
            const C = ColType(col);
            if (C != void) {
                @compileError("column has a specified type, use .get()");
            }
            return r.coerce(T, @backingInt(col));
        }

        pub fn textNoDupe(r: Self, col: std.meta.FieldEnum(s.cols)) []const u8 {
            return r.row.text(@backingInt(col));
        }

        /// The column's bytes as stored, never converted between text
        /// encodings as `textNoDupe` may be.
        pub fn blobNoDupe(r: Self, col: std.meta.FieldEnum(s.cols)) []const u8 {
            return r.row.blob(@backingInt(col));
        }

        pub fn text(r: Self, allocator: std.mem.Allocator, col: std.meta.FieldEnum(s.cols)) ![]u8 {
            return allocator.dupe(u8, r.row.text(@backingInt(col)));
        }

        fn coerce(r: Self, T: type, idx: usize) T {
            return switch (@typeInfo(T)) {
                .int => @intCast(r.row.int(idx)),
                .float => @floatCast(r.row.float(idx)),
                .bool => r.row.boolean(idx),
                .@"enum" => @fromBackingInt(@intCast(r.row.int(idx))),
                .optional => |opt| r.coerceOptional(opt.child, idx),
                .pointer => switch (T) {
                    []u8, []const u8 => @compileError("use textNoDupe()"),
                    else => @compileError("type " ++ @typeName(T) ++ " not supported"),
                },
                else => @compileError("type " ++ @typeName(T) ++ " not supported"),
            };
        }

        fn coerceOptional(r: Self, Child: type, idx: usize) ?Child {
            return switch (@typeInfo(Child)) {
                .int => {
                    const value = r.row.nullableInt(idx) orelse return null;
                    return @intCast(value);
                },
                .float => {
                    const value = r.row.nullableFloat(idx) orelse return null;
                    return @floatCast(value);
                },
                .bool => return r.row.nullableBoolean(idx),
                .@"enum" => {
                    const value = r.row.nullableInt(idx) orelse return null;
                    return @fromBackingInt(@intCast(value));
                },
                else => @compileError("type ?" ++ @typeName(Child) ++ " not supported"),
            };
        }

        fn ColType(col: std.meta.FieldEnum(s.cols)) type {
            const c: s.cols = undefined;
            return @TypeOf(@field(c, @tagName(col)));
        }
    };
}
