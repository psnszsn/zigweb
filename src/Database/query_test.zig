const std = @import("std");
const zigweb = @import("zigweb");

const t = std.testing;
const Database = zigweb.Database;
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

const BindingQueries = struct {
    insert_positional: Database.Query(
        "INSERT INTO binding_test (id, flavor, maybe_flavor, flags, lo, hi, score) VALUES (?, ?, ?, ?, ?, ?, ?)",
        .{
            .kind = .exec,
            .args = struct {
                i64,
                Flavor,
                ?Flavor,
                PackedFlags,
                i64,
                i64,
                f64,
            },
        },
    ),
    insert_named: Database.Query(
        "INSERT INTO binding_test (id, flavor, maybe_flavor, flags, lo, hi, score) VALUES (:id, :flavor, :maybe_flavor, :flags, :bound, :bound, :score)",
        .{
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
    ),
    select_row: Database.Query(
        "SELECT flavor, maybe_flavor, flags, lo, hi, score FROM binding_test WHERE id = ?",
        .{
            .kind = .row,
            .cols = struct {
                flavor: Flavor,
                maybe_flavor: ?Flavor,
                flags: i64,
                lo: ?i64,
                hi: ?u64,
                score: ?f64,
            },
            .args = struct { i64 },
        },
    ),
    select_named_row: Database.Query(
        "SELECT flavor, maybe_flavor, flags, lo, hi, score FROM binding_test WHERE id = :id",
        .{
            .kind = .row,
            .cols = struct {
                flavor: Flavor,
                maybe_flavor: ?Flavor,
                flags: i64,
                lo: ?i64,
                hi: ?u64,
                score: ?f64,
            },
            .args = struct { id: i64 },
        },
    ),
};

fn openTestDb() Database {
    const conn = zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.ReadWrite | zqlite.OpenFlags.EXResCode) catch
        @panic("failed to open in-memory db");
    conn.execNoArgs(
        \\CREATE TABLE binding_test (
        \\  id INTEGER PRIMARY KEY,
        \\  flavor INTEGER NOT NULL,
        \\  maybe_flavor INTEGER,
        \\  flags INTEGER NOT NULL,
        \\  lo INTEGER,
        \\  hi INTEGER,
        \\  score REAL
        \\)
    ) catch @panic("failed to create binding_test");
    return .{ .conn = conn };
}

test "Query positional binding handles enums optional enums and packed structs" {
    const db = openTestDb();
    defer db.close();

    var qs = db.initQueries(BindingQueries);
    defer db.deinitQueries(BindingQueries, &qs);

    try qs.insert_positional.run(@src(), db, .{
        1,
        .chocolate,
        .vanilla,
        .{ .admin = true, .editor = false },
        10,
        20,
        12.5,
    });

    const row = qs.select_row.run(@src(), db, .{1}).?;
    defer row.deinit();

    try t.expectEqual(Flavor.chocolate, row.get(.flavor));
    try t.expectEqual(@as(?Flavor, .vanilla), row.get(.maybe_flavor));
    try t.expectEqual(@as(i64, @intCast(@as(u8, @bitCast(@as(PackedFlags, .{ .admin = true, .editor = false }))))), row.get(.flags));
    try t.expectEqual(@as(?i64, 10), row.get(.lo));
    try t.expectEqual(@as(?u64, 20), row.get(.hi));
    try t.expectEqual(@as(?f64, 12.5), row.get(.score));
}

test "Query named :args bind by field and reuse repeated parameters" {
    const db = openTestDb();
    defer db.close();

    var qs = db.initQueries(BindingQueries);
    defer db.deinitQueries(BindingQueries, &qs);

    try qs.insert_named.run(@src(), db, .{
        .id = 2,
        .flavor = .vanilla,
        .maybe_flavor = null,
        .flags = .{ .admin = true, .editor = true },
        .bound = 77,
        .score = 3.25,
    });

    const row = qs.select_named_row.run(@src(), db, .{ .id = 2 }).?;
    defer row.deinit();

    try t.expectEqual(Flavor.vanilla, row.get(.flavor));
    try t.expectEqual(@as(?Flavor, null), row.get(.maybe_flavor));
    try t.expectEqual(@as(i64, @intCast(@as(u8, @bitCast(@as(PackedFlags, .{ .admin = true, .editor = true }))))), row.get(.flags));
    try t.expectEqual(@as(?i64, 77), row.get(.lo));
    try t.expectEqual(@as(?u64, 77), row.get(.hi));
    try t.expectEqual(@as(?f64, 3.25), row.get(.score));
}

fn countRows(db: Database) i64 {
    const row = (db.conn.row("SELECT count(*) FROM binding_test", .{}) catch unreachable).?;
    defer row.deinit();
    return row.int(0);
}

fn insertRow(qs: *const BindingQueries, db: Database, id: i64) !void {
    try qs.insert_positional.run(@src(), db, .{ id, .vanilla, null, .{ .admin = false, .editor = false }, 0, 0, 0 });
}

test "Tx commits, and rolls back when it ends uncommitted" {
    const db = openTestDb();
    defer db.close();
    var qs = db.initQueries(BindingQueries);
    defer db.deinitQueries(BindingQueries, &qs);

    {
        var tx = try db.begin();
        defer tx.end();
        try t.expectEqual(Database.Tx.Kind.write, tx.kind);
        try insertRow(&qs, tx.db, 1);
        try tx.commit();
    }
    {
        var tx = try db.begin();
        defer tx.end();
        try insertRow(&qs, tx.db, 2);
    }
    try t.expectEqual(@as(i64, 1), countRows(db));
    try t.expect(zqlite.c.sqlite3_get_autocommit(db.conn.conn) != 0);
}

test "Tx rolls back on an early error return" {
    const db = openTestDb();
    defer db.close();
    var qs = db.initQueries(BindingQueries);
    defer db.deinitQueries(BindingQueries, &qs);

    const unit = struct {
        fn run(d: Database, q: *const BindingQueries) !void {
            var tx = try d.begin();
            defer tx.end();
            try insertRow(q, tx.db, 1);
            return error.Refused;
        }
    };
    try t.expectError(error.Refused, unit.run(db, &qs));
    try t.expectEqual(@as(i64, 0), countRows(db));
}

test "Tx savepoints commit and roll back inside the enclosing transaction" {
    const db = openTestDb();
    defer db.close();
    var qs = db.initQueries(BindingQueries);
    defer db.deinitQueries(BindingQueries, &qs);

    // Savepoint rolled back, outer committed: only the outer row stays.
    {
        var outer = try db.begin();
        defer outer.end();
        try insertRow(&qs, outer.db, 1);
        {
            var inner = try outer.savepoint();
            defer inner.end();
            try t.expectEqual(Database.Tx.Kind.savepoint, inner.kind);
            try insertRow(&qs, inner.db, 2);
        }
        try outer.commit();
    }
    try t.expectEqual(@as(i64, 1), countRows(db));

    // Savepoint released, outer rolled back: nothing stays.
    {
        var outer = try db.begin();
        defer outer.end();
        var inner = try outer.savepoint();
        defer inner.end();
        try insertRow(&qs, inner.db, 3);
        try inner.commit();
    }
    try t.expectEqual(@as(i64, 1), countRows(db));
    try t.expect(zqlite.c.sqlite3_get_autocommit(db.conn.conn) != 0);
}

test "beginRead holds a snapshot and always rolls back" {
    const db = openTestDb();
    defer db.close();
    var qs = db.initQueries(BindingQueries);
    defer db.deinitQueries(BindingQueries, &qs);
    try insertRow(&qs, db, 1);

    var snapshot = try db.beginRead();
    defer snapshot.end();
    try t.expectEqual(Database.Tx.Kind.read, snapshot.kind);
    // The snapshot is taken at beginRead, before any read of the caller's.
    try t.expectEqual(zqlite.c.SQLITE_TXN_READ, zqlite.c.sqlite3_txn_state(db.conn.conn, "main"));
    const row = qs.select_row.run(@src(), snapshot.db, .{1}).?;
    row.deinit();
    snapshot.end();
    try t.expect(zqlite.c.sqlite3_get_autocommit(db.conn.conn) != 0);
}

test "beginRead leaves no transaction open when its snapshot read fails" {
    const db = openTestDb();
    defer db.close();
    // Refuse every SELECT: BEGIN succeeds, the snapshot read does not.
    const deny = struct {
        fn select(_: ?*anyopaque, action: c_int, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8) callconv(.c) c_int {
            return if (action == zqlite.c.SQLITE_SELECT) zqlite.c.SQLITE_DENY else zqlite.c.SQLITE_OK;
        }
    };
    _ = zqlite.c.sqlite3_set_authorizer(db.conn.conn, &deny.select, null);
    if (db.beginRead()) |_| return error.TestUnexpectedResult else |_| {}
    _ = zqlite.c.sqlite3_set_authorizer(db.conn.conn, null, null);
    try t.expect(zqlite.c.sqlite3_get_autocommit(db.conn.conn) != 0);
}

test "savepoint refuses a transaction SQLite already rolled back" {
    const db = openTestDb();
    defer db.close();
    var qs = db.initQueries(BindingQueries);
    defer db.deinitQueries(BindingQueries, &qs);

    var tx = try db.begin();
    defer tx.end();
    // An interrupted INSERT inside an explicit transaction rolls the whole
    // transaction back.
    const interrupt = struct {
        fn always(_: ?*anyopaque) callconv(.c) c_int {
            return 1;
        }
    };
    zqlite.c.sqlite3_progress_handler(db.conn.conn, 1, &interrupt.always, null);
    if (insertRow(&qs, tx.db, 1)) |_| return error.TestUnexpectedResult else |_| {}
    zqlite.c.sqlite3_progress_handler(db.conn.conn, 0, null, null);
    try t.expect(zqlite.c.sqlite3_get_autocommit(db.conn.conn) != 0);

    try t.expectError(error.TransactionRolledBack, tx.savepoint());
    tx.end();
    try t.expect(zqlite.c.sqlite3_get_autocommit(db.conn.conn) != 0);
}

const PoolTables = struct {
    pub const items: zigweb.tables.Table = .{
        .schema =
        \\CREATE TABLE IF NOT EXISTS items (
        \\  id INTEGER PRIMARY KEY
        \\);
        ,
    };
};

const PoolQueries = struct {
    insert: Database.Query("INSERT INTO items (id) VALUES (?)", .{ .kind = .exec, .args = struct { i64 } }),
    count: Database.Query("SELECT count(*) AS n FROM items", .{ .kind = .row, .cols = struct { n: i64 } }),
};

test "pool hands each holder its own migrated connection and statements" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, ".zig-cache/tmp/{s}/pool.db", .{tmp.sub_path}, 0);

    const Pool = Database.Pool(PoolTables, struct { items: PoolQueries });
    const pool = try Pool.init(.{ .size = 2, .path = path, .gpa = t.allocator });
    defer pool.deinit();

    {
        const a = try pool.acquire(t.io);
        defer pool.release(t.io, a);
        const b = try pool.acquire(t.io);
        defer pool.release(t.io, b);
        try t.expect(a != b);
        try t.expect(a.db.conn.conn != b.db.conn.conn);
        for ([_]*Pool.Slot{ a, b }) |slot| {
            try t.expect(zqlite.c.sqlite3_db_handle(slot.qs.items.insert.stmt) == slot.db.conn.conn);
        }

        // Separate connections to one database: a commit on one is seen by the other.
        try a.qs.items.insert.run(@src(), a.db, .{1});
        const row = b.qs.items.count.run(@src(), b.db, .{}).?;
        defer row.deinit();
        try t.expectEqual(@as(i64, 1), row.get(.n));
    }

    // Released slots come back with their own statements.
    const c = try pool.acquire(t.io);
    defer pool.release(t.io, c);
    try t.expect(zqlite.c.sqlite3_db_handle(c.qs.items.insert.stmt) == c.db.conn.conn);
    try t.expect(zqlite.c.sqlite3_db_handle(c.qs.items.count.stmt) == c.db.conn.conn);
}

test "pool lender lends a slot's statements for one field" {
    const Pool = Database.Pool(PoolTables, struct { items: PoolQueries });
    const pool = try Pool.init(.{ .size = 1, .path = ":memory:", .gpa = t.allocator });
    defer pool.deinit();

    const lender = pool.lender(.items);
    {
        const lease = try lender.acquire(t.io);
        defer lender.release(t.io, lease);
        const slot: *Pool.Slot = @ptrCast(@alignCast(lease.handle));
        try t.expect(lease.qs == &slot.qs.items);
        try t.expect(lease.db.conn.conn == slot.db.conn.conn);
        try lease.qs.insert.run(@src(), lease.db, .{1});
    }
    // Released: the only slot can be taken again.
    const slot = try pool.acquire(t.io);
    defer pool.release(t.io, slot);
    const row = slot.qs.items.count.run(@src(), slot.db, .{}).?;
    defer row.deinit();
    try t.expectEqual(@as(i64, 1), row.get(.n));
}

test "pool rejects configurations that can't share one database" {
    const Pool = Database.Pool(PoolTables, struct { items: PoolQueries });
    try t.expectError(error.InvalidPoolSize, Pool.init(.{ .size = 0, .path = "unused.db", .gpa = t.allocator }));
    try t.expectError(error.PrivateDatabase, Pool.init(.{ .size = 2, .path = ":memory:", .gpa = t.allocator }));
    try t.expectError(error.PrivateDatabase, Pool.init(.{ .size = 2, .path = "", .gpa = t.allocator }));
    try t.expectError(error.PrivateDatabase, Pool.init(.{ .size = 2, .path = ":memory:\x00x", .gpa = t.allocator }));

    const single = try Pool.init(.{ .size = 1, .path = ":memory:", .gpa = t.allocator });
    single.deinit();
}

test "pool acquire waiting on a full pool can be canceled" {
    const Pool = Database.Pool(PoolTables, struct { items: PoolQueries });
    const pool = try Pool.init(.{ .size = 1, .path = ":memory:", .gpa = t.allocator });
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
