const std = @import("std");
const zqlite = @import("zqlite");

pub const migrate = @import("migrate.zig");

const log = std.log.scoped(.tables);

pub const Table = struct {
    schema: [:0]const u8,
    indexes: []const [:0]const u8 = &.{},
    triggers: []const [:0]const u8 = &.{},
};

/// Initialize tables from any module that has Table-typed declarations.
/// The module should re-export base tables (users, credentials, sessions) and
/// define its own app-specific tables.
pub fn initTables(comptime Tables: type, conn: zqlite.Conn) !void {
    try conn.execNoArgs("BEGIN IMMEDIATE");
    errdefer conn.rollback();

    inline for (comptime std.meta.declarations(Tables)) |decl_name| {
        const table = @field(Tables, decl_name);
        if (@TypeOf(table) != Table) continue;

        errdefer log.err("error creating table {s}", .{decl_name});

        try conn.execNoArgs(table.schema);

        for (table.indexes, 0..) |index, i| {
            errdefer log.err("error creating index #{}", .{i});
            conn.execNoArgs(index) catch return error.IndexCreationFailed;
        }

        for (table.triggers, 0..) |trigger, i| {
            errdefer log.err("error creating trigger #{}", .{i});
            conn.execNoArgs(trigger) catch return error.TriggerCreationFailed;
        }
    }

    try conn.commit();
}

/// Convenience init for the base tables only.
pub fn init(conn: zqlite.Conn) !void {
    return initTables(@This(), conn);
}

// -- Base table definitions --

/// One row per person. `handle` is the WebAuthn user handle: 64 random
/// bytes, stable for the user and opaque, so it reveals nothing about them.
pub const users: Table = .{
    .schema =
    \\CREATE TABLE IF NOT EXISTS auth_users (
    \\  id          INTEGER PRIMARY KEY,
    \\  handle      BLOB NOT NULL UNIQUE,
    \\  created     INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
    ,
};

/// A passkey, owned by one user. The table is `auth_credentials`, not
/// `credentials`, so the migrator drops the old table, whose rows had no
/// user and could not be copied over.
pub const credentials: Table = .{
    .schema =
    \\CREATE TABLE IF NOT EXISTS auth_credentials (
    \\  id          INTEGER PRIMARY KEY,
    \\  user        INTEGER NOT NULL REFERENCES auth_users(id),
    \\  cred_id     BLOB NOT NULL UNIQUE,
    \\  public_key  BLOB NOT NULL,
    \\  created     INTEGER NOT NULL DEFAULT (unixepoch()),
    \\  last_seen   INTEGER,
    \\  name        TEXT
    \\);
    ,
};

/// Keyed by the SHA-256 of the cookie's token, never the token itself.
/// `created` and `last_seen` are unix seconds; `Auth` rejects and sweeps
/// expired rows. The table is `auth_user_sessions`: the migrator drops the
/// old `auth_sessions`, whose rows named a credential id that the new
/// credentials table would hand to someone else.
pub const sessions: Table = .{
    .schema =
    \\CREATE TABLE IF NOT EXISTS auth_user_sessions (
    \\  token_hash  BLOB PRIMARY KEY NOT NULL,
    \\  user        INTEGER NOT NULL REFERENCES auth_users(id),
    \\  created     INTEGER NOT NULL,
    \\  last_seen   INTEGER NOT NULL
    \\);
    ,
};
