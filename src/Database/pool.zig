//! A fixed set of connections to one database, each with its own prepared
//! statements, so concurrent handlers never share a connection or a
//! statement. Acquire a slot per request and release it when done:
//!
//!     const slot = try pool.acquire(io);
//!     defer pool.release(io, slot);
//!     try slot.qs.app.insert_note.run(@src(), slot.db, .{ ... });
//!
//! `acquire` waits while every connection is in use.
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

        zq: *zqlite.Pool,
        slots: []Slot,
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

        pub fn init(cfg: Config) !*Self {
            // Read by `onFirstConnection`, which runs before `init` returns.
            var gpa = cfg.gpa;
            const zq = try zqlite.Pool.init(cfg.gpa, .{
                .size = cfg.size,
                .path = cfg.path.ptr,
                .flags = Database.open_flags,
                .on_first_connection = &onFirstConnection,
                .on_first_connection_context = &gpa,
                .on_connection = &onConnection,
            });
            errdefer zq.deinit();

            const slots = try cfg.gpa.alloc(Slot, cfg.size);
            errdefer cfg.gpa.free(slots);
            for (zq.conns, slots) |conn, *slot| {
                const db: Database = .{ .conn = conn };
                slot.* = .{ .db = db, .qs = initStatements(db) };
            }
            errdefer for (slots) |*slot| deinitStatements(slot);

            const self = try cfg.gpa.create(Self);
            self.* = .{ .zq = zq, .slots = slots, .gpa = cfg.gpa };
            return self;
        }

        /// Every slot must have been released.
        pub fn deinit(self: *Self) void {
            for (self.slots) |*slot| deinitStatements(slot);
            self.gpa.free(self.slots);
            self.zq.deinit();
            self.gpa.destroy(self);
        }

        pub fn acquire(self: *Self, io: Io) Io.Cancelable!*Slot {
            const conn = try self.zq.acquire(io);
            // zqlite hands connections back in any order; find this one's
            // statements. The pool is small, so a scan is cheap.
            for (self.slots) |*slot| {
                if (slot.db.conn.conn == conn.conn) return slot;
            }
            unreachable;
        }

        /// In Debug builds, panics if the slot is still inside a transaction
        /// or has a cursor open: the next request would inherit it.
        pub fn release(self: *Self, io: Io, slot: *Slot) void {
            Database.debug_checks.assertIdle(slot.db.conn);
            self.zq.release(io, slot.db.conn);
        }

        fn initStatements(db: Database) Statements {
            var qs: Statements = undefined;
            const info = @typeInfo(Statements).@"struct";
            inline for (info.field_names, info.field_types) |name, Queries| {
                @field(qs, name) = db.initQueries(Queries);
            }
            return qs;
        }

        fn deinitStatements(slot: *Slot) void {
            const info = @typeInfo(Statements).@"struct";
            inline for (info.field_names, info.field_types) |name, Queries| {
                slot.db.deinitQueries(Queries, &@field(slot.qs, name));
            }
        }

        fn onConnection(conn: zqlite.Conn, _: ?*anyopaque) anyerror!void {
            try Database.configure(conn);
        }

        // zqlite runs this before `onConnection` on the first connection.
        fn onFirstConnection(conn: zqlite.Conn, context: ?*anyopaque) anyerror!void {
            const gpa: *const std.mem.Allocator = @ptrCast(@alignCast(context.?));
            try Database.configure(conn);
            try Database.tables.migrate.migrateSchema(Tables, gpa.*, conn);
        }
    };
}
