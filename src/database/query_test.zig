const std = @import("std");
const zigweb = @import("zigweb");

const t = std.testing;
const database = zigweb.database;
const zqlite = zigweb.zqlite;

const Flavor = enum(i64) {
    vanilla = 1,
    chocolate = 2,
};

const PackedFlags = packed struct(u8) {
    admin: bool,
    editor: bool,
    _: u6 = 0,
};

/// Every pool prepares the library's statements too, so its tables are here.
const BindingTables = struct {
    pub const users = zigweb.tables.users;
    pub const credentials = zigweb.tables.credentials;
    pub const sessions = zigweb.tables.sessions;
    pub const binding_test: zigweb.tables.Table = .{
        .schema =
        \\CREATE TABLE IF NOT EXISTS binding_test (
        \\  id INTEGER PRIMARY KEY,
        \\  flavor INTEGER NOT NULL,
        \\  maybe_flavor INTEGER,
        \\  flags INTEGER NOT NULL,
        \\  lo INTEGER,
        \\  hi INTEGER,
        \\  score REAL
        \\);
        ,
    };
    pub const fk_child: zigweb.tables.Table = .{
        .schema =
        \\CREATE TABLE IF NOT EXISTS fk_child (
        \\  id INTEGER PRIMARY KEY,
        \\  parent INTEGER REFERENCES binding_test (id) DEFERRABLE INITIALLY DEFERRED
        \\);
        ,
    };
};

const binding_cols = struct {
    flavor: Flavor,
    maybe_flavor: ?Flavor,
    flags: i64,
    lo: ?i64,
    hi: ?u64,
    score: ?f64,
};

const BindingQuery = enum {
    insert_positional,
    insert_named,
    insert_returning,
    insert_returning_many,
    insert_orphans,
    select_row,
    select_named_row,

    pub fn spec(comptime q: BindingQuery) database.Spec {
        return switch (q) {
            .insert_positional => .{
                .sql = "INSERT INTO binding_test (id, flavor, maybe_flavor, flags, lo, hi, score) VALUES (?, ?, ?, ?, ?, ?, ?)",
                .kind = .exec,
                .args = struct { i64, Flavor, ?Flavor, PackedFlags, i64, i64, f64 },
            },
            .insert_named => .{
                .sql = "INSERT INTO binding_test (id, flavor, maybe_flavor, flags, lo, hi, score) VALUES (:id, :flavor, :maybe_flavor, :flags, :bound, :bound, :score)",
                .kind = .exec,
                .args = struct {
                    id: i64,
                    flavor: Flavor,
                    maybe_flavor: ?Flavor,
                    flags: PackedFlags,
                    bound: i64,
                    score: f64,
                },
            },
            .insert_returning => .{
                .sql = "INSERT INTO binding_test (id, flavor, flags, score) VALUES (?, ?, 0, ?) ON CONFLICT DO NOTHING RETURNING id, flavor, score",
                .kind = .returning,
                .cols = struct { id: i64, flavor: Flavor, score: ?f64 },
                .args = struct { i64, Flavor, f64 },
            },
            .insert_returning_many => .{
                .sql = "INSERT INTO binding_test (flavor, flags) VALUES (1, 0), (2, 0) RETURNING id",
                .kind = .returning,
                .cols = struct { id: i64 },
            },
            .insert_orphans => .{
                .sql = "INSERT INTO fk_child (parent) VALUES (100), (101) RETURNING id",
                .kind = .returning,
                .cols = struct { id: i64 },
            },
            .select_row => .{
                .sql = "SELECT flavor, maybe_flavor, flags, lo, hi, score FROM binding_test WHERE id = ?",
                .kind = .row,
                .cols = binding_cols,
                .args = struct { i64 },
            },
            .select_named_row => .{
                .sql = "SELECT flavor, maybe_flavor, flags, lo, hi, score FROM binding_test WHERE id = :id",
                .kind = .row,
                .cols = binding_cols,
                .args = struct { id: i64 },
            },
        };
    }

    pub fn run(comptime q: BindingQuery, conn: *database.Conn, args: database.Args(spec(q))) database.Result(spec(q)) {
        return conn.run(BindingQuery, q, args);
    }
};

fn openTestPool() !*database.Pool {
    return database.Pool.init(BindingTables, BindingQuery, .{ .size = 1, .path = ":memory:", .gpa = t.allocator });
}

test "query positional binding handles enums optional enums and packed structs" {
    const pool = try openTestPool();
    defer pool.deinit();
    const conn = try pool.acquire(t.io);
    defer pool.release(t.io, conn);

    try BindingQuery.run(.insert_positional, conn, .{
        1,
        .chocolate,
        .vanilla,
        .{ .admin = true, .editor = false },
        10,
        20,
        12.5,
    });

    const row = BindingQuery.run(.select_row, conn, .{1}).?;
    defer row.deinit();

    try t.expectEqual(Flavor.chocolate, row.get(.flavor));
    try t.expectEqual(@as(?Flavor, .vanilla), row.get(.maybe_flavor));
    try t.expectEqual(@as(i64, @intCast(@as(u8, @bitCast(@as(PackedFlags, .{ .admin = true, .editor = false }))))), row.get(.flags));
    try t.expectEqual(@as(?i64, 10), row.get(.lo));
    try t.expectEqual(@as(?u64, 20), row.get(.hi));
    try t.expectEqual(@as(?f64, 12.5), row.get(.score));
}

test "query named :args bind by field and reuse repeated parameters" {
    const pool = try openTestPool();
    defer pool.deinit();
    const conn = try pool.acquire(t.io);
    defer pool.release(t.io, conn);

    try BindingQuery.run(.insert_named, conn, .{
        .id = 2,
        .flavor = .vanilla,
        .maybe_flavor = null,
        .flags = .{ .admin = true, .editor = true },
        .bound = 77,
        .score = 3.25,
    });

    const row = BindingQuery.run(.select_named_row, conn, .{ .id = 2 }).?;
    defer row.deinit();

    try t.expectEqual(Flavor.vanilla, row.get(.flavor));
    try t.expectEqual(@as(?Flavor, null), row.get(.maybe_flavor));
    try t.expectEqual(@as(i64, @intCast(@as(u8, @bitCast(@as(PackedFlags, .{ .admin = true, .editor = true }))))), row.get(.flags));
    try t.expectEqual(@as(?i64, 77), row.get(.lo));
    try t.expectEqual(@as(?u64, 77), row.get(.hi));
    try t.expectEqual(@as(?f64, 3.25), row.get(.score));
}

fn countRows(conn: *database.Conn) i64 {
    const row = (conn.raw.row("SELECT count(*) FROM binding_test", .{}) catch unreachable).?;
    defer row.deinit();
    return row.int(0);
}

fn insertRow(conn: *database.Conn, id: i64) !void {
    try BindingQuery.run(.insert_positional, conn, .{ id, .vanilla, null, .{ .admin = false, .editor = false }, 0, 0, 0 });
}

test "Tx commits, and rolls back when it ends uncommitted" {
    const pool = try openTestPool();
    defer pool.deinit();
    const conn = try pool.acquire(t.io);
    defer pool.release(t.io, conn);

    {
        var tx = try conn.begin();
        defer tx.end();
        try t.expectEqual(database.Tx.Kind.write, tx.kind);
        try insertRow(tx.conn, 1);
        try tx.commit();
    }
    {
        var tx = try conn.begin();
        defer tx.end();
        try insertRow(tx.conn, 2);
    }
    try t.expectEqual(@as(i64, 1), countRows(conn));
    try t.expect(zqlite.c.sqlite3_get_autocommit(conn.raw.conn) != 0);
}

test "Tx rolls back on an early error return" {
    const pool = try openTestPool();
    defer pool.deinit();
    const conn = try pool.acquire(t.io);
    defer pool.release(t.io, conn);

    const unit = struct {
        fn run(c: *database.Conn) !void {
            var tx = try c.begin();
            defer tx.end();
            try insertRow(tx.conn, 1);
            return error.Refused;
        }
    };
    try t.expectError(error.Refused, unit.run(conn));
    try t.expectEqual(@as(i64, 0), countRows(conn));
}

test "Tx savepoints commit and roll back inside the enclosing transaction" {
    const pool = try openTestPool();
    defer pool.deinit();
    const conn = try pool.acquire(t.io);
    defer pool.release(t.io, conn);

    // Savepoint rolled back, outer committed: only the outer row stays.
    {
        var outer = try conn.begin();
        defer outer.end();
        try insertRow(outer.conn, 1);
        {
            var inner = try outer.savepoint();
            defer inner.end();
            try t.expectEqual(database.Tx.Kind.savepoint, inner.kind);
            try insertRow(inner.conn, 2);
        }
        try outer.commit();
    }
    try t.expectEqual(@as(i64, 1), countRows(conn));

    // Savepoint released, outer rolled back: nothing stays.
    {
        var outer = try conn.begin();
        defer outer.end();
        var inner = try outer.savepoint();
        defer inner.end();
        try insertRow(inner.conn, 3);
        try inner.commit();
    }
    try t.expectEqual(@as(i64, 1), countRows(conn));
    try t.expect(zqlite.c.sqlite3_get_autocommit(conn.raw.conn) != 0);
}

test "beginRead holds a snapshot and always rolls back" {
    const pool = try openTestPool();
    defer pool.deinit();
    const conn = try pool.acquire(t.io);
    defer pool.release(t.io, conn);
    try insertRow(conn, 1);

    var snapshot = try conn.beginRead();
    defer snapshot.end();
    try t.expectEqual(database.Tx.Kind.read, snapshot.kind);
    // The snapshot is taken at beginRead, before any read of the caller's.
    try t.expectEqual(zqlite.c.SQLITE_TXN_READ, zqlite.c.sqlite3_txn_state(conn.raw.conn, "main"));
    const row = BindingQuery.run(.select_row, snapshot.conn, .{1}).?;
    row.deinit();
    snapshot.end();
    try t.expect(zqlite.c.sqlite3_get_autocommit(conn.raw.conn) != 0);
}

test "beginRead leaves no transaction open when its snapshot read fails" {
    const pool = try openTestPool();
    defer pool.deinit();
    const conn = try pool.acquire(t.io);
    defer pool.release(t.io, conn);
    // Refuse every SELECT: BEGIN succeeds, the snapshot read does not.
    const deny = struct {
        fn select(_: ?*anyopaque, action: c_int, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8) callconv(.c) c_int {
            return if (action == zqlite.c.SQLITE_SELECT) zqlite.c.SQLITE_DENY else zqlite.c.SQLITE_OK;
        }
    };
    _ = zqlite.c.sqlite3_set_authorizer(conn.raw.conn, &deny.select, null);
    if (conn.beginRead()) |_| return error.TestUnexpectedResult else |_| {}
    _ = zqlite.c.sqlite3_set_authorizer(conn.raw.conn, null, null);
    try t.expect(zqlite.c.sqlite3_get_autocommit(conn.raw.conn) != 0);
}

test "savepoint refuses a transaction SQLite already rolled back" {
    const pool = try openTestPool();
    defer pool.deinit();
    const conn = try pool.acquire(t.io);
    defer pool.release(t.io, conn);

    var tx = try conn.begin();
    defer tx.end();
    // An interrupted INSERT inside an explicit transaction rolls the whole
    // transaction back.
    const interrupt = struct {
        fn always(_: ?*anyopaque) callconv(.c) c_int {
            return 1;
        }
    };
    zqlite.c.sqlite3_progress_handler(conn.raw.conn, 1, &interrupt.always, null);
    if (insertRow(tx.conn, 1)) |_| return error.TestUnexpectedResult else |_| {}
    zqlite.c.sqlite3_progress_handler(conn.raw.conn, 0, null, null);
    try t.expect(zqlite.c.sqlite3_get_autocommit(conn.raw.conn) != 0);

    try t.expectError(error.TransactionRolledBack, tx.savepoint());
    tx.end();
    try t.expect(zqlite.c.sqlite3_get_autocommit(conn.raw.conn) != 0);
}

test "returning reads its one row into cols and leaves the statement reset" {
    const pool = try openTestPool();
    defer pool.deinit();
    const conn = try pool.acquire(t.io);
    defer pool.release(t.io, conn);

    var tx = try conn.begin();
    defer tx.end();
    const got = try BindingQuery.run(.insert_returning, tx.conn, .{ 5, .chocolate, 1.5 });
    try t.expectEqual(@as(i64, 5), got.id);
    try t.expectEqual(Flavor.chocolate, got.flavor);
    try t.expectEqual(@as(?f64, 1.5), got.score);
    // The conflicting insert is ignored and returns no row.
    try t.expectError(error.NoRows, BindingQuery.run(.insert_returning, tx.conn, .{ 5, .vanilla, 2 }));
    try t.expectError(error.MultipleRows, BindingQuery.run(.insert_returning_many, tx.conn, .{}));
    // Commit succeeds only when no statement is left mid-step.
    try tx.commit();
    try t.expectEqual(@as(i64, 3), countRows(conn));
}

test "returning reports an error SQLite raises when the statement finishes" {
    const pool = try openTestPool();
    defer pool.deinit();
    const conn = try pool.acquire(t.io);
    defer pool.release(t.io, conn);

    // Outside a transaction the deferred foreign key is checked as the
    // statement commits, after both rows; that error wins over MultipleRows.
    try t.expectError(error.ConstraintForeignKey, BindingQuery.run(.insert_orphans, conn, .{}));
    const row = (try conn.raw.row("SELECT count(*) FROM fk_child", .{})).?;
    defer row.deinit();
    try t.expectEqual(@as(i64, 0), row.int(0));
}

const PoolTables = struct {
    pub const users = zigweb.tables.users;
    pub const credentials = zigweb.tables.credentials;
    pub const sessions = zigweb.tables.sessions;
    pub const items: zigweb.tables.Table = .{
        .schema =
        \\CREATE TABLE IF NOT EXISTS items (
        \\  id INTEGER PRIMARY KEY
        \\);
        ,
    };
};

const PoolQuery = enum {
    insert,
    count,

    pub fn spec(comptime q: PoolQuery) database.Spec {
        return switch (q) {
            .insert => .{ .sql = "INSERT INTO items (id) VALUES (?)", .kind = .exec, .args = struct { i64 } },
            .count => .{ .sql = "SELECT count(*) AS n FROM items", .kind = .row, .cols = struct { n: i64 } },
        };
    }

    pub fn run(comptime q: PoolQuery, conn: *database.Conn, args: database.Args(spec(q))) database.Result(spec(q)) {
        return conn.run(PoolQuery, q, args);
    }
};

/// Every statement, the library's and the app's, belongs to `conn`.
fn expectOwnStatements(conn: *database.Conn) !void {
    try t.expectEqual(@as(usize, 2), conn.app.len);
    for (conn.app) |stmt| try t.expect(zqlite.c.sqlite3_db_handle(stmt) == conn.raw.conn);
    for (conn.lib.values) |stmt| try t.expect(zqlite.c.sqlite3_db_handle(stmt) == conn.raw.conn);
}

test "pool hands each holder its own migrated connection and statements" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, ".zig-cache/tmp/{s}/pool.db", .{tmp.sub_path}, 0);

    const pool = try database.Pool.init(PoolTables, PoolQuery, .{ .size = 2, .path = path, .gpa = t.allocator });
    defer pool.deinit();

    {
        const a = try pool.acquire(t.io);
        defer pool.release(t.io, a);
        const b = try pool.acquire(t.io);
        defer pool.release(t.io, b);
        try t.expect(a != b);
        try t.expect(a.raw.conn != b.raw.conn);
        try expectOwnStatements(a);
        try expectOwnStatements(b);

        // Separate connections to one database: a commit on one is seen by the other.
        try PoolQuery.run(.insert, a, .{1});
        const row = PoolQuery.run(.count, b, .{}).?;
        defer row.deinit();
        try t.expectEqual(@as(i64, 1), row.get(.n));
    }

    // Released connections come back with their own statements.
    const c = try pool.acquire(t.io);
    defer pool.release(t.io, c);
    try expectOwnStatements(c);
}

test "pool rejects configurations that can't share one database" {
    const Pool = database.Pool;
    try t.expectError(error.InvalidPoolSize, Pool.init(PoolTables, PoolQuery, .{ .size = 0, .path = "unused.db", .gpa = t.allocator }));
    try t.expectError(error.PrivateDatabase, Pool.init(PoolTables, PoolQuery, .{ .size = 2, .path = ":memory:", .gpa = t.allocator }));
    try t.expectError(error.PrivateDatabase, Pool.init(PoolTables, PoolQuery, .{ .size = 2, .path = "", .gpa = t.allocator }));
    try t.expectError(error.PrivateDatabase, Pool.init(PoolTables, PoolQuery, .{ .size = 2, .path = ":memory:\x00x", .gpa = t.allocator }));

    const single = try Pool.init(PoolTables, PoolQuery, .{ .size = 1, .path = ":memory:", .gpa = t.allocator });
    single.deinit();
}

/// Out of index order with a good tag on each side of the bad one, so
/// whatever order `Conn.init` prepares in, it has prepared one by the time
/// `bad` fails, and must finalize it.
const BadQuery = enum(u8) {
    good_high = 2,
    bad = 1,
    good_low = 0,

    pub fn spec(comptime q: BadQuery) database.Spec {
        return switch (q) {
            .good_high, .good_low => .{ .sql = "SELECT 1", .kind = .exec },
            .bad => .{ .sql = "SELECT nope FROM missing_table", .kind = .exec },
        };
    }
};

const long_comment: [3000]u8 = @splat('x');

/// Tag values `EnumIndexer` can't index, and SQL long enough to need a
/// raised comptime branch quota.
const SignedQuery = enum(i2) {
    a = -2,
    b = -1,
    c = 0,
    d = 1,

    pub fn spec(comptime q: SignedQuery) database.Spec {
        return .{
            .sql = switch (q) {
                .a => "SELECT -2 AS n",
                .b => "SELECT -1 AS n",
                .c => "SELECT 0 AS n",
                .d => "SELECT 1 AS n /* " ++ long_comment ++ " */",
            },
            .kind = .row,
            .cols = struct { n: i64 },
        };
    }

    pub fn run(comptime q: SignedQuery, conn: *database.Conn, args: database.Args(spec(q))) database.Result(spec(q)) {
        return conn.run(SignedQuery, q, args);
    }
};

test "each tag runs its own statement whatever its value" {
    const pool = try database.Pool.init(PoolTables, SignedQuery, .{ .size = 1, .path = ":memory:", .gpa = t.allocator });
    defer pool.deinit();
    const conn = try pool.acquire(t.io);
    defer pool.release(t.io, conn);

    inline for (comptime std.enums.values(SignedQuery)) |q| {
        const row = SignedQuery.run(q, conn, .{}).?;
        defer row.deinit();
        try t.expectEqual(@as(i64, @backingInt(q)), row.get(.n));
    }
}

/// Enough tags to need a raised comptime branch quota wherever `Conn`
/// loops over them.
const WideQuery = enum {
    t0,
    t1,
    t2,
    t3,
    t4,
    t5,
    t6,
    t7,
    t8,
    t9,
    t10,
    t11,
    t12,
    t13,
    t14,
    t15,
    t16,
    t17,
    t18,
    t19,
    t20,
    t21,
    t22,
    t23,
    t24,
    t25,
    t26,
    t27,
    t28,
    t29,
    t30,
    t31,
    t32,
    t33,
    t34,
    t35,
    t36,
    t37,
    t38,
    t39,

    pub fn spec(comptime q: WideQuery) database.Spec {
        return .{ .sql = "SELECT " ++ @tagName(q)[1..] ++ " AS n", .kind = .row, .cols = struct { n: i64 } };
    }

    pub fn run(comptime q: WideQuery, conn: *database.Conn, args: database.Args(spec(q))) database.Result(spec(q)) {
        return conn.run(WideQuery, q, args);
    }
};

test "an enum with many tags prepares and runs each" {
    const pool = try database.Pool.init(PoolTables, WideQuery, .{ .size = 1, .path = ":memory:", .gpa = t.allocator });
    defer pool.deinit();
    const conn = try pool.acquire(t.io);
    defer pool.release(t.io, conn);

    @setEvalBranchQuota(100 * std.enums.values(WideQuery).len);
    inline for (comptime std.enums.values(WideQuery), 0..) |q, i| {
        const row = WideQuery.run(q, conn, .{}).?;
        defer row.deinit();
        try t.expectEqual(@as(i64, i), row.get(.n));
    }
}

const MultiQuery = enum {
    two,
    pub fn spec(comptime q: MultiQuery) database.Spec {
        return switch (q) {
            .two => .{ .sql = "SELECT 1; SELECT 2", .kind = .exec },
        };
    }
};

/// Only trailing semicolons and comments after the statement: accepted.
const TrailingQuery = enum {
    one,
    pub fn spec(comptime q: TrailingQuery) database.Spec {
        return switch (q) {
            .one => .{ .sql = "SELECT 1;; -- done\n/* note */", .kind = .exec },
        };
    }
};

const EmptyQuery = enum {
    comment,
    pub fn spec(comptime q: EmptyQuery) database.Spec {
        return switch (q) {
            .comment => .{ .sql = "-- nothing here", .kind = .exec },
        };
    }
};

/// Declares a column its SQL doesn't return.
const ShortQuery = enum {
    one,
    pub fn spec(comptime q: ShortQuery) database.Spec {
        return switch (q) {
            .one => .{ .sql = "INSERT INTO items (id) VALUES (1) RETURNING id", .kind = .returning, .cols = struct { id: i64, version: i64 } },
        };
    }
};

/// A `.returning` whose SQL lacks the RETURNING clause.
const NoReturningQuery = enum {
    one,
    pub fn spec(comptime q: NoReturningQuery) database.Spec {
        return switch (q) {
            .one => .{ .sql = "INSERT INTO items (id) VALUES (1)", .kind = .returning },
        };
    }
};

fn expectInitFails(expected: anyerror, comptime Q: type) !void {
    const raw = try zqlite.open(":memory:", database.open_flags);
    defer raw.close();
    try zigweb.migrate.migrateSchema(PoolTables, t.allocator, raw);
    try t.expectError(expected, database.Conn.init(raw, Q, t.allocator));
    // Every statement prepared before the failure was finalized.
    try t.expect(zqlite.c.sqlite3_next_stmt(raw.conn, null) == null);
}

test "conn init fails on SQL that doesn't prepare and finalizes what it prepared" {
    try expectInitFails(error.QueryDoesNotPrepare, BadQuery);
}

test "conn init rejects SQL that isn't exactly one statement or lacks a declared column" {
    try expectInitFails(error.MultipleStatements, MultiQuery);
    try expectInitFails(error.EmptyStatement, EmptyQuery);
    try expectInitFails(error.MissingColumns, ShortQuery);
    try expectInitFails(error.NoColumns, NoReturningQuery);

    const raw = try zqlite.open(":memory:", database.open_flags);
    errdefer raw.close();
    try zigweb.migrate.migrateSchema(PoolTables, t.allocator, raw);
    var conn = try database.Conn.init(raw, TrailingQuery, t.allocator);
    conn.deinit(t.allocator); // closes `raw`
}

test "pool init fails when a statement doesn't prepare" {
    try t.expectError(error.QueryDoesNotPrepare, database.Pool.init(PoolTables, BadQuery, .{ .size = 1, .path = ":memory:", .gpa = t.allocator }));
}

test "pool acquire waiting on a full pool can be canceled" {
    const Pool = database.Pool;
    const pool = try Pool.init(PoolTables, PoolQuery, .{ .size = 1, .path = ":memory:", .gpa = t.allocator });
    defer pool.deinit();

    {
        const held = try pool.acquire(t.io);
        defer pool.release(t.io, held);
        var waiter = t.io.concurrent(Pool.acquire, .{ pool, t.io }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => return error.SkipZigTest,
        };
        // Give the waiter time to block on the full pool rather than on the mutex.
        // Not `try`: returning here would leave the waiter running.
        t.io.sleep(.fromMilliseconds(20), .awake) catch {};
        if (waiter.cancel(t.io)) |slot| {
            pool.release(t.io, slot);
            return error.TestUnexpectedResult;
        } else |err| try t.expectEqual(error.Canceled, err);
    }

    // The canceled waiter took nothing: the slot is still there.
    const again = try pool.acquire(t.io);
    pool.release(t.io, again);
}
