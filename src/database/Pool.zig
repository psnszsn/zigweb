//! A fixed set of connections to one database, each with its own prepared
//! statements, so concurrent handlers never share a connection or a
//! statement. Acquire a connection around a stretch of database work, after
//! reading the request body:
//!
//!     const note = try readBody(request);
//!     {
//!         const conn = try pool.acquire(io);
//!         defer pool.release(io, conn);
//!         try Query.run(.insert_note, conn, .{ ... });
//!     }
//!     try respond(...);
//!
//! `acquire` waits while every connection is in use, so a connection held
//! while waiting on a slow client lets `size` such clients stall every
//! database route. Rows stream to the client while the connection is held;
//! its write buffer and the kernel's send buffer absorb them, so only a
//! large response to a client that stops reading keeps it waiting.
const Pool = @This();
const std = @import("std");
const Io = std.Io;
const zqlite = @import("zqlite");
const database = @import("../database.zig");
const Conn = database.Conn;

conns: []Conn,
/// `free[0..available]` are the connections not acquired.
free: []*Conn,
available: usize,
mutex: Io.Mutex = .init,
cond: Io.Condition = .init,
gpa: std.mem.Allocator,

pub const Config = struct {
    /// Connections opened up front: the most requests that can use the
    /// database at once.
    size: usize,
    path: [:0]const u8,
    gpa: std.mem.Allocator,
};

pub const InitError = error{
    InvalidPoolSize,
    /// `:memory:` and `""` open a separate database per connection.
    PrivateDatabase,
};

/// Opens `cfg.size` connections and migrates `Tables` on the first. Each
/// connection prepares every `zigweb.Query` statement and every statement
/// of `Q`, the app's query enum (see `database`); an app without queries
/// passes `enum {}`. The library's statements read its tables, so `Tables`
/// must re-export `zigweb.tables.users`, `credentials` and `sessions`.
pub fn init(comptime Tables: type, comptime Q: type, cfg: Config) !*Pool {
    if (cfg.size == 0) return error.InvalidPoolSize;
    // SQLite reads the path up to the first NUL.
    const sqlite_path = std.mem.sliceTo(cfg.path, 0);
    const private = sqlite_path.len == 0 or std.mem.eql(u8, sqlite_path, ":memory:");
    if (private and cfg.size > 1) return error.PrivateDatabase;

    const conns = try cfg.gpa.alloc(Conn, cfg.size);
    errdefer cfg.gpa.free(conns);
    const free = try cfg.gpa.alloc(*Conn, cfg.size);
    errdefer cfg.gpa.free(free);

    var opened: usize = 0;
    errdefer for (conns[0..opened]) |*conn| conn.deinit(cfg.gpa);
    for (conns, free, 0..) |*conn, *f, i| {
        const raw = try zqlite.open(cfg.path, database.open_flags);
        errdefer raw.close();
        try database.configure(raw);
        if (i == 0) try database.tables.migrate.migrateSchema(Tables, cfg.gpa, raw);
        conn.* = try Conn.init(raw, Q, cfg.gpa);
        f.* = conn;
        opened += 1;
    }

    const self = try cfg.gpa.create(Pool);
    self.* = .{ .conns = conns, .free = free, .available = cfg.size, .gpa = cfg.gpa };
    return self;
}

/// Every connection must have been released and no task may still be in
/// `acquire`: cancel or join request tasks first.
pub fn deinit(self: *Pool) void {
    std.debug.assert(self.available == self.conns.len);
    for (self.conns) |*conn| conn.deinit(self.gpa);
    self.gpa.free(self.free);
    self.gpa.free(self.conns);
    self.gpa.destroy(self);
}

pub fn acquire(self: *Pool, io: Io) Io.Cancelable!*Conn {
    try self.mutex.lock(io);
    defer self.mutex.unlock(io);
    while (self.available == 0) try self.cond.wait(io, &self.mutex);
    self.available -= 1;
    return self.free[self.available];
}

/// In Debug builds, panics if the connection is still inside a transaction
/// or has a cursor open (the next request would inherit it), was already
/// released, or belongs to another pool.
pub fn release(self: *Pool, io: Io, conn: *Conn) void {
    if (std.debug.runtime_safety) {
        const index = (@intFromPtr(conn) -% @intFromPtr(self.conns.ptr)) / @sizeOf(Conn);
        std.debug.assert(index < self.conns.len and &self.conns[index] == conn); // another pool's
    }
    database.debug_checks.assertIdle(conn.raw);
    self.mutex.lockUncancelable(io);
    if (std.debug.runtime_safety) {
        for (self.free[0..self.available]) |f| std.debug.assert(f != conn); // released twice
    }
    self.free[self.available] = conn;
    self.available += 1;
    self.mutex.unlock(io);
    self.cond.signal(io);
}
