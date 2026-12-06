const Auth = @This();
const std = @import("std");
const cbor = @import("cbor");
const zqlite = @import("zqlite");
const Io = std.Io;
const EcdsaP256Sha256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const base64url = std.base64.url_safe_no_pad;
const Database = @import("Database.zig");
const server = @import("server.zig");

const log = std.log.scoped(.auth);

/// How long a ceremony may take, from fetching the challenge to posting the
/// result. Also the challenge cookie's `Max-Age`.
const challenge_timeout_s = 5 * 60;
/// WebAuthn caps credential IDs at 1023 bytes. Registration and login share
/// the limit so every credential that registers can also log in.
const max_cred_id_len = 1023;
/// RFC 1035 limit on a domain name's length.
const max_cookie_domain_len = 253;
/// Fits the session cookie with every attribute and the longest domain.
const cookie_buf_len = 128 + max_cookie_domain_len;
/// A session's `last_seen` is written at most this often, so an active
/// session costs one write a day rather than one per request.
const last_seen_interval_s = std.time.s_per_day;

pub const Config = struct {
    app_name: []const u8,
    origin: []const u8,
    rp_id: []const u8,
    /// Treats every request as signed in as user 1, which must then exist
    /// in `auth_users`.
    debug_bypass: bool = false,
    secure_cookie: bool = true,
    /// When false, no new user can enroll: `handleRegisterChallenge` and
    /// `handleRegister` answer 403 unless the caller is signed in (or 401
    /// for `?add`, which always needs a session), and a signed-in caller can
    /// only add a passkey to their own account.
    /// Registration is open by default: anyone who can reach the endpoints
    /// gets an account and can log in.
    allow_registration: bool = true,
    /// When set, session cookies carry `Domain=<value>` so subdomains
    /// (e.g. a forward_auth-gated service) receive them too. Every matching
    /// subdomain then sees the session token. A session proves who is
    /// calling, not what they may do: with registration open, a gate that
    /// only checks for a session admits anyone who registers.
    cookie_domain: ?[]const u8 = null,
    /// A session unused for this long is rejected. `last_seen` lags use by
    /// up to a day, so a session can expire up to a day early. Must be
    /// longer than a day and at most `session_max_age`. Whole seconds count.
    session_idle_timeout: Io.Duration = .fromSeconds(30 * std.time.s_per_day),
    /// A session this old is rejected however recently it was used. Also the
    /// cookie's `Max-Age`, so at most `maxInt(u32)` seconds.
    session_max_age: Io.Duration = .fromSeconds(365 * std.time.s_per_day),
};

pub const InitError = error{ InvalidCookieDomain, InvalidSessionLifetime } || Io.RandomSecureError;

config: Config,
/// Keys the challenge MACs. Random per `init`, so a restart fails the
/// ceremonies in flight, and both requests of a ceremony must reach the same
/// `Auth`.
challenge_key: [HmacSha256.key_length]u8,

pub const Queries = struct {
    insert_user: Database.Query(
        "INSERT INTO auth_users (handle) VALUES (?)",
        .{ .kind = .exec, .args = struct { zqlite.Blob } },
    ),
    select_user_by_handle: Database.Query(
        "SELECT id FROM auth_users WHERE handle = ?",
        .{ .kind = .row, .cols = struct { id: i64 }, .args = struct { zqlite.Blob } },
    ),
    select_user_handle: Database.Query(
        // A handle stored as anything but a blob would not match itself
        // when bound back as one, so it reads as missing (corrupt).
        "SELECT handle FROM auth_users WHERE id = ? AND typeof(handle) = 'blob'",
        .{ .kind = .row, .cols = struct { handle: []const u8 }, .args = struct { i64 } },
    ),
    insert_credential: Database.Query(
        "INSERT INTO auth_credentials (user, cred_id, public_key) VALUES (?, ?, ?)",
        .{ .kind = .exec, .args = struct { i64, zqlite.Blob, zqlite.Blob } },
    ),
    select_credential: Database.Query(
        "SELECT user, public_key FROM auth_credentials WHERE cred_id = ?",
        .{ .kind = .row, .cols = struct { user: i64, public_key: []const u8 }, .args = struct { zqlite.Blob } },
    ),
    insert_session: Database.Query(
        "INSERT INTO auth_user_sessions (token_hash, user, created, last_seen) VALUES (:hash, :user, :now, :now)",
        .{ .kind = .exec, .args = struct { hash: zqlite.Blob, user: i64, now: i64 } },
    ),
    delete_session: Database.Query(
        "DELETE FROM auth_user_sessions WHERE token_hash = ?",
        .{ .kind = .exec, .args = struct { zqlite.Blob } },
    ),
    select_session: Database.Query(
        "SELECT user, created, last_seen FROM auth_user_sessions WHERE token_hash = ?",
        .{ .kind = .row, .cols = struct { user: i64, created: i64, last_seen: i64 }, .args = struct { zqlite.Blob } },
    ),
    /// The `last_seen` guard keeps a concurrent request that read the same
    /// row from writing a second time, or moving `last_seen` back.
    touch_session: Database.Query(
        "UPDATE auth_user_sessions SET last_seen = :now WHERE token_hash = :hash AND last_seen <= :touch_cutoff",
        .{ .kind = .exec, .args = struct { now: i64, hash: zqlite.Blob, touch_cutoff: i64 } },
    ),
    delete_expired_sessions: Database.Query(
        "DELETE FROM auth_user_sessions WHERE last_seen <= :idle_cutoff OR created <= :age_cutoff",
        .{ .kind = .exec, .args = struct { idle_cutoff: i64, age_cutoff: i64 } },
    ),
};

pub fn init(auth: *Auth, cfg: Config, io: Io) InitError!void {
    if (cfg.cookie_domain) |d| if (!validCookieDomain(d)) return error.InvalidCookieDomain;
    // Within a day `last_seen` may not move, so a shorter idle timeout would
    // expire sessions in use. Max-Age is a u32. Compared in whole seconds,
    // as the cutoffs are, but still i96: `toSeconds` can't narrow the largest
    // durations to i64.
    const idle = @divTrunc(cfg.session_idle_timeout.nanoseconds, std.time.ns_per_s);
    const age = @divTrunc(cfg.session_max_age.nanoseconds, std.time.ns_per_s);
    if (idle <= last_seen_interval_s or idle > age or age > std.math.maxInt(u32)) return error.InvalidSessionLifetime;
    var key: [HmacSha256.key_length]u8 = undefined;
    try io.randomSecure(&key);
    auth.* = .{ .config = cfg, .challenge_key = key };
}

/// Per-request context: the `Auth` instance and the app's database pool.
/// `field` names the pool's statements field that holds `Auth.Queries`.
/// Handlers take a slot only around their statements, never while reading
/// the request body or writing the response, so a slow client doesn't hold
/// a connection.
pub fn Ctx(comptime Pool: type, comptime field: std.meta.FieldEnum(@FieldType(Pool.Slot, "qs"))) type {
    return struct {
        const Self = @This();

        auth: *Auth,
        pool: *Pool,

        fn queries(slot: *Pool.Slot) *const Queries {
            return &@field(slot.qs, @tagName(field));
        }

        /// Creation options for a new passkey. A signed-in user's passkey
        /// joins their account; anyone else's creates a new user, if
        /// registration is open.
        pub fn handleRegisterChallenge(ctx: Self, request: *std.http.Server.Request, io: Io) !void {
            const auth = ctx.auth;
            if (!try server.checkExpect(request)) return;
            const token = parseSessionToken(request);
            // `?add` asks for the signed-in user's account only, so a page
            // whose session ended elsewhere doesn't create a new account.
            const add = hasQueryFlag(request.head.target, "add");

            const Account = union(enum) { new, existing: UserHandle, corrupt };
            const account: Account = blk: {
                if (token == null and !auth.config.debug_bypass) break :blk .new;
                const slot = try ctx.pool.acquire(io);
                defer ctx.pool.release(io, slot);
                const now = Io.Timestamp.now(io, .real).toSeconds();
                const user = auth.sessionUser(queries(slot), slot.db, token, now, true) orelse break :blk .new;
                const row = queries(slot).select_user_handle.run(@src(), slot.db, .{user}) orelse break :blk .corrupt;
                defer row.deinit();
                const handle = row.blobNoDupe(.handle);
                if (handle.len != user_handle_len) break :blk .corrupt;
                break :blk .{ .existing = handle[0..user_handle_len].* };
            };
            var handle: UserHandle = undefined;
            switch (account) {
                .existing => |h| handle = h,
                .corrupt => return fail(request, .internal_server_error, "Corrupted user"),
                .new => {
                    if (add) return fail(request, .unauthorized, "Not signed in");
                    if (!auth.config.allow_registration) return fail(request, .forbidden, "Registration closed");
                    io.randomSecure(&handle) catch |err| switch (err) {
                        error.Canceled => return error.Canceled,
                        error.EntropyUnavailable => return fail(request, .service_unavailable, "Entropy unavailable"),
                    };
                },
            }

            var cookie_buf: [challenge_cookie_buf_len]u8 = undefined;
            const issued = try auth.issueChallenge(request, io, .create, handle, &cookie_buf) orelse return;

            var challenge_b64_buf: [64]u8 = undefined;
            const challenge_b64 = base64url.Encoder.encode(&challenge_b64_buf, &issued.challenge);
            var handle_b64_buf: [base64url.Encoder.calcSize(user_handle_len)]u8 = undefined;
            const handle_b64 = base64url.Encoder.encode(&handle_b64_buf, &handle);

            var write_buf: [4096]u8 = undefined;
            var body_writer = try request.respondStreaming(&write_buf, .{
                .respond_options = .{
                    .keep_alive = server.keepAliveOverUnreadBody(request),
                    .extra_headers = &.{
                        .{ .name = "content-type", .value = "application/json" },
                        // Each response is a fresh challenge and its cookie.
                        .{ .name = "cache-control", .value = "no-store" },
                        .{ .name = "set-cookie", .value = issued.cookie },
                    },
                },
            });

            try body_writer.writer.print(
                \\{{"challenge":"{s}","rp":{{"name":{f},"id":{f}}},"pubKeyCredParams":[{{"type":"public-key","alg":-7}}],"authenticatorSelection":{{"userVerification":"preferred","residentKey":"preferred"}},"attestation":"none","user":{{"id":"{s}","name":"user","displayName":"User"}}}}
            , .{ challenge_b64, std.json.fmt(auth.config.app_name, .{}), std.json.fmt(auth.config.rp_id, .{}), handle_b64 });
            try body_writer.end();
        }

        /// Stores a new passkey for the user its challenge named: the
        /// signed-in user, or a new one if registration is open.
        pub fn handleRegister(ctx: Self, request: *std.http.Server.Request, io: Io) !void {
            const auth = ctx.auth;
            // `readJsonPost` checks again; this one makes a bad Expect a 417
            // even when registration is closed, as on the challenge GET.
            if (!try server.checkExpect(request)) return;
            // Read before the body, which invalidates header strings.
            const challenge_state = readChallengeState(request, .create);
            const token = parseSessionToken(request);
            // With registration closed, refuse anyone not signed in before
            // reading the body. The transaction below checks again.
            if (!auth.config.allow_registration) {
                const signed_in = blk: {
                    if (token == null and !auth.config.debug_bypass) break :blk false;
                    const slot = try ctx.pool.acquire(io);
                    defer ctx.pool.release(io, slot);
                    const now = Io.Timestamp.now(io, .real).toSeconds();
                    break :blk auth.sessionUser(queries(slot), slot.db, token, now, true) != null;
                };
                if (!signed_in) return fail(request, .forbidden, "Registration closed");
            }
            var read_buf: [4096]u8 = undefined;
            var body_buf: [4096]u8 = undefined;
            const body = try auth.readJsonPost(request, &read_buf, &body_buf) orelse return;

            const parsed = std.json.parseFromSlice(RegisterRequest, std.heap.smp_allocator, body, .{ .ignore_unknown_fields = true }) catch {
                return fail(request, .bad_request, "Invalid JSON");
            };
            defer parsed.deinit();
            const reg = parsed.value;

            // Decode clientDataJSON
            var client_data_raw: [1024]u8 = undefined;
            const client_data_len = base64url.Decoder.calcSizeForSlice(reg.clientDataJSON) catch {
                return fail(request, .bad_request, "Invalid base64");
            };
            if (client_data_len > client_data_raw.len) {
                return fail(request, .bad_request, "clientDataJSON too large");
            }
            base64url.Decoder.decode(&client_data_raw, reg.clientDataJSON) catch {
                return fail(request, .bad_request, "Invalid base64");
            };
            const client_data_json = client_data_raw[0..client_data_len];

            // Parse and verify clientDataJSON
            const client_data = std.json.parseFromSlice(ClientData, std.heap.smp_allocator, client_data_json, .{ .ignore_unknown_fields = true }) catch {
                return fail(request, .bad_request, "Invalid clientDataJSON");
            };
            defer client_data.deinit();

            if (!std.mem.eql(u8, client_data.value.type, "webauthn.create")) {
                return fail(request, .bad_request, "Wrong type");
            }
            if (!std.mem.eql(u8, client_data.value.origin, auth.config.origin)) {
                return fail(request, .bad_request, "Wrong origin");
            }

            // Verify challenge
            var challenge_raw: [32]u8 = undefined;
            const chal_len = base64url.Decoder.calcSizeForSlice(client_data.value.challenge) catch {
                return fail(request, .bad_request, "Invalid challenge base64");
            };
            if (chal_len != 32) {
                return fail(request, .bad_request, "Invalid challenge length");
            }
            base64url.Decoder.decode(&challenge_raw, client_data.value.challenge) catch {
                return fail(request, .bad_request, "Invalid challenge base64");
            };
            if (!auth.checkChallenge(.create, challenge_state, challenge_raw, Io.Timestamp.now(io, .real).toSeconds())) {
                return fail(request, .bad_request, "Unknown challenge");
            }

            // Decode attestationObject (CBOR)
            var att_raw: [2048]u8 = undefined;
            const att_len = base64url.Decoder.calcSizeForSlice(reg.attestationObject) catch {
                return fail(request, .bad_request, "Invalid attestation base64");
            };
            if (att_len > att_raw.len) {
                return fail(request, .bad_request, "attestationObject too large");
            }
            base64url.Decoder.decode(&att_raw, reg.attestationObject) catch {
                return fail(request, .bad_request, "Invalid attestation base64");
            };
            const att_bytes = att_raw[0..att_len];

            const auth_data_slice = parseAttestationObject(att_bytes) catch |err| switch (err) {
                error.InvalidAttestationObject => return fail(request, .bad_request, "Invalid attestation object"),
                error.UnsupportedAttestation => return fail(request, .bad_request, "Unsupported attestation format"),
            };

            // Parse authData: rpIdHash(32) + flags(1) + signCount(4) + aaguid(16) + credIdLen(2) + credId + coseKey
            if (auth_data_slice.len < 55) {
                return fail(request, .bad_request, "authData too short");
            }

            // Verify rpIdHash
            var expected_rp_hash: [32]u8 = undefined;
            Sha256.hash(auth.config.rp_id, &expected_rp_hash, .{});
            if (!std.mem.eql(u8, auth_data_slice[0..32], &expected_rp_hash)) {
                return fail(request, .bad_request, "rpIdHash mismatch");
            }

            // Verify flags: UP (bit 0) and AT (bit 6) must be set for registration
            const flags = auth_data_slice[32];
            if (flags & 0x41 != 0x41) {
                return fail(request, .bad_request, "Missing UP or AT flag");
            }

            // aaguid at offset 37..53, credIdLen at 53..55
            const cred_id_len = std.mem.readInt(u16, auth_data_slice[53..55], .big);
            const cred_data_start: usize = 55;
            const cred_data_end = cred_data_start + cred_id_len;

            if (cred_id_len == 0 or cred_id_len > max_cred_id_len) {
                return fail(request, .bad_request, "Invalid credential ID length");
            }
            if (auth_data_slice.len < cred_data_end) {
                return fail(request, .bad_request, "authData truncated");
            }

            const cred_id_bytes = auth_data_slice[cred_data_start..cred_data_end];
            const cose_key_bytes = auth_data_slice[cred_data_end..];

            // Parse COSE key to get public key
            const pub_key = parseCoseKey(cose_key_bytes) catch {
                return fail(request, .bad_request, "Invalid COSE key");
            };

            // Serialize public key to SEC1 uncompressed (65 bytes)
            const sec1 = pub_key.toUncompressedSec1();

            // checkChallenge passed, so the state is there.
            const handle = challenge_state.?[challenge_state_base_len..];
            const Stored = union(enum) { user: i64, closed, wrong_user, duplicate, failed };
            const stored: Stored = blk: {
                const slot = try ctx.pool.acquire(io);
                defer ctx.pool.release(io, slot);
                const qs = queries(slot);
                var tx = slot.db.begin() catch {
                    log.err("begin registration failed: {s}", .{slot.db.conn.lastError()});
                    break :blk .failed;
                };
                defer tx.end();
                // Inside the transaction, so a logout either commits first
                // or waits for this registration. Read-only: a failed touch
                // could end the transaction, leaving the inserts below to
                // autocommit.
                const now = Io.Timestamp.now(io, .real).toSeconds();
                const signed_in = auth.sessionUser(qs, slot.db, token, now, false);
                const existing: ?i64 = if (qs.select_user_by_handle.run(@src(), slot.db, .{zqlite.blob(handle)})) |row| id: {
                    defer row.deinit();
                    break :id row.get(.id);
                } else null;
                const user = if (existing) |id| user: {
                    // The handle names an account, so only its owner may add
                    // to it, even with a valid challenge for it.
                    if (signed_in != id) break :blk .wrong_user;
                    break :user id;
                } else user: {
                    if (!auth.config.allow_registration) break :blk .closed;
                    qs.insert_user.run(@src(), slot.db, .{zqlite.blob(handle)}) catch {
                        log.err("insert user failed: {s}", .{slot.db.conn.lastError()});
                        break :blk .failed;
                    };
                    break :user slot.db.conn.lastInsertedRowId();
                };
                qs.insert_credential.run(@src(), slot.db, .{
                    user,
                    zqlite.blob(cred_id_bytes),
                    zqlite.blob(&sec1),
                }) catch |err| {
                    if (err == error.ConstraintUnique) break :blk .duplicate;
                    log.err("insert credential failed: {s}", .{slot.db.conn.lastError()});
                    break :blk .failed;
                };
                tx.commit() catch {
                    log.err("commit registration failed: {s}", .{slot.db.conn.lastError()});
                    break :blk .failed;
                };
                break :blk .{ .user = user };
            };
            const user = switch (stored) {
                .user => |id| id,
                .closed => return fail(request, .forbidden, "Registration closed"),
                .wrong_user => return fail(request, .forbidden, "Not signed in as this user"),
                .duplicate => return fail(request, .conflict, "Credential already registered"),
                .failed => return fail(request, .internal_server_error, "Internal Server Error"),
            };

            log.info("Registered credential ({} bytes) for user {}", .{ cred_id_bytes.len, user });

            var cookie_buf: [challenge_cookie_buf_len]u8 = undefined;
            try request.respond("{\"ok\":true}", .{
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "application/json" },
                    .{ .name = "set-cookie", .value = auth.challengeCookie(&cookie_buf, .create, "", 0) },
                },
            });
        }

        pub fn handleLoginChallenge(ctx: Self, request: *std.http.Server.Request, io: Io) !void {
            const auth = ctx.auth;
            if (!try server.checkExpect(request)) return;
            var cookie_buf: [challenge_cookie_buf_len]u8 = undefined;
            const issued = try auth.issueChallenge(request, io, .get, {}, &cookie_buf) orelse return;

            var challenge_b64_buf: [64]u8 = undefined;
            const challenge_b64 = base64url.Encoder.encode(&challenge_b64_buf, &issued.challenge);

            var write_buf: [4096]u8 = undefined;
            var body_writer = try request.respondStreaming(&write_buf, .{
                .respond_options = .{
                    .keep_alive = server.keepAliveOverUnreadBody(request),
                    .extra_headers = &.{
                        .{ .name = "content-type", .value = "application/json" },
                        // Each response is a fresh challenge and its cookie.
                        .{ .name = "cache-control", .value = "no-store" },
                        .{ .name = "set-cookie", .value = issued.cookie },
                    },
                },
            });

            try body_writer.writer.print(
                \\{{"challenge":"{s}","rpId":{f},"userVerification":"preferred"}}
            , .{ challenge_b64, std.json.fmt(auth.config.rp_id, .{}) });
            try body_writer.end();
        }

        pub fn handleLogin(ctx: Self, request: *std.http.Server.Request, io: Io) !void {
            const auth = ctx.auth;
            // Read before the body, which invalidates header strings.
            const challenge_state = readChallengeState(request, .get);
            var read_buf: [4096]u8 = undefined;
            var body_buf: [4096]u8 = undefined;
            const body = try auth.readJsonPost(request, &read_buf, &body_buf) orelse return;

            const parsed = std.json.parseFromSlice(LoginRequest, std.heap.smp_allocator, body, .{ .ignore_unknown_fields = true }) catch {
                return fail(request, .bad_request, "Invalid JSON");
            };
            defer parsed.deinit();
            const login = parsed.value;

            // Decode clientDataJSON
            var client_data_raw: [1024]u8 = undefined;
            const client_data_len = base64url.Decoder.calcSizeForSlice(login.clientDataJSON) catch {
                return fail(request, .bad_request, "Invalid base64");
            };
            if (client_data_len > client_data_raw.len) {
                return fail(request, .bad_request, "clientDataJSON too large");
            }
            base64url.Decoder.decode(&client_data_raw, login.clientDataJSON) catch {
                return fail(request, .bad_request, "Invalid base64");
            };
            const client_data_json = client_data_raw[0..client_data_len];

            // Parse and verify clientDataJSON
            const client_data = std.json.parseFromSlice(ClientData, std.heap.smp_allocator, client_data_json, .{ .ignore_unknown_fields = true }) catch {
                return fail(request, .bad_request, "Invalid clientDataJSON");
            };
            defer client_data.deinit();

            if (!std.mem.eql(u8, client_data.value.type, "webauthn.get")) {
                return fail(request, .bad_request, "Wrong type");
            }
            if (!std.mem.eql(u8, client_data.value.origin, auth.config.origin)) {
                return fail(request, .bad_request, "Wrong origin");
            }

            // Verify challenge
            var challenge_raw: [32]u8 = undefined;
            const chal_len = base64url.Decoder.calcSizeForSlice(client_data.value.challenge) catch {
                return fail(request, .bad_request, "Invalid challenge base64");
            };
            if (chal_len != 32) {
                return fail(request, .bad_request, "Invalid challenge length");
            }
            base64url.Decoder.decode(&challenge_raw, client_data.value.challenge) catch {
                return fail(request, .bad_request, "Invalid challenge base64");
            };
            if (!auth.checkChallenge(.get, challenge_state, challenge_raw, Io.Timestamp.now(io, .real).toSeconds())) {
                return fail(request, .bad_request, "Unknown challenge");
            }

            // Decode credential ID
            var cred_id_raw: [max_cred_id_len]u8 = undefined;
            const cred_id_len = base64url.Decoder.calcSizeForSlice(login.id) catch {
                return fail(request, .bad_request, "Invalid credential ID base64");
            };
            if (cred_id_len > cred_id_raw.len) {
                return fail(request, .bad_request, "Credential ID too long");
            }
            base64url.Decoder.decode(&cred_id_raw, login.id) catch {
                return fail(request, .bad_request, "Invalid credential ID base64");
            };

            // Decode authenticatorData
            var auth_data_raw: [512]u8 = undefined;
            const auth_data_len = base64url.Decoder.calcSizeForSlice(login.authenticatorData) catch {
                return fail(request, .bad_request, "Invalid authenticatorData base64");
            };
            if (auth_data_len > auth_data_raw.len) {
                return fail(request, .bad_request, "authenticatorData too large");
            }
            base64url.Decoder.decode(&auth_data_raw, login.authenticatorData) catch {
                return fail(request, .bad_request, "Invalid authenticatorData base64");
            };
            const auth_data = auth_data_raw[0..auth_data_len];

            // Decode signature
            var sig_raw: [256]u8 = undefined;
            const sig_len = base64url.Decoder.calcSizeForSlice(login.signature) catch {
                return fail(request, .bad_request, "Invalid signature base64");
            };
            if (sig_len > sig_raw.len) {
                return fail(request, .bad_request, "Signature too large");
            }
            base64url.Decoder.decode(&sig_raw, login.signature) catch {
                return fail(request, .bad_request, "Invalid signature base64");
            };

            // Verify rpIdHash
            if (auth_data_len < 37) {
                return fail(request, .bad_request, "authenticatorData too short");
            }
            var expected_rp_hash: [32]u8 = undefined;
            Sha256.hash(auth.config.rp_id, &expected_rp_hash, .{});
            if (!std.mem.eql(u8, auth_data[0..32], &expected_rp_hash)) {
                return fail(request, .bad_request, "rpIdHash mismatch");
            }

            // Verify UP flag (bit 0) must be set for login
            if (auth_data[32] & 0x01 != 0x01) {
                return fail(request, .bad_request, "Missing UP flag");
            }

            // Verify signature: signed_data = authenticatorData ++ sha256(clientDataJSON)
            var client_data_hash: [32]u8 = undefined;
            Sha256.hash(client_data_json, &client_data_hash, .{});
            var signed_data: [544]u8 = undefined; // 512 (max auth_data) + 32 (hash)
            @memcpy(signed_data[0..auth_data_len], auth_data);
            @memcpy(signed_data[auth_data_len .. auth_data_len + 32], &client_data_hash);

            const sig = EcdsaP256Sha256.Signature.fromDer(sig_raw[0..sig_len]) catch {
                return fail(request, .bad_request, "Invalid signature format");
            };

            // Copied out so the connection goes back before the signature
            // check, and so no cursor is left open on it.
            var sec1: [65]u8 = undefined;
            const Found = union(enum) { missing, corrupt, user: i64 };
            const found: Found = blk: {
                const slot = try ctx.pool.acquire(io);
                defer ctx.pool.release(io, slot);
                const cred_row = queries(slot).select_credential.run(@src(), slot.db, .{
                    zqlite.blob(cred_id_raw[0..cred_id_len]),
                }) orelse break :blk .missing;
                defer cred_row.deinit();
                const sec1_blob = cred_row.textNoDupe(.public_key);
                if (sec1_blob.len != sec1.len) break :blk .corrupt;
                @memcpy(&sec1, sec1_blob);
                break :blk .{ .user = cred_row.get(.user) };
            };
            const user = switch (found) {
                .missing => return fail(request, .bad_request, "Unknown credential"),
                .corrupt => return fail(request, .internal_server_error, "Corrupted credential"),
                .user => |id| id,
            };

            const pub_key = EcdsaP256Sha256.PublicKey.fromSec1(&sec1) catch {
                return fail(request, .internal_server_error, "Corrupted credential key");
            };

            sig.verify(signed_data[0 .. auth_data_len + 32], pub_key) catch {
                return fail(request, .bad_request, "Signature verification failed");
            };

            var token: [16]u8 = undefined;
            io.randomSecure(&token) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.EntropyUnavailable => return fail(request, .service_unavailable, "Entropy unavailable"),
            };

            const session_ok = blk: {
                const slot = try ctx.pool.acquire(io);
                defer ctx.pool.release(io, slot);
                const now = Io.Timestamp.now(io, .real).toSeconds();
                auth.createSession(queries(slot), slot.db, token, user, now) catch {
                    log.err("create session failed: {s}", .{slot.db.conn.lastError()});
                    break :blk false;
                };
                break :blk true;
            };
            if (!session_ok) {
                return fail(request, .internal_server_error, "Internal Server Error");
            }

            const token_hex = std.fmt.bytesToHex(token, .lower);
            var cookie_buf: [cookie_buf_len]u8 = undefined;
            const cookie = auth.sessionCookie(&cookie_buf, &token_hex, auth.cookieMaxAge());

            log.info("Login successful, session created", .{});

            var challenge_cookie_buf: [challenge_cookie_buf_len]u8 = undefined;
            try request.respond("{\"ok\":true}", .{
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "application/json" },
                    .{ .name = "set-cookie", .value = cookie },
                    .{ .name = "set-cookie", .value = auth.challengeCookie(&challenge_cookie_buf, .get, "", 0) },
                },
            });
        }

        pub fn handleLogout(ctx: Self, request: *std.http.Server.Request, io: Io) !void {
            if (!try server.checkExpect(request)) return;
            if (!ctx.auth.sameOrigin(request)) return fail(request, .forbidden, "Cross-origin request");

            const token = parseSessionToken(request);
            if (token) |t| {
                const hash = hashToken(t);
                const deleted = blk: {
                    const slot = try ctx.pool.acquire(io);
                    defer ctx.pool.release(io, slot);
                    queries(slot).delete_session.run(@src(), slot.db, .{
                        zqlite.blob(&hash),
                    }) catch {
                        log.err("delete session failed: {s}", .{slot.db.conn.lastError()});
                        break :blk false;
                    };
                    break :blk true;
                };
                if (!deleted) return fail(request, .internal_server_error, "Internal Server Error");
            }

            // The clear repeats every attribute, Domain in particular, or a
            // domain-scoped session cookie survives logout.
            var cookie_buf: [cookie_buf_len]u8 = undefined;
            const cookie = ctx.auth.sessionCookie(&cookie_buf, "", 0);
            // Logout never reads its body.
            try request.respond("", .{
                .status = .see_other,
                .keep_alive = server.keepAliveOverUnreadBody(request),
                .extra_headers = &.{
                    .{ .name = "location", .value = "/" },
                    .{ .name = "set-cookie", .value = cookie },
                },
            });
        }

        /// The signed-in user's id, or null. This is authentication, not
        /// authorization: with registration open, anyone can become a user.
        pub fn getSession(ctx: Self, request: *std.http.Server.Request, io: Io) Io.Cancelable!?i64 {
            if (ctx.auth.config.debug_bypass) return 1;

            const token = parseSessionToken(request) orelse return null;

            const slot = try ctx.pool.acquire(io);
            defer ctx.pool.release(io, slot);
            // Read after the wait for a slot, which can cross an expiry.
            const now = Io.Timestamp.now(io, .real).toSeconds();
            return ctx.auth.findSession(queries(slot), slot.db, token, now, true);
        }
    };
}

fn hashToken(token: [16]u8) [Sha256.digest_length]u8 {
    var hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&token, &hash, .{});
    return hash;
}

fn cookieMaxAge(auth: *const Auth) u32 {
    return @intCast(auth.config.session_max_age.toSeconds()); // init checked the range
}

/// Sessions whose `last_seen` or `created` is at or before these unix
/// times have expired.
const Cutoffs = struct { idle: i64, age: i64 };

fn cutoffs(auth: *const Auth, now: i64) Cutoffs {
    return .{
        .idle = now - auth.config.session_idle_timeout.toSeconds(),
        .age = now - auth.config.session_max_age.toSeconds(),
    };
}

/// Stores a session for `token` at `now` (unix seconds), after deleting
/// every expired one. Sessions are only created here, so the table holds
/// the live sessions plus those that expired since the last login.
fn createSession(auth: *const Auth, qs: *const Queries, db: Database, token: [16]u8, user: i64, now: i64) !void {
    const cut = auth.cutoffs(now);
    try qs.delete_expired_sessions.run(@src(), db, .{ .idle_cutoff = cut.idle, .age_cutoff = cut.age });
    const hash = hashToken(token);
    try qs.insert_session.run(@src(), db, .{ .hash = zqlite.blob(&hash), .user = user, .now = now });
}

/// The user of `token`'s session if it hasn't expired at `now` (unix
/// seconds). Moves `last_seen` to `now` once it is a day old.
/// The user of `token`'s live session. With `touch`, a stale `last_seen` is
/// moved to `now`; without, nothing is written.
fn findSession(auth: *const Auth, qs: *const Queries, db: Database, token: [16]u8, now: i64, touch: bool) ?i64 {
    const hash = hashToken(token);
    // The row is reset before the write below, so no read snapshot is open.
    const user, const created, const last_seen = blk: {
        const row = qs.select_session.run(@src(), db, .{zqlite.blob(&hash)}) orelse return null;
        defer row.deinit();
        break :blk .{ row.get(.user), row.get(.created), row.get(.last_seen) };
    };
    const cut = auth.cutoffs(now);
    if (last_seen <= cut.idle or created <= cut.age) return null;
    if (touch and now - last_seen >= last_seen_interval_s) {
        // The session is valid either way; a missed write only means the
        // idle timeout counts from the previous one.
        qs.touch_session.run(@src(), db, .{
            .now = now,
            .hash = zqlite.blob(&hash),
            .touch_cutoff = now - last_seen_interval_s,
        }) catch {
            log.err("touch session failed: {s}", .{db.conn.lastError()});
        };
    }
    return user;
}

/// The signed-in user: `token`'s live session, or user 1 under `debug_bypass`.
fn sessionUser(auth: *const Auth, qs: *const Queries, db: Database, token: ?[16]u8, now: i64, touch: bool) ?i64 {
    if (auth.config.debug_bypass) return 1;
    return auth.findSession(qs, db, token orelse return null, now, touch);
}

/// Whether the query string of `target` holds `flag`, bare or with a value.
fn hasQueryFlag(target: []const u8, flag: []const u8) bool {
    const query = (std.mem.indexOfScalar(u8, target, '?') orelse return false) + 1;
    var params = std.mem.splitScalar(u8, target[query..], '&');
    while (params.next()) |param| {
        const name = param[0 .. std.mem.indexOfScalar(u8, param, '=') orelse param.len];
        if (std.mem.eql(u8, name, flag)) return true;
    }
    return false;
}

/// Error responses close the connection. The request body may be unread, and
/// draining an arbitrarily large one just to reuse the connection isn't worth it.
fn fail(request: *std.http.Server.Request, status: std.http.Status, msg: []const u8) !void {
    try server.respondAndClose(request, status, msg);
}

/// The two ceremonies, each with its own challenge cookie so a login doesn't
/// cancel a registration. Two of the same kind in one browser do: the second
/// challenge's cookie replaces the first.
const Ceremony = enum {
    create,
    get,

    fn cookieName(ceremony: Ceremony) []const u8 {
        return switch (ceremony) {
            .create => "webauthn_create",
            .get => "webauthn_get",
        };
    }
};

/// The WebAuthn user handle: 64 random bytes, as the spec recommends.
const user_handle_len = 64;
const UserHandle = [user_handle_len]u8;

/// A challenge cookie's content: a random nonce, the expiry in unix seconds
/// (big-endian), and for registration the user handle the passkey will
/// carry. The challenge is the HMAC of the ceremony and this state, so the
/// server stores nothing and only its own challenges verify.
fn ChallengeState(comptime ceremony: Ceremony) type {
    return [challenge_state_base_len + @sizeOf(Extra(ceremony))]u8;
}
const challenge_state_base_len = 24;
/// What a ceremony's state carries past the nonce and expiry.
fn Extra(comptime ceremony: Ceremony) type {
    return switch (ceremony) {
        .create => UserHandle,
        .get => void,
    };
}
fn challengeStateB64Len(comptime ceremony: Ceremony) usize {
    return base64url.Encoder.calcSize(@sizeOf(ChallengeState(ceremony)));
}
/// Fits `webauthn_create=<state>` with every attribute.
const challenge_cookie_buf_len = 256;

const IssuedChallenge = struct {
    challenge: [HmacSha256.mac_length]u8,
    /// The `Set-Cookie` value, in the caller's buffer.
    cookie: []const u8,
};

/// Generates a challenge for `ceremony` and the cookie that binds it to this
/// browser. Returns null after responding with an error.
fn issueChallenge(auth: *const Auth, request: *std.http.Server.Request, io: Io, comptime ceremony: Ceremony, extra: Extra(ceremony), cookie_buf: *[challenge_cookie_buf_len]u8) !?IssuedChallenge {
    var state: ChallengeState(ceremony) = undefined;
    io.randomSecure(state[0..16]) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.EntropyUnavailable => {
            try fail(request, .service_unavailable, "Entropy unavailable");
            return null;
        },
    };
    const now = Io.Timestamp.now(io, .real).toSeconds();
    std.mem.writeInt(i64, state[16..24], now + challenge_timeout_s, .big);
    state[challenge_state_base_len..].* = std.mem.toBytes(extra);

    var state_b64: [challengeStateB64Len(ceremony)]u8 = undefined;
    _ = base64url.Encoder.encode(&state_b64, &state);
    return .{
        .challenge = auth.challengeMac(ceremony, &state),
        .cookie = auth.challengeCookie(cookie_buf, ceremony, &state_b64, challenge_timeout_s),
    };
}

fn challengeMac(auth: *const Auth, comptime ceremony: Ceremony, state: *const ChallengeState(ceremony)) [HmacSha256.mac_length]u8 {
    var mac: [HmacSha256.mac_length]u8 = undefined;
    var hmac = HmacSha256.init(&auth.challenge_key);
    hmac.update(ceremony.cookieName());
    hmac.update(state);
    hmac.final(&mac);
    return mac;
}

/// `value` is the encoded state, or empty with `max_age` 0 to clear the
/// cookie once its ceremony succeeds.
fn challengeCookie(auth: *const Auth, buf: *[challenge_cookie_buf_len]u8, ceremony: Ceremony, value: []const u8, max_age: u32) []const u8 {
    const secure: []const u8 = if (auth.config.secure_cookie) "; Secure" else "";
    return std.fmt.bufPrint(buf, "{s}={s}; HttpOnly; SameSite=Strict; Path=/; Max-Age={d}{s}", .{ ceremony.cookieName(), value, max_age, secure }) catch unreachable;
}

/// The state in `ceremony`'s challenge cookie, if it is well-formed.
fn readChallengeState(request: *std.http.Server.Request, comptime ceremony: Ceremony) ?ChallengeState(ceremony) {
    const value = findCookie(request, ceremony.cookieName()) orelse return null;
    if (value.len != challengeStateB64Len(ceremony)) return null;
    var state: ChallengeState(ceremony) = undefined;
    base64url.Decoder.decode(&state, value) catch return null;
    return state;
}

/// Whether `challenge` is the one issued for `ceremony` with `state`, and
/// hasn't expired at `now` (unix seconds). A challenge stays valid until it
/// expires: nothing records that it was used, but success clears the cookie.
fn checkChallenge(auth: *const Auth, comptime ceremony: Ceremony, state: ?ChallengeState(ceremony), challenge: [HmacSha256.mac_length]u8, now: i64) bool {
    const st = state orelse return false;
    const expected = auth.challengeMac(ceremony, &st);
    if (!std.crypto.timing_safe.eql([HmacSha256.mac_length]u8, expected, challenge)) return false;
    return now < std.mem.readInt(i64, st[16..24], .big);
}

/// Browsers send `Origin` on every POST, so a missing or foreign one means
/// the request didn't come from the app's own pages (login CSRF).
fn sameOrigin(auth: *const Auth, request: *std.http.Server.Request) bool {
    const origin = headerValue(request, "origin") orelse return false;
    return std.mem.eql(u8, origin, auth.config.origin);
}

fn headerValue(request: *std.http.Server.Request, name: []const u8) ?[]const u8 {
    var iter = request.iterateHeaders();
    while (iter.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

fn isJsonContentType(value: []const u8) bool {
    const media_type = std.mem.trim(u8, value[0 .. std.mem.indexOfScalar(u8, value, ';') orelse value.len], " \t");
    return std.ascii.eqlIgnoreCase(media_type, "application/json");
}

/// Checks a ceremony POST (same origin, JSON body) and reads its body.
/// Returns null after responding with an error.
fn readJsonPost(auth: *const Auth, request: *std.http.Server.Request, read_buf: []u8, body_buf: []u8) !?[]const u8 {
    // Header checks come first: reading the body invalidates header strings.
    if (!try server.checkExpect(request)) return null;
    if (!auth.sameOrigin(request)) {
        try fail(request, .forbidden, "Cross-origin request");
        return null;
    }
    const content_type = headerValue(request, "content-type") orelse "";
    if (!isJsonContentType(content_type)) {
        try fail(request, .unsupported_media_type, "Expected application/json");
        return null;
    }

    // Chunked bodies are refused: a ceremony body is small and always sized.
    const len = request.head.content_length orelse {
        try fail(request, .length_required, "Content-Length required");
        return null;
    };
    if (len == 0 or len > body_buf.len) {
        try fail(request, .bad_request, "Bad Request");
        return null;
    }
    const n: usize = @intCast(len);
    // checkExpect already refused anything but 100-continue.
    const reader = request.readerExpectContinue(read_buf) catch |err| switch (err) {
        error.HttpExpectationFailed => unreachable,
        error.WriteFailed => return error.WriteFailed,
    };
    reader.readSliceAll(body_buf[0..n]) catch {
        try fail(request, .bad_request, "Bad Request");
        return null;
    };
    return body_buf[0..n];
}

/// `value` is the token hex, or empty with `max_age` 0 to clear the cookie.
fn sessionCookie(auth: *const Auth, buf: *[cookie_buf_len]u8, value: []const u8, max_age: u32) []const u8 {
    const secure: []const u8 = if (auth.config.secure_cookie) "; Secure" else "";
    const domain = auth.config.cookie_domain orelse "";
    const domain_attr: []const u8 = if (auth.config.cookie_domain != null) "; Domain=" else "";
    // init caps the domain length, and buf is sized for the longest one.
    return std.fmt.bufPrint(buf, "session={s}; HttpOnly; SameSite=Lax; Path=/; Max-Age={d}{s}{s}{s}", .{ value, max_age, secure, domain_attr, domain }) catch unreachable;
}

/// A DNS name: dot-separated labels of 1 to 63 letters, digits and inner
/// hyphens. Browsers ignore a leading dot in `Domain`, so one is allowed.
fn validCookieDomain(domain: []const u8) bool {
    if (domain.len == 0 or domain.len > max_cookie_domain_len) return false;
    const name = if (domain[0] == '.') domain[1..] else domain;
    var labels = std.mem.splitScalar(u8, name, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-' => {},
            else => return false,
        };
    }
    return true;
}

fn parseSessionToken(request: *std.http.Server.Request) ?[16]u8 {
    const cookie_value = findCookie(request, "session") orelse return null;
    if (cookie_value.len != 32) return null;
    var token: [16]u8 = undefined;
    for (0..16) |i| {
        token[i] = std.fmt.parseInt(u8, cookie_value[i * 2 ..][0..2], 16) catch return null;
    }
    return token;
}

// JSON types for parsing

const RegisterRequest = struct {
    id: []const u8,
    clientDataJSON: []const u8,
    attestationObject: []const u8,
};

const LoginRequest = struct {
    id: []const u8,
    clientDataJSON: []const u8,
    authenticatorData: []const u8,
    signature: []const u8,
};

const ClientData = struct {
    type: []const u8,
    challenge: []const u8,
    origin: []const u8,
};

/// The value of cookie `name`, from the first `Cookie` header that has it.
/// Of several cookies with that name, the first wins, as browsers list the
/// most specific path first.
fn findCookie(request: *std.http.Server.Request, name: []const u8) ?[]const u8 {
    var iter = request.iterateHeaders();
    while (iter.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "cookie")) {
            if (cookieValue(header.value, name)) |value| return value;
        }
    }
    return null;
}

fn cookieValue(header_value: []const u8, name: []const u8) ?[]const u8 {
    var pairs = std.mem.splitScalar(u8, header_value, ';');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, pair[0..eq], " \t"), name)) return std.mem.trim(u8, pair[eq + 1 ..], " \t");
    }
    return null;
}

test "cookie lookup matches whole names only" {
    const token = "0123456789abcdef0123456789abcdef";
    try std.testing.expectEqual(null, cookieValue("xsession=" ++ token, "session"));
    try std.testing.expectEqual(null, cookieValue("session_old=1", "session"));
    try std.testing.expectEqualStrings(token, cookieValue("session=" ++ token, "session").?);
    try std.testing.expectEqualStrings(token, cookieValue("other=x; session=" ++ token, "session").?);
    try std.testing.expectEqualStrings("b", cookieValue("webauthn_get=a;webauthn_create=b", "webauthn_create").?);
    try std.testing.expectEqualStrings("", cookieValue("session=", "session").?);
    try std.testing.expectEqualStrings(token, cookieValue("session=" ++ token ++ " ; theme=dark", "session").?);
    try std.testing.expectEqualStrings("b", cookieValue("a=1;\twebauthn_get=b", "webauthn_get").?);
    try std.testing.expectEqualStrings("first", cookieValue("session=first; session=second", "session").?);
}

/// The `authData` of a `none` attestation object: `fmt` is the text "none"
/// and `attStmt` the empty map. Attestation statements aren't verified, so
/// any other format is refused rather than accepted unchecked. Creation
/// options ask for `none`, which has browsers replace any statement, except
/// a `packed` self-attestation with a zero AAGUID, which they may pass
/// through: such an authenticator can't register.
fn parseAttestationObject(data: []const u8) error{ InvalidAttestationObject, UnsupportedAttestation }![]const u8 {
    const empty_map = 0xa0;
    var iter: []const u8 = data;
    const n_items = cbor.decodeMapHeader(&iter) catch return error.InvalidAttestationObject;
    var fmt: ?[]const u8 = null;
    var att_stmt = false;
    var auth_data: ?[]const u8 = null;
    for (0..n_items) |_| {
        const key = readText(&iter) orelse return error.InvalidAttestationObject;
        if (std.mem.eql(u8, key, "fmt")) {
            if (fmt != null) return error.InvalidAttestationObject;
            fmt = readText(&iter) orelse return error.InvalidAttestationObject;
        } else if (std.mem.eql(u8, key, "attStmt")) {
            if (att_stmt or iter.len == 0) return error.InvalidAttestationObject;
            if (iter[0] != empty_map) return error.UnsupportedAttestation;
            iter = iter[1..];
            att_stmt = true;
        } else if (std.mem.eql(u8, key, "authData")) {
            if (auth_data != null) return error.InvalidAttestationObject;
            var val: []const u8 = undefined;
            if (!(cbor.matchBytes(&iter, &val) catch return error.InvalidAttestationObject)) return error.InvalidAttestationObject;
            auth_data = val;
        } else {
            cbor.skipValue(&iter) catch return error.InvalidAttestationObject;
        }
    }
    if (iter.len != 0 or !att_stmt) return error.InvalidAttestationObject;
    const format = fmt orelse return error.InvalidAttestationObject;
    if (!std.mem.eql(u8, format, "none")) return error.UnsupportedAttestation;
    return auth_data orelse error.InvalidAttestationObject;
}

/// A CBOR text string, which must be UTF-8; `cbor.matchString` also takes
/// byte strings and doesn't check the encoding.
fn readText(iter: *[]const u8) ?[]const u8 {
    const text_string = 3;
    if (iter.len == 0 or iter.*[0] >> 5 != text_string) return null;
    const text = readBytes(iter) orelse return null;
    return if (std.unicode.utf8ValidateSlice(text)) text else null;
}

test "attestation must be none with an empty statement" {
    const expectError = std.testing.expectError;
    // {"fmt": "none", "attStmt": {}, "authData": h'0102'}
    const none = "\xa3\x63fmt\x64none\x67attStmt\xa0\x68authData\x42\x01\x02";
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, try parseAttestationObject(none));
    // An unknown key is skipped with its value, if cbor can skip that value.
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, try parseAttestationObject("\xa4\x61x\x82\x81\x00\xa0" ++ none[1..]));

    // fmt "packed", with and without a statement.
    try expectError(error.UnsupportedAttestation, parseAttestationObject("\xa3\x63fmt\x66packed\x67attStmt\xa0\x68authData\x42\x01\x02"));
    try expectError(error.UnsupportedAttestation, parseAttestationObject("\xa3\x63fmt\x64none\x67attStmt\xa1\x63alg\x26\x68authData\x42\x01\x02"));
    // A statement before fmt, and attStmt null, which decodeMapHeader would
    // read as an empty map.
    try expectError(error.UnsupportedAttestation, parseAttestationObject("\xa3\x67attStmt\xa1\x63alg\x26\x63fmt\x64none\x68authData\x42\x01\x02"));
    try expectError(error.UnsupportedAttestation, parseAttestationObject("\xa3\x63fmt\x64none\x67attStmt\xf6\x68authData\x42\x01\x02"));

    const invalid = [_][]const u8{
        // Missing attStmt, then missing authData.
        "\xa2\x63fmt\x64none\x68authData\x42\x01\x02",
        "\xa2\x63fmt\x64none\x67attStmt\xa0",
        // Each key repeated.
        "\xa4\x63fmt\x64none\x63fmt\x64none\x67attStmt\xa0\x68authData\x42\x01\x02",
        "\xa4\x63fmt\x64none\x67attStmt\xa0\x67attStmt\xa0\x68authData\x42\x01\x02",
        "\xa4\x63fmt\x64none\x67attStmt\xa0\x68authData\x42\x01\x02\x68authData\x42\x01\x02",
        // fmt as bytes, a byte-string key, authData as text, an integer key,
        // a key that isn't UTF-8.
        "\xa3\x63fmt\x44none\x67attStmt\xa0\x68authData\x42\x01\x02",
        "\xa3\x43fmt\x64none\x67attStmt\xa0\x68authData\x42\x01\x02",
        "\xa3\x63fmt\x64none\x67attStmt\xa0\x68authData\x62\x01\x02",
        "\xa4\x01\x00\x63fmt\x64none\x67attStmt\xa0\x68authData\x42\x01\x02",
        "\xa4\x61\xff\x00\x63fmt\x64none\x67attStmt\xa0\x68authData\x42\x01\x02",
        // Trailing data, a map ending at attStmt's value, and truncated authData.
        none ++ "\xf6",
        "\xa3\x63fmt\x64none\x68authData\x42\x01\x02\x67attStmt",
        "\xa3\x63fmt\x64none\x67attStmt\xa0\x68authData\x42\x01",
    };
    for (invalid) |bytes| try expectError(error.InvalidAttestationObject, parseAttestationObject(bytes));
}

const CoseKey = enum(i64) {
    kty = 1,
    alg = 3,
    crv = -1,
    x = -2,
    y = -3,
    _,
};

const CoseKty = enum(i64) {
    ec2 = 2,
    _,
};

const CoseAlg = enum(i64) {
    es256 = -7,
    _,
};

const CoseCrv = enum(i64) {
    p256 = 1,
    _,
};

fn parseCoseKey(data: []const u8) !EcdsaP256Sha256.PublicKey {
    var iter: []const u8 = data;
    const n_items = cbor.decodeMapHeader(&iter) catch return error.InvalidCoseKey;

    var x: ?[]const u8 = null;
    var y: ?[]const u8 = null;
    var kty: ?CoseKty = null;
    var alg: ?CoseAlg = null;
    var crv: ?CoseCrv = null;

    for (0..n_items) |_| {
        var key_int: i64 = 0;
        if (cbor.matchInt(i64, &iter, &key_int) catch return error.InvalidCoseKey) {
            const key: CoseKey = @fromBackingInt(@intCast(key_int));
            switch (key) {
                .kty => kty = readIntEnum(CoseKty, &iter) orelse return error.InvalidCoseKey,
                .alg => alg = readIntEnum(CoseAlg, &iter) orelse return error.InvalidCoseKey,
                .crv => crv = readIntEnum(CoseCrv, &iter) orelse return error.InvalidCoseKey,
                .x => x = readBytes(&iter) orelse return error.InvalidCoseKey,
                .y => y = readBytes(&iter) orelse return error.InvalidCoseKey,
                _ => cbor.skipValue(&iter) catch return error.InvalidCoseKey,
            }
        } else {
            cbor.skipValue(&iter) catch return error.InvalidCoseKey;
        }
    }

    if ((kty orelse return error.InvalidCoseKey) != .ec2) return error.InvalidCoseKey;
    if ((alg orelse return error.InvalidCoseKey) != .es256) return error.InvalidCoseKey;
    if ((crv orelse return error.InvalidCoseKey) != .p256) return error.InvalidCoseKey;

    const x_val = x orelse return error.InvalidCoseKey;
    const y_val = y orelse return error.InvalidCoseKey;
    if (x_val.len != 32 or y_val.len != 32) return error.InvalidCoseKey;

    const sec1 = [1]u8{0x04} ++ x_val[0..32].* ++ y_val[0..32].*;
    return EcdsaP256Sha256.PublicKey.fromSec1(&sec1) catch return error.InvalidCoseKey;
}

fn readIntEnum(comptime E: type, iter: *[]const u8) ?E {
    var val: i64 = 0;
    if (cbor.matchInt(i64, iter, &val) catch return null) {
        return @fromBackingInt(@intCast(val));
    }
    return null;
}

fn readBytes(iter: *[]const u8) ?[]const u8 {
    var val: []const u8 = undefined;
    if (cbor.matchString(iter, &val) catch return null) return val;
    return null;
}

test "init rejects cookie domains that would overflow or inject into Set-Cookie" {
    var auth: Auth = undefined;
    const base: Config = .{ .app_name = "t", .origin = "https://example.com", .rp_id = "example.com" };

    var cfg = base;
    cfg.cookie_domain = "example.com; Path=/evil";
    try std.testing.expectError(error.InvalidCookieDomain, auth.init(cfg, std.testing.io));
    for ([_][]const u8{ "", "example..com", "example.com.", "-example.com", "example-.com", "." }) |bad| {
        cfg.cookie_domain = bad;
        try std.testing.expectError(error.InvalidCookieDomain, auth.init(cfg, std.testing.io));
    }
    var long_label: [64]u8 = @splat('a');
    cfg.cookie_domain = &long_label;
    try std.testing.expectError(error.InvalidCookieDomain, auth.init(cfg, std.testing.io));
    const too_long = testDomain(max_cookie_domain_len + 1);
    cfg.cookie_domain = &too_long;
    try std.testing.expectError(error.InvalidCookieDomain, auth.init(cfg, std.testing.io));
    for ([_][]const u8{ "sub.example.com", ".example.com", "localhost", "a-b.example.com" }) |good| {
        cfg.cookie_domain = good;
        try auth.init(cfg, std.testing.io);
    }
}

/// A valid multi-label domain of exactly `len` bytes: 63-byte labels joined by dots.
fn testDomain(comptime len: usize) [len]u8 {
    var d: [len]u8 = @splat('a');
    var i: usize = 63;
    while (i < len - 1) : (i += 64) d[i] = '.';
    return d;
}

test "session cookie fits the longest accepted domain" {
    var auth: Auth = undefined;
    const domain_buf = testDomain(max_cookie_domain_len);
    const domain: []const u8 = &domain_buf;
    try auth.init(.{ .app_name = "t", .origin = "https://x", .rp_id = "x", .cookie_domain = domain }, std.testing.io);

    var buf: [cookie_buf_len]u8 = undefined;
    const cookie = auth.sessionCookie(&buf, "0123456789abcdef0123456789abcdef", auth.cookieMaxAge());
    try std.testing.expect(std.mem.startsWith(u8, cookie, "session=0123456789abcdef0123456789abcdef; HttpOnly; SameSite=Lax; Path=/; Max-Age=31536000; Secure; Domain="));
    try std.testing.expect(std.mem.endsWith(u8, cookie, domain));
}

test "clearing cookie repeats Domain and Secure" {
    var auth: Auth = undefined;
    try auth.init(.{ .app_name = "t", .origin = "https://x", .rp_id = "x", .cookie_domain = "example.com" }, std.testing.io);

    var buf: [cookie_buf_len]u8 = undefined;
    try std.testing.expectEqualStrings(
        "session=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0; Secure; Domain=example.com",
        auth.sessionCookie(&buf, "", 0),
    );
}

test "JSON content type accepts parameters and rejects form encodings" {
    try std.testing.expect(isJsonContentType("application/json"));
    try std.testing.expect(isJsonContentType("Application/JSON; charset=utf-8"));
    try std.testing.expect(!isJsonContentType("text/plain"));
    try std.testing.expect(!isJsonContentType("application/x-www-form-urlencoded"));
    try std.testing.expect(!isJsonContentType(""));
}

const TestSessions = struct {
    auth: Auth,
    db: Database,
    qs: Queries,

    const t0: i64 = 1_700_000_000;
    const day = std.time.s_per_day;
    const token: [16]u8 = @splat(0xab);

    fn init(ts: *TestSessions) !void {
        ts.* = .{ .auth = undefined, .db = Database.init(Database.tables, std.testing.allocator, ":memory:"), .qs = undefined };
        errdefer ts.db.close();
        try ts.auth.init(.{ .app_name = "t", .origin = "https://x", .rp_id = "x" }, std.testing.io);
        try ts.db.conn.execNoArgs("INSERT INTO auth_users (id, handle) VALUES (7, X'01')");
        ts.qs = ts.db.initQueries(Queries);
    }

    fn deinit(ts: *TestSessions) void {
        ts.db.deinitQueries(Queries, &ts.qs);
        ts.db.close();
    }

    fn create(ts: *TestSessions, tok: [16]u8, now: i64) !void {
        try ts.auth.createSession(&ts.qs, ts.db, tok, 7, now);
    }

    fn find(ts: *TestSessions, tok: [16]u8, now: i64) ?i64 {
        return ts.auth.findSession(&ts.qs, ts.db, tok, now, true);
    }

    fn int(ts: *TestSessions, sql: []const u8) !i64 {
        const row = (try ts.db.conn.row(sql, .{})).?;
        defer row.deinit();
        return row.int(0);
    }
};

test "sessions are stored and found by the token's SHA-256" {
    var ts: TestSessions = undefined;
    try ts.init();
    defer ts.deinit();

    try ts.create(TestSessions.token, TestSessions.t0);
    try std.testing.expectEqual(7, ts.find(TestSessions.token, TestSessions.t0));
    try std.testing.expectEqual(null, ts.find(@splat(0xcd), TestSessions.t0));

    // SHA-256 of 16 bytes of 0xab, from Python's hashlib.
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "5a2cfe8ab935918525d44fd6fd87c70fc83b4f29d1a727672e1b48f380473fc1");
    const row = (try ts.db.conn.row("SELECT token_hash FROM auth_user_sessions", .{})).?;
    defer row.deinit();
    try std.testing.expectEqualSlices(u8, &expected, row.blob(0));
}

test "a session expires after the idle timeout" {
    var ts: TestSessions = undefined;
    try ts.init();
    defer ts.deinit();
    const t0 = TestSessions.t0;
    const idle = ts.auth.config.session_idle_timeout.toSeconds();

    // Each lookup a day after the last can move last_seen, so each check
    // uses its own session.
    try ts.create(@splat(1), t0);
    try std.testing.expectEqual(7, ts.find(@splat(1), t0 + idle - 1));
    try ts.create(@splat(2), t0);
    try std.testing.expectEqual(null, ts.find(@splat(2), t0 + idle));
    // Rejecting it doesn't move last_seen, so it stays expired.
    try std.testing.expectEqual(null, ts.find(@splat(2), t0 + idle));

    // Use slides the timeout: seen at t1, it lasts until t1 + idle.
    const t1 = t0 + 20 * TestSessions.day;
    try ts.create(@splat(3), t0);
    try std.testing.expectEqual(7, ts.find(@splat(3), t1));
    try std.testing.expectEqual(7, ts.find(@splat(3), t1 + idle - 1));
    try ts.create(@splat(4), t0);
    try std.testing.expectEqual(7, ts.find(@splat(4), t1));
    try std.testing.expectEqual(null, ts.find(@splat(4), t1 + idle));
}

test "a session in use still expires at the absolute cap" {
    var ts: TestSessions = undefined;
    try ts.init();
    defer ts.deinit();
    const t0 = TestSessions.t0;
    const max_age = ts.auth.config.session_max_age.toSeconds();

    try ts.create(TestSessions.token, t0);
    var t = t0;
    while (t + 20 * TestSessions.day < t0 + max_age) {
        t += 20 * TestSessions.day;
        try std.testing.expectEqual(7, ts.find(TestSessions.token, t));
    }
    try std.testing.expectEqual(7, ts.find(TestSessions.token, t0 + max_age - 1));
    try std.testing.expectEqual(null, ts.find(TestSessions.token, t0 + max_age));
}

test "last_seen moves at most once a day" {
    var ts: TestSessions = undefined;
    try ts.init();
    defer ts.deinit();
    const t0 = TestSessions.t0;
    const day = TestSessions.day;

    try ts.create(TestSessions.token, t0);
    try std.testing.expectEqual(7, ts.find(TestSessions.token, t0 + day - 1));
    try std.testing.expectEqual(t0, try ts.int("SELECT last_seen FROM auth_user_sessions"));
    // A request that read last_seen before this one moved it writes nothing.
    const hash = hashToken(TestSessions.token);
    try ts.qs.touch_session.run(@src(), ts.db, .{ .now = t0 + day + 5, .hash = zqlite.blob(&hash), .touch_cutoff = t0 + 5 });
    try ts.qs.touch_session.run(@src(), ts.db, .{ .now = t0 + day, .hash = zqlite.blob(&hash), .touch_cutoff = t0 });
    try std.testing.expectEqual(t0 + day + 5, try ts.int("SELECT last_seen FROM auth_user_sessions"));
    try ts.db.conn.exec("UPDATE auth_user_sessions SET last_seen = ?", .{t0});
    try std.testing.expectEqual(7, ts.find(TestSessions.token, t0 + day));
    try std.testing.expectEqual(t0 + day, try ts.int("SELECT last_seen FROM auth_user_sessions"));
    try std.testing.expectEqual(7, ts.find(TestSessions.token, t0 + 2 * day - 1));
    try std.testing.expectEqual(t0 + day, try ts.int("SELECT last_seen FROM auth_user_sessions"));
    try std.testing.expectEqual(t0, try ts.int("SELECT created FROM auth_user_sessions"));
}

test "creating a session deletes expired ones" {
    var ts: TestSessions = undefined;
    try ts.init();
    defer ts.deinit();
    const t0 = TestSessions.t0;
    const idle = ts.auth.config.session_idle_timeout.toSeconds();
    const max_age = ts.auth.config.session_max_age.toSeconds();
    const step = 20 * TestSessions.day;

    try ts.create(@splat(1), t0); // left idle
    try ts.create(@splat(2), t0 + 1); // kept in use until past the cap
    try std.testing.expectEqual(7, ts.find(@splat(2), t0 + step));
    try ts.create(@splat(3), t0 + idle); // 1 is idle
    try std.testing.expectEqual(2, try ts.int("SELECT count(*) FROM auth_user_sessions"));
    var t = t0 + step;
    while (t + step < t0 + 1 + max_age) {
        t += step;
        try std.testing.expectEqual(7, ts.find(@splat(2), t));
    }
    try ts.create(@splat(4), t0 + 1 + max_age); // 2 is past the cap, 3 idle
    try std.testing.expectEqual(1, try ts.int("SELECT count(*) FROM auth_user_sessions"));
    try std.testing.expectEqual(7, ts.find(@splat(4), t0 + 1 + max_age));
}

test "init rejects session lifetimes it can't honour" {
    var auth: Auth = undefined;
    var cfg: Config = .{ .app_name = "t", .origin = "https://x", .rp_id = "x" };
    cfg.session_idle_timeout = .fromSeconds(std.time.s_per_day);
    try std.testing.expectError(error.InvalidSessionLifetime, auth.init(cfg, std.testing.io));
    // The cutoffs use whole seconds, so this is still exactly a day.
    cfg.session_idle_timeout = .fromNanoseconds(std.time.ns_per_day + std.time.ns_per_s - 1);
    try std.testing.expectError(error.InvalidSessionLifetime, auth.init(cfg, std.testing.io));
    cfg.session_idle_timeout = .fromSeconds(std.time.s_per_day + 1);
    try auth.init(cfg, std.testing.io);
    cfg.session_max_age = .fromSeconds(0);
    try std.testing.expectError(error.InvalidSessionLifetime, auth.init(cfg, std.testing.io));
    cfg.session_max_age = .fromSeconds(std.math.maxInt(u32) + 1);
    try std.testing.expectError(error.InvalidSessionLifetime, auth.init(cfg, std.testing.io));
    cfg.session_max_age = .max;
    try std.testing.expectError(error.InvalidSessionLifetime, auth.init(cfg, std.testing.io));
    cfg.session_max_age = .fromSeconds(std.math.maxInt(u32));
    try auth.init(cfg, std.testing.io);
    cfg.session_idle_timeout = .max;
    try std.testing.expectError(error.InvalidSessionLifetime, auth.init(cfg, std.testing.io));
    cfg.session_idle_timeout = .fromSeconds(std.math.maxInt(u32) + 1); // longer than the cap
    try std.testing.expectError(error.InvalidSessionLifetime, auth.init(cfg, std.testing.io));
}

test "a challenge verifies only with its own cookie, ceremony and key, until it expires" {
    var auth: Auth = undefined;
    try auth.init(.{ .app_name = "t", .origin = "https://x", .rp_id = "x" }, std.testing.io);
    var state: ChallengeState(.get) = @splat(7);
    const expiry: i64 = 1_700_000_000;
    std.mem.writeInt(i64, state[16..24], expiry, .big);
    const challenge = auth.challengeMac(.get, &state);

    try std.testing.expect(auth.checkChallenge(.get, state, challenge, expiry - 1));
    try std.testing.expect(!auth.checkChallenge(.get, state, challenge, expiry));
    try std.testing.expect(!auth.checkChallenge(.get, null, challenge, expiry - 1));

    // The same nonce and expiry, for registration with an all-zero handle.
    const create_state = state ++ @as(UserHandle, @splat(0));
    try std.testing.expect(!auth.checkChallenge(.create, create_state, challenge, expiry - 1));
    // The handle is part of the MAC: another one doesn't verify.
    const create_challenge = auth.challengeMac(.create, &create_state);
    try std.testing.expect(auth.checkChallenge(.create, create_state, create_challenge, expiry - 1));
    var other_handle = create_state;
    other_handle[challenge_state_base_len] = 1;
    try std.testing.expect(!auth.checkChallenge(.create, other_handle, create_challenge, expiry - 1));

    // A later expiry in the cookie no longer matches the challenge.
    var extended = state;
    std.mem.writeInt(i64, extended[16..24], expiry + 3600, .big);
    try std.testing.expect(!auth.checkChallenge(.get, extended, challenge, expiry));

    var other: Auth = undefined;
    try other.init(auth.config, std.testing.io);
    try std.testing.expect(!other.checkChallenge(.get, state, challenge, expiry - 1));
}

test "challenge cookie fits its buffer and clears with the same attributes" {
    var auth: Auth = undefined;
    try auth.init(.{ .app_name = "t", .origin = "https://x", .rp_id = "x" }, std.testing.io);
    var buf: [challenge_cookie_buf_len]u8 = undefined;
    const value: [challengeStateB64Len(.create)]u8 = @splat('A');
    try std.testing.expectEqualStrings(
        "webauthn_create=" ++ value ++ "; HttpOnly; SameSite=Strict; Path=/; Max-Age=300; Secure",
        auth.challengeCookie(&buf, .create, &value, challenge_timeout_s),
    );
    try std.testing.expectEqualStrings(
        "webauthn_get=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0; Secure",
        auth.challengeCookie(&buf, .get, "", 0),
    );
}

test "closed registration answers 403 on both endpoints, after the Expect check" {
    // Neither handler reaches the database when registration is closed.
    const NoPool = struct {
        const Slot = struct { qs: struct { auth: Queries }, db: Database };
        fn acquire(_: *@This(), _: Io) Io.Cancelable!*Slot {
            unreachable;
        }
        fn release(_: *@This(), _: Io, _: *Slot) void {
            unreachable;
        }
    };
    var auth: Auth = undefined;
    try auth.init(.{ .app_name = "t", .origin = "https://x", .rp_id = "x", .allow_registration = false }, std.testing.io);
    var pool: NoPool = .{};
    const ctx: Ctx(NoPool, .auth) = .{ .auth = &auth, .pool = &pool };

    const get = "GET /auth/register-challenge HTTP/1.1\r\nHost: x\r\n";
    const post = "POST /auth/register HTTP/1.1\r\nHost: x\r\nOrigin: https://x\r\nContent-Type: application/json\r\nContent-Length: 2\r\n";
    try expectStatus(ctx, @TypeOf(ctx).handleRegisterChallenge, get ++ "\r\n", "403");
    try expectStatus(ctx, @TypeOf(ctx).handleRegister, post ++ "\r\n{}", "403");
    try expectStatus(ctx, @TypeOf(ctx).handleRegisterChallenge, get ++ "Expect: nope\r\n\r\n", "417");
    try expectStatus(ctx, @TypeOf(ctx).handleRegister, post ++ "Expect: nope\r\n\r\n{}", "417");
}

/// Runs `handler` on the raw request `raw` and checks the response status.
fn expectStatus(ctx: anytype, comptime handler: anytype, raw: []const u8, comptime status: []const u8) !void {
    var in: Io.Reader = .fixed(raw);
    var out_buf: [1024]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);
    var http_server = std.http.Server.init(&in, &out);
    var request = try http_server.receiveHead();
    try handler(ctx, &request, std.testing.io);
    try std.testing.expectStringStartsWith(out.buffered(), "HTTP/1.1 " ++ status ++ " ");
}

/// Drives the real handlers against a one-connection in-memory pool.
const TestHandlers = struct {
    auth: Auth,
    pool: *Pool,

    const Pool = Database.Pool(Database.tables, struct { auth: Queries });
    const origin = "https://x";

    fn init(th: *TestHandlers, cfg: Config) !void {
        try th.auth.init(cfg, std.testing.io);
        th.pool = try Pool.init(.{ .size = 1, .path = ":memory:", .gpa = std.testing.allocator });
    }

    fn deinit(th: *TestHandlers) void {
        th.pool.deinit();
    }

    fn ctx(th: *TestHandlers) Ctx(Pool, .auth) {
        return .{ .auth = &th.auth, .pool = th.pool };
    }

    /// Signs `user` in and returns the session cookie's value.
    fn signIn(th: *TestHandlers, user: i64, token: [16]u8) ![32]u8 {
        const slot = try th.pool.acquire(std.testing.io);
        defer th.pool.release(std.testing.io, slot);
        try th.auth.createSession(&slot.qs.auth, slot.db, token, user, Io.Timestamp.now(std.testing.io, .real).toSeconds());
        return std.fmt.bytesToHex(token, .lower);
    }

    fn int(th: *TestHandlers, sql: [:0]const u8) !i64 {
        const slot = try th.pool.acquire(std.testing.io);
        defer th.pool.release(std.testing.io, slot);
        const row = (try slot.db.conn.row(sql, .{})).?;
        defer row.deinit();
        return row.int(0);
    }

    /// POSTs a `none` registration of credential `cred_id` under a challenge
    /// issued for `handle`, with the session cookie `session` if given, and
    /// returns the response's status line and body.
    fn register(th: *TestHandlers, handle: UserHandle, cred_id: [16]u8, session: ?[32]u8, out_buf: []u8) ![]const u8 {
        var state: ChallengeState(.create) = @splat(0);
        std.mem.writeInt(i64, state[16..24], Io.Timestamp.now(std.testing.io, .real).toSeconds() + 60, .big);
        state[challenge_state_base_len..].* = handle;
        var state_b64: [challengeStateB64Len(.create)]u8 = undefined;
        _ = base64url.Encoder.encode(&state_b64, &state);
        var challenge_b64: [43]u8 = undefined;
        _ = base64url.Encoder.encode(&challenge_b64, &th.auth.challengeMac(.create, &state));

        var client_data_buf: [256]u8 = undefined;
        const client_data = try std.fmt.bufPrint(&client_data_buf,
            \\{{"type":"webauthn.create","challenge":"{s}","origin":"{s}"}}
        , .{ &challenge_b64, origin });

        // authData with the credential and the COSE key of a valid P-256 point.
        const key = EcdsaP256Sha256.KeyPair.generateDeterministic(@splat(9)) catch unreachable;
        const sec1 = key.public_key.toUncompressedSec1();
        var rp_hash: [32]u8 = undefined;
        Sha256.hash("x", &rp_hash, .{});
        const auth_data = rp_hash ++ [_]u8{0x41} ++ @as([4 + 16]u8, @splat(0)) ++ [_]u8{ 0, 16 } ++ cred_id ++
            [_]u8{ 0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, 0x20 } ++ sec1[1..33].* ++ [_]u8{ 0x22, 0x58, 0x20 } ++ sec1[33..65].*;
        const attestation = "\xa3\x63fmt\x64none\x67attStmt\xa0\x68authData\x58" ++ [_]u8{auth_data.len} ++ auth_data;

        var b64: [3][512]u8 = undefined;
        var body_buf: [1024]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf,
            \\{{"id":"{s}","clientDataJSON":"{s}","attestationObject":"{s}"}}
        , .{
            base64url.Encoder.encode(&b64[0], &cred_id),
            base64url.Encoder.encode(&b64[1], client_data),
            base64url.Encoder.encode(&b64[2], attestation),
        });
        var session_buf: [64]u8 = undefined;
        const session_cookie = if (session) |s| try std.fmt.bufPrint(&session_buf, "; session={s}", .{&s}) else "";
        var raw_buf: [2048]u8 = undefined;
        const raw = try std.fmt.bufPrint(&raw_buf, "POST /auth/register HTTP/1.1\r\nHost: x\r\nOrigin: {s}\r\nContent-Type: application/json\r\n" ++
            "Cookie: webauthn_create={s}{s}\r\nContent-Length: {d}\r\n\r\n{s}", .{ origin, &state_b64, session_cookie, body.len, body });

        var in: Io.Reader = .fixed(raw);
        var out: Io.Writer = .fixed(out_buf);
        var http_server = std.http.Server.init(&in, &out);
        var request = try http_server.receiveHead();
        try th.ctx().handleRegister(&request, std.testing.io);
        return out.buffered();
    }

    /// Checks the status line and that the body ends with `message`.
    fn expectRegister(th: *TestHandlers, handle: UserHandle, cred_id: [16]u8, session: ?[32]u8, comptime status: []const u8, comptime message: []const u8) !void {
        var out_buf: [1024]u8 = undefined;
        try expectResponse(try th.register(handle, cred_id, session, &out_buf), status, message);
    }

    /// GETs `target` (the register-challenge endpoint) with the session
    /// cookie `session` if given.
    fn challenge(th: *TestHandlers, comptime target: []const u8, session: ?[32]u8, out_buf: []u8) ![]const u8 {
        var raw_buf: [256]u8 = undefined;
        const raw = if (session) |sess|
            try std.fmt.bufPrint(&raw_buf, "GET " ++ target ++ " HTTP/1.1\r\nHost: x\r\nCookie: session={s}\r\n\r\n", .{&sess})
        else
            "GET " ++ target ++ " HTTP/1.1\r\nHost: x\r\n\r\n";
        var in: Io.Reader = .fixed(raw);
        var out: Io.Writer = .fixed(out_buf);
        var http_server = std.http.Server.init(&in, &out);
        var request = try http_server.receiveHead();
        try th.ctx().handleRegisterChallenge(&request, std.testing.io);
        return out.buffered();
    }

    fn expectChallenge(th: *TestHandlers, comptime target: []const u8, session: ?[32]u8, comptime status: []const u8, comptime message: []const u8) !void {
        var out_buf: [2048]u8 = undefined;
        try expectResponse(try th.challenge(target, session, &out_buf), status, message);
    }

    fn expectResponse(response: []const u8, comptime status: []const u8, comptime message: []const u8) !void {
        if (!std.mem.startsWith(u8, response, "HTTP/1.1 " ++ status) or !std.mem.endsWith(u8, response, message)) {
            std.debug.print("expected {s} ... {s}, got:\n{s}\n", .{ status, message, response });
            return error.TestUnexpectedResult;
        }
    }

    fn exec(th: *TestHandlers, sql: [:0]const u8) !void {
        const slot = try th.pool.acquire(std.testing.io);
        defer th.pool.release(std.testing.io, slot);
        try slot.db.conn.execNoArgs(sql);
    }
};

const registered = "{\"ok\":true}";

test "a passkey joins the signed-in user named by its challenge, or creates one" {
    var th: TestHandlers = undefined;
    try th.init(.{ .app_name = "t", .origin = TestHandlers.origin, .rp_id = "x", .secure_cookie = false });
    defer th.deinit();
    const alice: UserHandle = @splat(0xa1);
    const bob: UserHandle = @splat(0xb0);

    // Signed out with a fresh handle: a new user.
    try th.expectRegister(alice, @splat(1), null, "200", registered);
    try th.expectRegister(bob, @splat(2), null, "200", registered);
    try std.testing.expectEqual(2, try th.int("SELECT count(*) FROM auth_users"));
    const alice_id = try th.int("SELECT user FROM auth_credentials WHERE cred_id = X'01010101010101010101010101010101'");

    // Alice's handle again: only Alice may add to her account.
    try th.expectRegister(alice, @splat(3), null, "403", "Not signed in as this user");
    const as_bob = try th.signIn(alice_id + 1, @splat(0xbb));
    try th.expectRegister(alice, @splat(3), as_bob, "403", "Not signed in as this user");
    const as_alice = try th.signIn(alice_id, @splat(0xaa));
    // A stale last_seen stays put: the lookup in the transaction is read-only.
    try th.exec("UPDATE auth_user_sessions SET last_seen = last_seen - 2 * 86400");
    try th.expectRegister(alice, @splat(3), as_alice, "200", registered);
    try std.testing.expectEqual(2, try th.int("SELECT count(*) FROM auth_user_sessions WHERE last_seen < unixepoch() - 86400"));

    try std.testing.expectEqual(2, try th.int("SELECT count(*) FROM auth_users"));
    try std.testing.expectEqual(alice_id, try th.int("SELECT user FROM auth_credentials WHERE cred_id = X'03030303030303030303030303030303'"));
    // A credential registers once, whoever asks, and a refused one leaves
    // no new user behind.
    try th.expectRegister(alice, @splat(3), as_alice, "409", "Credential already registered");
    try th.expectRegister(@splat(0xc0), @splat(3), null, "409", "Credential already registered");
    try std.testing.expectEqual(2, try th.int("SELECT count(*) FROM auth_users"));
}

test "with registration closed, signed-in users still add passkeys" {
    var th: TestHandlers = undefined;
    try th.init(.{ .app_name = "t", .origin = TestHandlers.origin, .rp_id = "x", .secure_cookie = false });
    defer th.deinit();
    const alice: UserHandle = @splat(0xa1);
    try th.expectRegister(alice, @splat(1), null, "200", registered);
    const as_alice = try th.signIn(1, @splat(0xaa));
    const expired = std.fmt.bytesToHex(@as([16]u8, @splat(0xee)), .lower);

    th.auth.config.allow_registration = false;
    try th.expectRegister(@splat(0xc0), @splat(2), null, "403", "Registration closed");
    // An unknown session is refused before the body, like none at all.
    try th.expectRegister(alice, @splat(2), expired, "403", "Registration closed");
    try th.expectRegister(@splat(0xc0), @splat(2), as_alice, "403", "Registration closed");
    try th.expectRegister(alice, @splat(2), as_alice, "200", registered);
    try std.testing.expectEqual(1, try th.int("SELECT count(*) FROM auth_users"));
    try std.testing.expectEqual(2, try th.int("SELECT count(*) FROM auth_credentials WHERE user = 1"));
}

test "the creation options carry the signed-in user's handle" {
    var th: TestHandlers = undefined;
    try th.init(.{ .app_name = "t", .origin = TestHandlers.origin, .rp_id = "x", .secure_cookie = false });
    defer th.deinit();
    try th.exec("INSERT INTO auth_users (id, handle) VALUES (1, zeroblob(64)), (2, X'00'), (3, 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx')");
    const as_alice = try th.signIn(1, @splat(0xaa));
    const as_corrupt = try th.signIn(2, @splat(0xcc));
    const as_text = try th.signIn(3, @splat(0xdd));
    const alice_id = "\"user\":{\"id\":\"" ++ @as([86]u8, @splat('A')) ++ "\"";

    var out_buf: [2048]u8 = undefined;
    for ([_]bool{ true, false }) |open| {
        th.auth.config.allow_registration = open;
        const signed_in = try th.challenge("/auth/register-challenge?add", as_alice, &out_buf);
        try std.testing.expect(std.mem.startsWith(u8, signed_in, "HTTP/1.1 200"));
        try std.testing.expect(std.mem.indexOf(u8, signed_in, alice_id) != null);
        try th.expectChallenge("/auth/register-challenge?add", null, "401", "Not signed in");
        try th.expectChallenge("/auth/register-challenge", as_corrupt, "500", "Corrupted user");
        try th.expectChallenge("/auth/register-challenge?add", as_text, "500", "Corrupted user");
    }
    // Signed out, a fresh handle while registration is open.
    th.auth.config.allow_registration = true;
    const signed_out = try th.challenge("/auth/register-challenge", null, &out_buf);
    try std.testing.expect(std.mem.startsWith(u8, signed_out, "HTTP/1.1 200"));
    try std.testing.expect(std.mem.indexOf(u8, signed_out, alice_id) == null);
}

test hasQueryFlag {
    try std.testing.expect(hasQueryFlag("/a?add", "add"));
    try std.testing.expect(hasQueryFlag("/a?x=1&add=1", "add"));
    try std.testing.expect(!hasQueryFlag("/a", "add"));
    try std.testing.expect(!hasQueryFlag("/a?adder", "add"));
    try std.testing.expect(!hasQueryFlag("/a?x=add", "add"));
}
