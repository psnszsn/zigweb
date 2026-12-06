pub const database = @import("database.zig");
pub const Query = @import("queries.zig").Query;
pub const tables = @import("database/tables.zig");
pub const migrate = @import("database/migrate.zig");
pub const Html = @import("Html.zig");
pub const Auth = @import("Auth.zig");
pub const server = @import("server.zig");
pub const Table = @import("Table.zig");
pub const query_parse = @import("query_parse.zig");
pub const date_range = @import("date_range.zig");
pub const zqlite = @import("zqlite");
pub const cbor = @import("cbor");

// Pull each file's `test` blocks into `zig build test` — a plain
// re-export above isn't enough for the test runner to discover them.
test {
    _ = database.debug_checks;
    _ = database.Conn;
    _ = Auth;
    _ = Html;
    _ = server;
    _ = Table;
    _ = query_parse;
    _ = date_range;
}
