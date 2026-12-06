# WebAuthn Authentication Flow

*2026-12-06T12:32:17Z by Showboat 0.6.1*
<!-- showboat-id: 8b7fe1e4-5fa6-45f2-9b08-d0ca492309d7 -->

Passwordless authentication using WebAuthn/FIDO2 with ECDSA P-256 (ES256). Challenges live in a bounded in-memory pool (max 64, 5-minute expiry). Sessions are cookie-based, backed by SQLite, and expire on the server.

Registration is open: anyone who can reach `/auth/register` can enroll a credential and log in. `getSession` tells you *who* is calling, not what they may do, so gate anything sensitive on the returned credential, not on the mere presence of a session.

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
    "user": {
        "id": "<random>",
        "name": "user",
        "displayName": "User"
    }
}
```

`/auth/register` checks the client data (type, origin, challenge) and the authenticator data (RP ID hash, UP and AT flags, a credential ID of 1 to 1023 bytes), then extracts the ES256 COSE key. Attestation statements are not verified. A credential ID that is already registered is a `409`, not a server error:

```bash
grep -n -A4 'switch (inserted)' src/auth.zig
```

```output
279:            switch (inserted) {
280-                .ok => {},
281-                .duplicate => return fail(request, .conflict, "Credential already registered"),
282-                .failed => return fail(request, .internal_server_error, "Internal Server Error"),
283-            }
```

## 2. Login

The client fetches a login challenge, then the browser calls `navigator.credentials.get()` to sign it. The server verifies the signature over `authenticatorData || SHA-256(clientDataJSON)` and creates a session.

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

The challenge is consumed only *after* the signature verifies, so failed attempts do not burn valid challenges. Session tokens are 128 bits from the OS CSPRNG (`io.randomSecure`), and a request fails with `503` rather than falling back to weaker entropy:

```bash
grep -n -A14 'Consumed only after the signature verifies' src/auth.zig
```

```output
461:            // Consumed only after the signature verifies, so a failed attempt
462-            // doesn't burn a valid challenge.
463-            if (!auth.consumeChallengeLocked(challenge_raw, io)) {
464-                return fail(request, .bad_request, "Unknown challenge");
465-            }
466-
467-            var token: [16]u8 = undefined;
468-            io.randomSecure(&token) catch |err| switch (err) {
469-                error.Canceled => return error.Canceled,
470-                error.EntropyUnavailable => return fail(request, .service_unavailable, "Entropy unavailable"),
471-            };
472-
473-            const session_ok = blk: {
474-                const slot = try ctx.pool.acquire(io);
475-                defer ctx.pool.release(io, slot);
```

The session cookie is `HttpOnly; SameSite=Lax; Path=/`, plus `Secure` unless `secure_cookie = false`. With `cookie_domain` set it also carries `Domain=`, which shares the token with every matching subdomain. Combined with open registration, a subdomain gate that only checks for a session admits anyone who registers.

## 3. Session lifetime

The database holds the SHA-256 of each session token, never the token itself, so a copy of the database can't be used to log in. A session is rejected once it has gone unused for `session_idle_timeout` (default 30 days), or once its age reaches `session_max_age` (default 365 days) however recently it was used. Both count whole seconds. The cookie's `Max-Age` is `session_max_age`. To save writes, `last_seen` moves at most once a day, so a session can expire up to a day before its idle timeout:

```bash
grep -n -A22 '^fn findSession' src/auth.zig
```

```output
584:fn findSession(auth: *const Auth, qs: *const Queries, db: Database, token: [16]u8, now: i64) ?i64 {
585-    const hash = hashToken(token);
586-    // The row is reset before the write below, so no read snapshot is open.
587-    const credential, const created, const last_seen = blk: {
588-        const row = qs.select_session.run(@src(), db, .{zqlite.blob(&hash)}) orelse return null;
589-        defer row.deinit();
590-        break :blk .{ row.get(.credential), row.get(.created), row.get(.last_seen) };
591-    };
592-    const cut = auth.cutoffs(now);
593-    if (last_seen <= cut.idle or created <= cut.age) return null;
594-    if (now - last_seen >= last_seen_interval_s) {
595-        // The session is valid either way; a missed write only means the
596-        // idle timeout counts from the previous one.
597-        qs.touch_session.run(@src(), db, .{
598-            .now = now,
599-            .hash = zqlite.blob(&hash),
600-            .touch_cutoff = now - last_seen_interval_s,
601-        }) catch {
602-            log.err("touch session failed: {s}", .{db.conn.lastError()});
603-        };
604-    }
605-    return credential;
606-}
```

Expired rows are deleted at login: each new session first deletes every expired one, so the table holds the live sessions plus any that expired since the last login.

```bash
grep -n -A3 'delete_expired_sessions: Database.Query' src/auth.zig
```

```output
88:    delete_expired_sessions: Database.Query(
89-        "DELETE FROM auth_sessions WHERE last_seen <= :idle_cutoff OR created <= :age_cutoff",
90-        .{ .kind = .exec, .args = struct { idle_cutoff: i64, age_cutoff: i64 } },
91-    ),
```

## 4. Request checks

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

`Expect: 100-continue` is honoured (in any letter case). Any other expectation gets `417`, before the handler issues a challenge or deletes a session. Any response sent over an unread body closes the connection instead of draining it, and doesn't send `100 Continue` first. Error responses close too:

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST http://localhost:8080/auth/login -H 'Origin: http://localhost:8080' -H 'Content-Type: application/json' -H 'Expect: something-else' -d '{}'
```

```output
417
```

## 5. Logout

`POST /auth/logout` deletes the session row and clears the cookie, repeating every attribute (`Domain` in particular) so a domain-scoped cookie does not survive.

```bash
curl -sv -X POST http://localhost:8080/auth/logout -H 'Origin: http://localhost:8080' 2>&1 | tr -d '\r' | grep -E '^< (HTTP|location|set-cookie)'
```

```output
< HTTP/1.1 303 See Other
< location: /
< set-cookie: session=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0
```
