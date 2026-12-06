//! The library's own statements, prepared on every pool connection
//! alongside the app's.
const zqlite = @import("zqlite");
const database = @import("database.zig");

pub const Query = enum {
    insert_user,
    select_user_by_handle,
    select_user_handle,
    insert_credential,
    select_credential,
    insert_session,
    delete_session,
    select_session,
    touch_session,
    delete_expired_sessions,

    pub fn spec(comptime q: Query) database.Spec {
        return switch (q) {
            .insert_user => .{
                .sql = "INSERT INTO auth_users (handle) VALUES (?)",
                .kind = .exec,
                .args = struct { zqlite.Blob },
            },
            .select_user_by_handle => .{
                .sql = "SELECT id FROM auth_users WHERE handle = ?",
                .kind = .row,
                .cols = struct { id: i64 },
                .args = struct { zqlite.Blob },
            },
            // A handle stored as anything but a blob would not match itself
            // when bound back as one, so it reads as missing (corrupt).
            .select_user_handle => .{
                .sql = "SELECT handle FROM auth_users WHERE id = ? AND typeof(handle) = 'blob'",
                .kind = .row,
                .cols = struct { handle: []const u8 },
                .args = struct { i64 },
            },
            .insert_credential => .{
                .sql = "INSERT INTO auth_credentials (user, cred_id, public_key) VALUES (?, ?, ?)",
                .kind = .exec,
                .args = struct { i64, zqlite.Blob, zqlite.Blob },
            },
            .select_credential => .{
                .sql = "SELECT user, public_key FROM auth_credentials WHERE cred_id = ?",
                .kind = .row,
                .cols = struct { user: i64, public_key: []const u8 },
                .args = struct { zqlite.Blob },
            },
            .insert_session => .{
                .sql = "INSERT INTO auth_user_sessions (token_hash, user, created, last_seen) VALUES (:hash, :user, :now, :now)",
                .kind = .exec,
                .args = struct { hash: zqlite.Blob, user: i64, now: i64 },
            },
            .delete_session => .{
                .sql = "DELETE FROM auth_user_sessions WHERE token_hash = ?",
                .kind = .exec,
                .args = struct { zqlite.Blob },
            },
            .select_session => .{
                .sql = "SELECT user, created, last_seen FROM auth_user_sessions WHERE token_hash = ?",
                .kind = .row,
                .cols = struct { user: i64, created: i64, last_seen: i64 },
                .args = struct { zqlite.Blob },
            },
            // The `last_seen` guard keeps a concurrent request that read the
            // same row from writing a second time, or moving `last_seen` back.
            .touch_session => .{
                .sql = "UPDATE auth_user_sessions SET last_seen = :now WHERE token_hash = :hash AND last_seen <= :touch_cutoff",
                .kind = .exec,
                .args = struct { now: i64, hash: zqlite.Blob, touch_cutoff: i64 },
            },
            .delete_expired_sessions => .{
                .sql = "DELETE FROM auth_user_sessions WHERE last_seen <= :idle_cutoff OR created <= :age_cutoff",
                .kind = .exec,
                .args = struct { idle_cutoff: i64, age_cutoff: i64 },
            },
        };
    }

    pub fn run(comptime q: Query, conn: *database.Conn, args: database.Args(spec(q))) database.Result(spec(q)) {
        return conn.run(Query, q, args);
    }
};
