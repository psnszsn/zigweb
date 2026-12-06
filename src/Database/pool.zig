//! A fixed set of connections to one database, each with its own prepared
//! statements, so concurrent handlers never share a connection or a
//! statement. Acquire a slot per request and release it when done:
//!
//!     const slot = try pool.acquire(io);
//!     defer pool.release(io, slot);
//!     try slot.qs.app.insert_note.run(@src(), slot.db, .{ ... });
//!
//! `acquire` waits while every connection is in use. A slot held across
//! client I/O (reading the body, writing the response) is unavailable for
//! that long, so `size` stalled clients block every database route until
//! their connections time out: give each connection a deadline with
//! `server.Watchdog`.
const std = @import("std");
const Io = std.Io;
const zqlite = @import("zqlite");
const Database = @import("../Database.zig");

/// `Tables` is migrated on the first connection, as `Database.init` does.
/// `Statements` is a struct whose fields are Queries types (structs of
/// `Database.Query`), e.g. `struct { app: Queries, auth: zigweb.Auth.Queries }`;
/// every connection gets its own instance.
pub fn Pool(comptime Tables: type, comptime Statements: type) type {
    return struct {
        const Self = @This();

        slots: []Slot,
        /// `free[0..available]` are the slots not acquired.
        free: []*Slot,
        available: usize,
        mutex: Io.Mutex = .init,
        cond: Io.Condition = .init,
        gpa: std.mem.Allocator,

        pub const Slot = struct {
            db: Database,
            qs: Statements,
        };

        pub const Config = struct {
            /// Connections opened up front: the most requests that can use
            /// the database at once.
            size: usize,
            path: [:0]const u8,
            gpa: std.mem.Allocator,
        };

        pub const InitError = error{
            InvalidPoolSize,
            /// `:memory:` and `""` open a separate database per connection.
            PrivateDatabase,
        };

        pub fn init(cfg: Config) !*Self {
            if (cfg.size == 0) return error.InvalidPoolSize;
            // SQLite reads the path up to the first NUL.
            const sqlite_path = std.mem.sliceTo(cfg.path, 0);
            const private = sqlite_path.len == 0 or std.mem.eql(u8, sqlite_path, ":memory:");
            if (private and cfg.size > 1) return error.PrivateDatabase;

            const slots = try cfg.gpa.alloc(Slot, cfg.size);
            errdefer cfg.gpa.free(slots);
            const free = try cfg.gpa.alloc(*Slot, cfg.size);
            errdefer cfg.gpa.free(free);

            var opened: usize = 0;
            errdefer for (slots[0..opened]) |*slot| close(slot);
            for (slots, free, 0..) |*slot, *f, i| {
                const conn = try zqlite.open(cfg.path, Database.open_flags);
                errdefer conn.close();
                try Database.configure(conn);
                if (i == 0) try Database.tables.migrate.migrateSchema(Tables, cfg.gpa, conn);
                const db: Database = .{ .conn = conn };
                slot.* = .{ .db = db, .qs = initStatements(db) };
                f.* = slot;
                opened += 1;
            }

            const self = try cfg.gpa.create(Self);
            self.* = .{ .slots = slots, .free = free, .available = cfg.size, .gpa = cfg.gpa };
            return self;
        }

        /// Every slot must have been released and no task may still be in
        /// `acquire`: cancel or join request tasks first.
        pub fn deinit(self: *Self) void {
            std.debug.assert(self.available == self.slots.len);
            for (self.slots) |*slot| close(slot);
            self.gpa.free(self.free);
            self.gpa.free(self.slots);
            self.gpa.destroy(self);
        }

        pub fn acquire(self: *Self, io: Io) Io.Cancelable!*Slot {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);
            while (self.available == 0) try self.cond.wait(io, &self.mutex);
            self.available -= 1;
            return self.free[self.available];
        }

        /// In Debug builds, panics if the slot is still inside a transaction
        /// or has a cursor open (the next request would inherit it), or was
        /// already released.
        pub fn release(self: *Self, io: Io, slot: *Slot) void {
            Database.debug_checks.assertIdle(slot.db.conn);
            self.mutex.lockUncancelable(io);
            if (std.debug.runtime_safety) {
                for (self.free[0..self.available]) |f| std.debug.assert(f != slot); // released twice
            }
            self.free[self.available] = slot;
            self.available += 1;
            self.mutex.unlock(io);
            self.cond.signal(io);
        }

        fn initStatements(db: Database) Statements {
            var qs: Statements = undefined;
            const info = @typeInfo(Statements).@"struct";
            inline for (info.field_names, info.field_types) |name, Queries| {
                @field(qs, name) = db.initQueries(Queries);
            }
            return qs;
        }

        /// Statements are finalized first: SQLite won't close a connection
        /// that still has prepared statements.
        fn close(slot: *Slot) void {
            const info = @typeInfo(Statements).@"struct";
            inline for (info.field_names, info.field_types) |name, Queries| {
                slot.db.deinitQueries(Queries, &@field(slot.qs, name));
            }
            slot.db.close();
        }
    };
}
