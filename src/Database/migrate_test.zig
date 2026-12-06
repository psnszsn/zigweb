const std = @import("std");
const zqlite = @import("zqlite");
const migrate = @import("migrate.zig");
const tables = @import("tables.zig");

const t = std.testing;

fn openMemory() zqlite.Conn {
    return zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.ReadWrite | zqlite.OpenFlags.EXResCode) catch
        @panic("failed to open in-memory db");
}

fn tableExists(conn: zqlite.Conn, name: []const u8) bool {
    var rows = conn.rows(
        "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?",
        .{name},
    ) catch return false;
    defer rows.deinit();
    return rows.next() != null;
}

test "migrate creates all tables from empty db" {
    const conn = openMemory();
    defer conn.close();

    try migrate.migrateSchema(tables, t.allocator, conn);

    for ([_][]const u8{ "auth_users", "auth_credentials", "auth_user_sessions" }) |name| try t.expect(tableExists(conn, name));
}

test "migrate is idempotent on current schema" {
    const conn = openMemory();
    defer conn.close();

    conn.execNoArgs("PRAGMA foreign_keys = true") catch unreachable;
    tables.init(conn) catch @panic("failed to init tables");

    try migrate.migrateSchema(tables, t.allocator, conn);
    try migrate.migrateSchema(tables, t.allocator, conn);

    for ([_][]const u8{ "auth_users", "auth_credentials", "auth_user_sessions" }) |name| try t.expect(tableExists(conn, name));
}

/// The auth tables before users existed: credentials had no owner, and
/// sessions named a credential.
fn expectOldAuthTablesReplaced(conn: zqlite.Conn, old_sessions: []const u8) !void {
    try migrate.migrateSchema(tables, t.allocator, conn);

    try t.expect(!tableExists(conn, "credentials"));
    try t.expect(!tableExists(conn, old_sessions));
    const count = (try conn.row("SELECT (SELECT count(*) FROM auth_users), (SELECT count(*) FROM auth_credentials), (SELECT count(*) FROM auth_user_sessions)", .{})).?;
    defer count.deinit();
    for (0..3) |i| try t.expectEqual(0, count.int(i));
}

test "migrate drops the old plaintext sessions table" {
    const conn = openMemory();
    defer conn.close();

    conn.execNoArgs("PRAGMA foreign_keys = true") catch unreachable;
    try conn.execNoArgs(
        \\CREATE TABLE credentials (id INTEGER PRIMARY KEY, cred_id BLOB NOT NULL UNIQUE, public_key BLOB NOT NULL, created INTEGER NOT NULL DEFAULT (unixepoch()), last_seen INTEGER, name TEXT);
        \\CREATE TABLE sessions (token BLOB PRIMARY KEY, credential INTEGER NOT NULL REFERENCES credentials(id), created INTEGER NOT NULL DEFAULT (unixepoch()));
        \\INSERT INTO credentials (id, cred_id, public_key) VALUES (1, X'01', X'02');
        \\INSERT INTO sessions (token, credential) VALUES (X'00112233445566778899aabbccddeeff', 1);
    );
    try expectOldAuthTablesReplaced(conn, "sessions");
}

test "migrate drops the credential-keyed auth tables" {
    const conn = openMemory();
    defer conn.close();

    conn.execNoArgs("PRAGMA foreign_keys = true") catch unreachable;
    try conn.execNoArgs(
        \\CREATE TABLE credentials (id INTEGER PRIMARY KEY, cred_id BLOB NOT NULL UNIQUE, public_key BLOB NOT NULL, created INTEGER NOT NULL DEFAULT (unixepoch()), last_seen INTEGER, name TEXT);
        \\CREATE TABLE auth_sessions (token_hash BLOB PRIMARY KEY NOT NULL, credential INTEGER NOT NULL REFERENCES credentials(id), created INTEGER NOT NULL, last_seen INTEGER NOT NULL);
        \\INSERT INTO credentials (id, cred_id, public_key) VALUES (1, X'01', X'02');
        \\INSERT INTO auth_sessions (token_hash, credential, created, last_seen) VALUES (X'00', 1, 0, 0);
    );
    try expectOldAuthTablesReplaced(conn, "auth_sessions");
}

test "migrate drops removed tables" {
    const conn = openMemory();
    defer conn.close();

    conn.execNoArgs("PRAGMA foreign_keys = true") catch unreachable;
    tables.init(conn) catch @panic("failed to init tables");

    conn.execNoArgs("CREATE TABLE IF NOT EXISTS old_stuff (id INTEGER PRIMARY KEY)") catch unreachable;
    try t.expect(tableExists(conn, "old_stuff"));

    try migrate.migrateSchema(tables, t.allocator, conn);

    try t.expect(!tableExists(conn, "old_stuff"));
}

test "migrate rebuilds table when table-level UNIQUE is added" {
    const conn = openMemory();
    defer conn.close();
    conn.execNoArgs("PRAGMA foreign_keys = true") catch unreachable;

    conn.execNoArgs(
        \\CREATE TABLE foo (id INTEGER PRIMARY KEY, name TEXT)
    ) catch unreachable;
    conn.execNoArgs("INSERT INTO foo (id, name) VALUES (1, 'a')") catch unreachable;

    const NewTables = struct {
        pub const foo: tables.Table = .{
            .schema =
            \\CREATE TABLE IF NOT EXISTS foo (id INTEGER PRIMARY KEY, name TEXT, UNIQUE(name))
            ,
        };
    };
    try migrate.migrateSchema(NewTables, t.allocator, conn);

    try conn.execNoArgs("INSERT INTO foo (id, name) VALUES (2, 'b')");
    try t.expectError(error.ConstraintUnique, conn.execNoArgs("INSERT INTO foo (id, name) VALUES (3, 'a')"));
}

test "migrate rebuilds table when CHECK constraint changes" {
    const conn = openMemory();
    defer conn.close();
    conn.execNoArgs("PRAGMA foreign_keys = true") catch unreachable;

    conn.execNoArgs(
        \\CREATE TABLE foo (
        \\  id INTEGER PRIMARY KEY,
        \\  status INTEGER NOT NULL DEFAULT 0 CHECK(status IN (0, 1))
        \\)
    ) catch unreachable;
    conn.execNoArgs("INSERT INTO foo (id, status) VALUES (1, 1)") catch unreachable;

    try t.expectError(error.ConstraintCheck, conn.execNoArgs("INSERT INTO foo (id, status) VALUES (2, 2)"));

    const NewTables = struct {
        pub const foo: tables.Table = .{
            .schema =
            \\CREATE TABLE IF NOT EXISTS foo (
            \\  id INTEGER PRIMARY KEY,
            \\  status INTEGER NOT NULL DEFAULT 0 CHECK(status IN (0, 1, 2))
            \\)
            ,
        };
    };
    try migrate.migrateSchema(NewTables, t.allocator, conn);

    try conn.execNoArgs("INSERT INTO foo (id, status) VALUES (2, 2)");

    var rows = try conn.rows("SELECT id, status FROM foo WHERE id = 1", .{});
    defer rows.deinit();
    const r = rows.next().?;
    try t.expectEqual(@as(i64, 1), r.int(0));
    try t.expectEqual(@as(i64, 1), r.int(1));
}

const old_auth_schema =
    \\CREATE TABLE credentials (id INTEGER PRIMARY KEY, cred_id BLOB NOT NULL UNIQUE, public_key BLOB NOT NULL, created INTEGER NOT NULL DEFAULT (unixepoch()), last_seen INTEGER, name TEXT);
    \\CREATE TABLE auth_sessions (token_hash BLOB PRIMARY KEY NOT NULL, credential INTEGER NOT NULL REFERENCES credentials(id), created INTEGER NOT NULL, last_seen INTEGER NOT NULL);
    \\CREATE TABLE notes (id INTEGER PRIMARY KEY, credential INTEGER NOT NULL REFERENCES credentials(id), content TEXT NOT NULL);
    \\INSERT INTO credentials (id, cred_id, public_key) VALUES (1, X'01', X'02');
    \\INSERT INTO auth_sessions (token_hash, credential, created, last_seen) VALUES (X'00', 1, 0, 0);
    \\INSERT INTO notes (credential, content) VALUES (1, 'hi');
;

test "migrate replaces an app table renamed along with the auth tables" {
    const conn = openMemory();
    defer conn.close();
    conn.execNoArgs("PRAGMA foreign_keys = true") catch unreachable;
    try conn.execNoArgs(old_auth_schema);

    const NewTables = struct {
        pub const users = tables.users;
        pub const credentials = tables.credentials;
        pub const sessions = tables.sessions;
        pub const notes: tables.Table = .{ .schema =
            \\CREATE TABLE IF NOT EXISTS user_notes (id INTEGER PRIMARY KEY, user INTEGER NOT NULL REFERENCES auth_users(id), content TEXT NOT NULL)
        };
    };
    try migrate.migrateSchema(NewTables, t.allocator, conn);

    for ([_][]const u8{ "credentials", "auth_sessions", "notes" }) |name| try t.expect(!tableExists(conn, name));
    try t.expect(tableExists(conn, "user_notes"));
    const fk = (try conn.row("PRAGMA foreign_keys", .{})).?;
    defer fk.deinit();
    try t.expectEqual(1, fk.int(0));
}

test "migrate refuses to leave a kept table referencing a dropped one" {
    const conn = openMemory();
    defer conn.close();
    try conn.execNoArgs(old_auth_schema);

    // The app kept `notes` as it was, still referencing `credentials`.
    const NewTables = struct {
        pub const users = tables.users;
        pub const credentials = tables.credentials;
        pub const sessions = tables.sessions;
        pub const notes: tables.Table = .{ .schema =
            \\CREATE TABLE IF NOT EXISTS notes (id INTEGER PRIMARY KEY, credential INTEGER NOT NULL REFERENCES credentials(id), content TEXT NOT NULL)
        };
    };
    try t.expectError(error.DanglingForeignKey, migrate.migrateSchema(NewTables, t.allocator, conn));

    // Nothing changed, and foreign keys are still off as they were.
    for ([_][]const u8{ "credentials", "auth_sessions", "notes" }) |name| try t.expect(tableExists(conn, name));
    try t.expect(!tableExists(conn, "auth_users"));
    const fk = (try conn.row("PRAGMA foreign_keys", .{})).?;
    defer fk.deinit();
    try t.expectEqual(0, fk.int(0));
}

test "migrate leaves foreign keys off if they were off" {
    const conn = openMemory();
    defer conn.close();
    try conn.execNoArgs("CREATE TABLE old_stuff (id INTEGER PRIMARY KEY)");
    try migrate.migrateSchema(tables, t.allocator, conn);
    try t.expect(!tableExists(conn, "old_stuff"));
    const fk = (try conn.row("PRAGMA foreign_keys", .{})).?;
    defer fk.deinit();
    try t.expectEqual(0, fk.int(0));
}

test "migrate refuses to drop a parent that kept rows still reference" {
    const conn = openMemory();
    defer conn.close();
    conn.execNoArgs("PRAGMA foreign_keys = true") catch unreachable;
    try conn.execNoArgs(
        \\CREATE TABLE old_parent (id INTEGER PRIMARY KEY);
        \\CREATE TABLE a (id INTEGER PRIMARY KEY, parent INTEGER REFERENCES old_parent(id));
        \\CREATE TABLE b (id INTEGER PRIMARY KEY, parent INTEGER REFERENCES old_parent(id));
        \\INSERT INTO old_parent (id) VALUES (1);
        \\INSERT INTO a (parent) VALUES (1);
        \\INSERT INTO b (parent) VALUES (1);
    );

    // The rows would outlive their parent, so the drop is refused and
    // rolled back even though the declared tables no longer reference it:
    // clear them, or drop the keys a release before the parent.
    const NewTables = struct {
        pub const a: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS a (id INTEGER PRIMARY KEY, parent INTEGER)" };
        pub const b: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS b (id INTEGER PRIMARY KEY, parent INTEGER)" };
    };
    try t.expectError(error.DanglingForeignKey, migrate.migrateSchema(NewTables, t.allocator, conn));

    try t.expect(tableExists(conn, "old_parent"));
    const count = (try conn.row("SELECT (SELECT count(*) FROM a WHERE parent = 1) + (SELECT count(*) FROM b WHERE parent = 1)", .{})).?;
    defer count.deinit();
    try t.expectEqual(2, count.int(0));
}

test "migrate refuses to drop a parent kept rows reference, whatever their ON DELETE action" {
    const conn = openMemory();
    defer conn.close();
    conn.execNoArgs("PRAGMA foreign_keys = true") catch unreachable;
    try conn.execNoArgs(
        \\CREATE TABLE old_parent (id INTEGER PRIMARY KEY);
        \\CREATE TABLE new_parent (id INTEGER PRIMARY KEY);
        \\CREATE TABLE item (id INTEGER PRIMARY KEY, parent INTEGER REFERENCES old_parent(id) ON DELETE SET NULL);
        \\INSERT INTO old_parent (id) VALUES (7);
        \\INSERT INTO new_parent (id) VALUES (7);
        \\INSERT INTO item (id, parent) VALUES (1, 7);
    );
    // `item` moves to `new_parent`; its old 7 must not become new_parent's 7,
    // nor silently vanish.
    const NewTables = struct {
        pub const new_parent: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS new_parent (id INTEGER PRIMARY KEY)" };
        pub const item: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS item (id INTEGER PRIMARY KEY, parent INTEGER REFERENCES new_parent(id) ON DELETE SET NULL)" };
    };
    try t.expectError(error.DanglingForeignKey, migrate.migrateSchema(NewTables, t.allocator, conn));
    try t.expect(tableExists(conn, "old_parent"));

    // Once the rows let go of it, the parent goes.
    try conn.execNoArgs("UPDATE item SET parent = NULL");
    try migrate.migrateSchema(NewTables, t.allocator, conn);
    try t.expect(!tableExists(conn, "old_parent"));
}

test "migrate keeps declared keys into tables it doesn't manage" {
    const conn = openMemory();
    defer conn.close();
    conn.execNoArgs("PRAGMA foreign_keys = true") catch unreachable;
    try conn.execNoArgs(
        \\CREATE TABLE _litestream_seq (id INTEGER PRIMARY KEY);
        \\INSERT INTO _litestream_seq (id) VALUES (1);
    );
    const NewTables = struct {
        pub const ref: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS checkpoint_ref (id INTEGER PRIMARY KEY, seq INTEGER REFERENCES _litestream_seq(id))" };
    };
    try migrate.migrateSchema(NewTables, t.allocator, conn);
    try conn.execNoArgs("INSERT INTO checkpoint_ref (seq) VALUES (1)");
    try migrate.migrateSchema(NewTables, t.allocator, conn);
    try t.expect(tableExists(conn, "_litestream_seq"));
}

test "migrate rebuilds tables whose rows point into an already dropped table" {
    // As left by a run with foreign keys off that dropped `old_parent` and
    // then failed: rows of tables rebuilt later still point into it.
    const conn = openMemory();
    defer conn.close();
    try conn.execNoArgs(
        \\CREATE TABLE a (id INTEGER PRIMARY KEY, parent INTEGER REFERENCES old_parent(id));
        \\CREATE TABLE b (id INTEGER PRIMARY KEY, parent INTEGER REFERENCES old_parent(id));
        \\INSERT INTO a (id, parent) VALUES (1, 7);
        \\INSERT INTO b (id, parent) VALUES (1, 7);
    );
    const NewTables = struct {
        pub const a: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS a (id INTEGER PRIMARY KEY, parent INTEGER, x INTEGER NOT NULL DEFAULT 0)" };
        pub const b: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS b (id INTEGER PRIMARY KEY, parent INTEGER)" };
    };
    try migrate.migrateSchema(NewTables, t.allocator, conn);
    const fks = (try conn.row("SELECT (SELECT count(*) FROM pragma_foreign_key_list('a')) + (SELECT count(*) FROM pragma_foreign_key_list('b'))", .{})).?;
    defer fks.deinit();
    try t.expectEqual(0, fks.int(0));
}

test "migrate's rebuild name never matches a dropped table's" {
    const conn = openMemory();
    defer conn.close();
    // `b` still points into `a_X`, a table an earlier run dropped and the
    // name the rebuild of `a` would use by default. Renaming that onto `a`
    // would repoint `b`'s key at `a`, where 7 doesn't exist.
    try conn.execNoArgs(
        \\CREATE TABLE a (id INTEGER PRIMARY KEY);
        \\CREATE TABLE b (id INTEGER PRIMARY KEY, parent INTEGER REFERENCES a_X(id));
        \\INSERT INTO a (id) VALUES (1);
        \\INSERT INTO b (id, parent) VALUES (1, 7);
    );
    const NewTables = struct {
        pub const a: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS a (id INTEGER PRIMARY KEY, n INTEGER)" };
        pub const b: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS b (id INTEGER PRIMARY KEY, parent INTEGER)" };
    };
    try migrate.migrateSchema(NewTables, t.allocator, conn);
    try t.expect(tableExists(conn, "a") and tableExists(conn, "b"));
}

test "migrate refuses to drop a table an unmanaged one references" {
    const conn = openMemory();
    defer conn.close();
    conn.execNoArgs("PRAGMA foreign_keys = true") catch unreachable;
    try conn.execNoArgs(
        \\CREATE TABLE old_parent (id INTEGER PRIMARY KEY);
        \\CREATE TABLE _litestream_child (id INTEGER PRIMARY KEY, parent INTEGER REFERENCES old_parent(id));
        \\CREATE TABLE a (id INTEGER PRIMARY KEY);
        \\INSERT INTO old_parent (id) VALUES (7);
        \\INSERT INTO _litestream_child (id, parent) VALUES (1, 7);
    );
    // Nothing needs a rebuild, so no later check would see the dangling key.
    const NewTables = struct {
        pub const a: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS a (id INTEGER PRIMARY KEY)" };
    };
    try t.expectError(error.DanglingForeignKey, migrate.migrateSchema(NewTables, t.allocator, conn));
    try t.expect(tableExists(conn, "old_parent"));
}

test "migrate's rebuild name never matches one a view uses" {
    const conn = openMemory();
    defer conn.close();
    try conn.execNoArgs(
        \\CREATE TABLE a (id INTEGER PRIMARY KEY);
        \\CREATE INDEX a_X ON a (id);
        \\CREATE TABLE a_X_X (id INTEGER PRIMARY KEY);
        \\CREATE VIEW v AS SELECT id FROM A_X_X;
    );
    const NewTables = struct {
        pub const a: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS a (id INTEGER PRIMARY KEY, n INTEGER)" };
    };
    // The view names a dropped table, so the rebuild's rename fails rather
    // than quietly pointing the view at `a`.
    try t.expectError(error.MigrateFailed, migrate.migrateSchema(NewTables, t.allocator, conn));
    const view = (try conn.row("SELECT instr(lower(sql), 'a_x_x') > 0 FROM sqlite_schema WHERE name = 'v'", .{})).?;
    defer view.deinit();
    try t.expectEqual(1, view.int(0));
}

test "migrate refuses to drop a full-text index an unmanaged table references" {
    const conn = openMemory();
    defer conn.close();
    conn.execNoArgs("PRAGMA foreign_keys = true") catch unreachable;
    // Dropping `docs` drops its shadow table `docs_data` too.
    try conn.execNoArgs(
        \\CREATE VIRTUAL TABLE docs USING fts5(body);
        \\INSERT INTO docs (body) VALUES ('x');
        \\CREATE TABLE _litestream_child (id INTEGER PRIMARY KEY, data INTEGER REFERENCES docs_data(id));
        \\INSERT INTO _litestream_child (id, data) VALUES (1, 1);
    );
    const NewTables = struct {
        pub const a: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS a (id INTEGER PRIMARY KEY)" };
    };
    try t.expectError(error.DanglingForeignKey, migrate.migrateSchema(NewTables, t.allocator, conn));
    try t.expect(tableExists(conn, "docs") and tableExists(conn, "docs_data"));
}

test "migrate accepts a table named like a pragma function" {
    const conn = openMemory();
    defer conn.close();
    const NewTables = struct {
        pub const odd: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS pragma_foreign_key_list (id INTEGER PRIMARY KEY)" };
        pub const a: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS a (id INTEGER PRIMARY KEY, odd INTEGER REFERENCES pragma_foreign_key_list(id))" };
    };
    try migrate.migrateSchema(NewTables, t.allocator, conn);
    try t.expect(tableExists(conn, "pragma_foreign_key_list"));
}

test "migrate's rebuild name never matches a temporary table's" {
    const conn = openMemory();
    defer conn.close();
    try conn.execNoArgs(
        \\CREATE TABLE a (id INTEGER PRIMARY KEY);
        \\INSERT INTO a (id) VALUES (1);
        \\CREATE TEMP TABLE a_X (id INTEGER PRIMARY KEY, n INTEGER);
    );
    const NewTables = struct {
        pub const a: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS a (id INTEGER PRIMARY KEY, n INTEGER)" };
    };
    try migrate.migrateSchema(NewTables, t.allocator, conn);
    const count = (try conn.row("SELECT count(*) FROM main.a", .{})).?;
    defer count.deinit();
    try t.expectEqual(1, count.int(0));
}

test "migrate refuses to drop a table an empty unmanaged one references" {
    const conn = openMemory();
    defer conn.close();
    try conn.execNoArgs(
        \\CREATE TABLE old_parent (id INTEGER PRIMARY KEY);
        \\CREATE TABLE _litestream_child (id INTEGER PRIMARY KEY, parent INTEGER REFERENCES old_parent(id));
    );
    const NewTables = struct {
        pub const a: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS a (id INTEGER PRIMARY KEY)" };
    };
    try t.expectError(error.DanglingForeignKey, migrate.migrateSchema(NewTables, t.allocator, conn));
    try t.expect(tableExists(conn, "old_parent"));
}

test "migrate ignores an unmanaged reference to a table that never existed" {
    const conn = openMemory();
    defer conn.close();
    try conn.execNoArgs(
        \\CREATE TABLE old_stuff (id INTEGER PRIMARY KEY);
        \\CREATE TABLE _litestream_g (id INTEGER PRIMARY KEY, x INTEGER REFERENCES ghost(id));
        \\INSERT INTO _litestream_g (id, x) VALUES (1, 1);
    );
    const NewTables = struct {
        pub const a: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS a (id INTEGER PRIMARY KEY)" };
    };
    try migrate.migrateSchema(NewTables, t.allocator, conn);
    try t.expect(!tableExists(conn, "old_stuff"));
}

test "migrate drops a table while a kept key awaits its unique index" {
    const conn = openMemory();
    defer conn.close();
    conn.execNoArgs("PRAGMA foreign_keys = true") catch unreachable;
    // `c` references `p(code)`, unique only once the declared index exists.
    try conn.execNoArgs("CREATE TABLE old_stuff (id INTEGER PRIMARY KEY)");
    const NewTables = struct {
        pub const p: tables.Table = .{
            .schema = "CREATE TABLE IF NOT EXISTS p (id INTEGER PRIMARY KEY, code TEXT)",
            .indexes = &.{"CREATE UNIQUE INDEX IF NOT EXISTS p_code ON p (code)"},
        };
        pub const c: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS c (id INTEGER PRIMARY KEY, code TEXT REFERENCES p(code))" };
    };
    try migrate.migrateSchema(NewTables, t.allocator, conn);
    try t.expect(!tableExists(conn, "old_stuff"));
}

test "migrate accepts table names that need quoting and keys into full-text storage" {
    const conn = openMemory();
    defer conn.close();
    const NewTables = struct {
        pub const order: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS \"order item\" (id INTEGER PRIMARY KEY)" };
        pub const docs: tables.Table = .{ .schema = "CREATE VIRTUAL TABLE IF NOT EXISTS docs USING fts5(body)" };
        pub const refs: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS refs (id INTEGER PRIMARY KEY, block INTEGER REFERENCES docs_data(id))" };
    };
    try migrate.migrateSchema(NewTables, t.allocator, conn);
    try migrate.migrateSchema(NewTables, t.allocator, conn);
    try t.expect(tableExists(conn, "order item") and tableExists(conn, "refs"));
}

test "migrate keeps ON DELETE RESTRICT when dropping a parent" {
    const conn = openMemory();
    defer conn.close();
    conn.execNoArgs("PRAGMA foreign_keys = true") catch unreachable;
    try conn.execNoArgs(
        \\CREATE TABLE old_parent (id INTEGER PRIMARY KEY);
        \\CREATE TABLE item (id INTEGER PRIMARY KEY,
        \\  owner INTEGER REFERENCES old_parent(id) ON DELETE CASCADE,
        \\  guard INTEGER REFERENCES old_parent(id) ON DELETE RESTRICT);
        \\INSERT INTO old_parent (id) VALUES (7);
        \\INSERT INTO item (id, owner, guard) VALUES (1, 7, 7);
    );
    const NewTables = struct {
        pub const item: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS item (id INTEGER PRIMARY KEY, owner INTEGER, guard INTEGER)" };
    };
    // Refused before any drop, so the cascade on `owner` can't delete it.
    try t.expectError(error.DanglingForeignKey, migrate.migrateSchema(NewTables, t.allocator, conn));
    const count = (try conn.row("SELECT count(*) FROM item", .{})).?;
    defer count.deinit();
    try t.expectEqual(1, count.int(0));
}

test "migrate's rebuild name never matches one the new definition uses" {
    const conn = openMemory();
    defer conn.close();
    // `item_x` makes `item_X` taken, so the default next pick would be the
    // table the new definition references.
    try conn.execNoArgs(
        \\CREATE TABLE item (id INTEGER PRIMARY KEY, parent INTEGER, item_x INTEGER);
        \\INSERT INTO item (id) VALUES (7);
    );
    const NewTables = struct {
        pub const item: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS item (id INTEGER PRIMARY KEY, parent INTEGER REFERENCES item_X_X(id), item_x INTEGER)" };
    };
    try migrate.migrateSchema(NewTables, t.allocator, conn);
    const target = (try conn.row("SELECT \"table\" FROM pragma_foreign_key_list('item')", .{})).?;
    defer target.deinit();
    try t.expectEqualStrings("item_X_X", target.text(0));
}

test "migrate refuses a declared key into a dropped full-text index's storage" {
    const conn = openMemory();
    defer conn.close();
    try conn.execNoArgs(
        \\CREATE VIRTUAL TABLE docs USING fts5(body);
        \\CREATE TABLE item (id INTEGER PRIMARY KEY, ref INTEGER);
    );
    const NewTables = struct {
        pub const item: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS item (id INTEGER PRIMARY KEY, ref INTEGER REFERENCES docs_data(id))" };
    };
    try t.expectError(error.DanglingForeignKey, migrate.migrateSchema(NewTables, t.allocator, conn));
    try t.expect(tableExists(conn, "docs") and tableExists(conn, "docs_data"));
}

test "migrate sees keys a temporary table of the same name hides" {
    const conn = openMemory();
    defer conn.close();
    try conn.execNoArgs(
        \\CREATE TABLE old_parent (id INTEGER PRIMARY KEY);
        \\CREATE TABLE _litestream_child (id INTEGER PRIMARY KEY, ref INTEGER REFERENCES old_parent(id));
        \\INSERT INTO old_parent (id) VALUES (1);
        \\INSERT INTO _litestream_child (id, ref) VALUES (1, 1);
        \\CREATE TEMP TABLE _litestream_child (id INTEGER PRIMARY KEY);
    );
    try t.expectError(error.DanglingForeignKey, migrate.migrateSchema(struct {}, t.allocator, conn));
    try t.expect(tableExists(conn, "old_parent"));
}

test "migrate sees values a temporary table of the same name hides" {
    const conn = openMemory();
    defer conn.close();
    try conn.execNoArgs(
        \\CREATE TABLE old_parent (id INTEGER PRIMARY KEY);
        \\CREATE TABLE item (id INTEGER PRIMARY KEY, ref INTEGER REFERENCES old_parent(id));
        \\INSERT INTO old_parent (id) VALUES (1);
        \\INSERT INTO item (id, ref) VALUES (1, 1);
        \\CREATE TEMP TABLE item (id INTEGER PRIMARY KEY, ref INTEGER);
        \\INSERT INTO temp.item (id, ref) VALUES (1, NULL);
    );
    const NewTables = struct {
        pub const item: tables.Table = .{ .schema = "CREATE TABLE IF NOT EXISTS item (id INTEGER PRIMARY KEY, ref INTEGER)" };
    };
    try t.expectError(error.DanglingForeignKey, migrate.migrateSchema(NewTables, t.allocator, conn));
    try t.expect(tableExists(conn, "old_parent"));
}
