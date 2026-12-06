# WebAuthn Authentication Flow

*2026-12-06T12:32:17Z by Showboat 0.6.1*
<!-- showboat-id: 8b7fe1e4-5fa6-45f2-9b08-d0ca492309d7 -->

Passwordless authentication using WebAuthn/FIDO2 with ECDSA P-256 (ES256). Each challenge is bound to the browser that asked for it by a short-lived HMAC-keyed cookie, so the server keeps no challenge state. Sessions are cookie-based, backed by SQLite, and expire on the server. Each passkey belongs to a user, and `getSession` returns that user's id.

Registration is open by default: anyone who can reach `/auth/register` can enroll a credential and log in. Set `allow_registration = false` to close it to new users; signed-in users can still add passkeys, and everyone else gets `403` from both registration endpoints (after the `Expect` check below), or `401` from `register-challenge?add` (§1), which needs a session whether registration is open or not. A session means authentication, not authorization: `getSession` tells you *who* is calling, not what they may do, so gate anything sensitive on the returned user id, not on the mere presence of a session.

## 1. Registration

The client fetches creation options, then the browser calls `navigator.credentials.create()`. The options name the relying party explicitly, so an origin on a subdomain of `rp_id` registers against the right RP ID hash.

```bash
curl -s http://localhost:8080/auth/register-challenge | python3 -c 'import json,sys; d=json.load(sys.stdin); d["challenge"]=d["user"]["id"]="<random>"; print(json.dumps(d, indent=4))'
```

```output
{
    "challenge": "<random>",
    "rp": {
        "name": "ZigWeb Demo",
        "id": "localhost"
    },
    "pubKeyCredParams": [
        {
            "type": "public-key",
            "alg": -7
        }
    ],
    "authenticatorSelection": {
        "userVerification": "preferred",
        "residentKey": "preferred"
    },
    "attestation": "none",
    "user": {
        "id": "<random>",
        "name": "user",
        "displayName": "User"
    }
}
```

Signed out, `user.id` is a fresh random 64-byte handle; signed in, it is the handle of the session's user, so the new passkey joins that account. The handle is opaque and stable, never the database id, and it rides in the challenge cookie, so the POST can't name a different user. The demo's "Add passkey" button asks for `/auth/register-challenge?add`, which answers `401` rather than a fresh handle when the session has ended, so a stale page can't create a second account by mistake. Add the passkey from a different authenticator: an authenticator keeps one discoverable credential per account, so adding from the same one replaces its previous passkey.

`/auth/register` checks the client data (type, origin, challenge) and the authenticator data (RP ID hash, UP and AT flags, a credential ID of 1 to 1023 bytes), then extracts the ES256 COSE key. Attestation statements are not verified, so the options ask for `"attestation": "none"` and the server accepts only that: `fmt` must be `"none"` and `attStmt` the empty map. Any other format is a `400` rather than a statement accepted unchecked. Browsers asked for `none` replace any other statement, except that they may pass through a `packed` self-attestation with a zero AAGUID, so an authenticator that sends one can't register. A handle with no user yet creates one, if registration is open. A handle that already names a user is accepted only from that user's session, so a captured challenge cookie can't add a passkey to someone else's account. A credential ID that is already registered is a `409`, not a server error:

```bash
grep -n -A6 'const user = switch (stored)' src/auth.zig
```

```output
391:            const user = switch (stored) {
392-                .user => |id| id,
393-                .closed => return fail(request, .forbidden, "Registration closed"),
394-                .wrong_user => return fail(request, .forbidden, "Not signed in as this user"),
395-                .duplicate => return fail(request, .conflict, "Credential already registered"),
396-                .failed => return fail(request, .internal_server_error, "Internal Server Error"),
397-            };
```

Upgrading from credential-keyed auth: the tables are now `auth_users`, `auth_credentials` and `auth_user_sessions`, so the migrator drops the old `credentials` and sessions tables. Everyone signs in again with a new passkey. App tables must reference `auth_users(id)`; the migrator refuses to run, before changing anything, while a declared table still references a table it would drop, and rolls back its drops while kept rows still point into one, whatever their `ON DELETE` action (a row of a composite key counts while any of its columns holds a value). Rename a table whose rows belonged to credentials (the demo's notes became `user_notes`) so it is dropped too, and reset any other data keyed on credential ids, since `getSession` now returns user ids that can collide with them.

## 2. Login

The client fetches a login challenge, then the browser calls `navigator.credentials.get()` to sign it. The server verifies the signature over `authenticatorData || SHA-256(clientDataJSON)` and creates a session for the user that owns the credential. App tables should reference `auth_users(id)`, as the demo's notes do, so every passkey of a user sees the same data.

```bash
curl -s http://localhost:8080/auth/login-challenge | python3 -c 'import json,sys; d=json.load(sys.stdin); d["challenge"]="<random>"; print(json.dumps(d, indent=4))'
```

```output
{
    "challenge": "<random>",
    "rpId": "localhost",
    "userVerification": "preferred"
}
```

Session tokens are 128 bits from the OS CSPRNG (`io.randomSecure`), and a request fails with `503` rather than falling back to weaker entropy:

```bash
grep -n -B1 -A3 'io.randomSecure(&token)' src/auth.zig
```

```output
586-            var token: [16]u8 = undefined;
587:            io.randomSecure(&token) catch |err| switch (err) {
588-                error.Canceled => return error.Canceled,
589-                error.EntropyUnavailable => return fail(request, .service_unavailable, "Entropy unavailable"),
590-            };
```

The session cookie is `HttpOnly; SameSite=Lax; Path=/`, plus `Secure` unless `secure_cookie = false`. With `cookie_domain` set it also carries `Domain=`, which shares the token with every matching subdomain. Combined with open registration, a subdomain gate that only checks for a session admits anyone who registers.

## 3. Challenges

Each challenge endpoint sets a cookie holding a random nonce and an expiry five minutes out. The challenge itself is the HMAC-SHA256 of the ceremony and that cookie, under a key drawn at `init`, so the server stores nothing. Registration and login use separate cookies (`webauthn_create`, `webauthn_get`), so a login doesn't cancel a registration. Two overlapping ceremonies of the same kind in one browser can: the second challenge's cookie replaces the first, and the first one to succeed clears the cookie, so either may fail. The response is `Cache-Control: no-store`, so no cache hands one challenge to two browsers:

```bash
curl -sv http://localhost:8080/auth/login-challenge 2>&1 | tr -d '\r' | grep -E '^< (cache-control|set-cookie)' | sed -E 's/=[A-Za-z0-9_-]{32};/=<state>;/'
```

```output
< cache-control: no-store
< set-cookie: webauthn_get=<state>; HttpOnly; SameSite=Strict; Path=/; Max-Age=300
```

On the POST, the challenge in the client data must be the MAC of the cookie the request carries, for the same ceremony, before the cookie's expiry. A forged, swapped, or missing cookie fails with `Unknown challenge`:

```bash
grep -n -A6 '^fn checkChallenge' src/auth.zig
```

```output
852:fn checkChallenge(auth: *const Auth, comptime ceremony: Ceremony, state: ?ChallengeState(ceremony), challenge: [HmacSha256.mac_length]u8, now: i64) bool {
853-    const st = state orelse return false;
854-    const expected = auth.challengeMac(ceremony, &st);
855-    if (!std.crypto.timing_safe.eql([HmacSha256.mac_length]u8, expected, challenge)) return false;
856-    return now < std.mem.readInt(i64, st[16..24], .big);
857-}
858-
```

Success clears the cookie, but nothing records that a challenge was used: until it expires, a captured ceremony and its cookie verify again. The key is drawn by each `init`, so a restart fails the ceremonies in flight, and both requests of a ceremony must reach the same `Auth`.

## 4. Session lifetime

The database holds the SHA-256 of each session token, never the token itself, so a copy of the database can't be used to log in. A session is rejected once it has gone unused for `session_idle_timeout` (default 30 days), or once its age reaches `session_max_age` (default 365 days) however recently it was used. Both count whole seconds. The cookie's `Max-Age` is `session_max_age`. To save writes, `last_seen` moves at most once a day, so a session can expire up to a day before its idle timeout:

```bash
grep -n -A22 '^fn findSession' src/auth.zig
```

```output
708:fn findSession(auth: *const Auth, qs: *const Queries, db: Database, token: [16]u8, now: i64, touch: bool) ?i64 {
709-    const hash = hashToken(token);
710-    // The row is reset before the write below, so no read snapshot is open.
711-    const user, const created, const last_seen = blk: {
712-        const row = qs.select_session.run(@src(), db, .{zqlite.blob(&hash)}) orelse return null;
713-        defer row.deinit();
714-        break :blk .{ row.get(.user), row.get(.created), row.get(.last_seen) };
715-    };
716-    const cut = auth.cutoffs(now);
717-    if (last_seen <= cut.idle or created <= cut.age) return null;
718-    if (touch and now - last_seen >= last_seen_interval_s) {
719-        // The session is valid either way; a missed write only means the
720-        // idle timeout counts from the previous one.
721-        qs.touch_session.run(@src(), db, .{
722-            .now = now,
723-            .hash = zqlite.blob(&hash),
724-            .touch_cutoff = now - last_seen_interval_s,
725-        }) catch {
726-            log.err("touch session failed: {s}", .{db.conn.lastError()});
727-        };
728-    }
729-    return user;
730-}
```

Expired rows are deleted at login: each new session first deletes every expired one, so the table holds the live sessions plus any that expired since the last login.

```bash
grep -n -A3 'delete_expired_sessions: Database.Query' src/auth.zig
```

```output
108:    delete_expired_sessions: Database.Query(
109-        "DELETE FROM auth_user_sessions WHERE last_seen <= :idle_cutoff OR created <= :age_cutoff",
110-        .{ .kind = .exec, .args = struct { idle_cutoff: i64, age_cutoff: i64 } },
111-    ),
```

## 5. Request checks

Every auth POST must come from the app's own origin. Browsers always send `Origin` on POST, so a missing or foreign one is a cross-site request, such as a login CSRF that would sign the victim into the attacker's account:

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST http://localhost:8080/auth/login -H 'Origin: https://evil.example' -H 'Content-Type: application/json' -d '{}'
```

```output
403
```

Ceremony POSTs must be `application/json`, which a plain cross-site HTML form cannot send:

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST http://localhost:8080/auth/login -H 'Origin: http://localhost:8080' -H 'Content-Type: text/plain' -d '{}'
```

```output
415
```

`Expect: 100-continue` is honoured (in any letter case). Any other expectation gets `417`, before the handler issues a challenge, refuses a closed registration, or deletes a session. Any response sent over an unread body closes the connection instead of draining it, and doesn't send `100 Continue` first. Error responses close too:

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST http://localhost:8080/auth/login -H 'Origin: http://localhost:8080' -H 'Content-Type: application/json' -H 'Expect: something-else' -d '{}'
```

```output
417
```

## 6. Logout

`POST /auth/logout` deletes the session row and clears the cookie, repeating every attribute (`Domain` in particular) so a domain-scoped cookie does not survive.

```bash
curl -sv -X POST http://localhost:8080/auth/logout -H 'Origin: http://localhost:8080' 2>&1 | tr -d '\r' | grep -E '^< (HTTP|location|set-cookie)'
```

```output
< HTTP/1.1 303 See Other
< location: /
< set-cookie: session=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0
```
