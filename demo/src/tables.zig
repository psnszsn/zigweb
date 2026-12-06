const zigweb = @import("zigweb");

pub const migrate = zigweb.tables.migrate;
pub const Table = zigweb.tables.Table;
pub const initTables = zigweb.tables.initTables;

// Re-export base tables
pub const users = zigweb.tables.users;
pub const credentials = zigweb.tables.credentials;
pub const sessions = zigweb.tables.sessions;

// App-specific tables

/// Notes belong to a user. Named `user_notes` since they were keyed by
/// credential: the migrator drops the old `notes` with the old auth tables,
/// as it can't fill in a new NOT NULL column for existing rows.
pub const notes: Table = .{
    .schema =
    \\CREATE TABLE IF NOT EXISTS user_notes (
    \\  id          INTEGER PRIMARY KEY,
    \\  user        INTEGER NOT NULL REFERENCES auth_users(id),
    \\  content     TEXT NOT NULL DEFAULT '',
    \\  status      TEXT NOT NULL DEFAULT 'open',
    \\  category    TEXT NOT NULL DEFAULT 'general',
    \\  created     INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
    ,
};
