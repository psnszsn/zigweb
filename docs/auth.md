# WebAuthn Authentication Flow

*2026-12-06T12:32:17Z by Showboat 0.6.1*
<!-- showboat-id: 8b7fe1e4-5fa6-45f2-9b08-d0ca492309d7 -->

Passwordless authentication using WebAuthn/FIDO2 with ECDSA P-256 (ES256). Challenges live in a bounded in-memory pool (max 64, 5-minute expiry). Sessions are cookie-based, backed by SQLite.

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
grep -n -A8 'qs.insert_credential.run' src/auth.zig
```

```output
234:        qs.insert_credential.run(@src(), db, .{
235-            zqlite.blob(cred_id_bytes),
236-            zqlite.blob(&sec1),
237-        }) catch |err| {
238-            if (err == error.ConstraintUnique) return fail(request, .conflict, "Credential already registered");
239-            log.err("insert credential failed: {s}", .{db.conn.lastError()});
240-            return fail(request, .internal_server_error, "Internal Server Error");
241-        };
242-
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
425:        // Consumed only after the signature verifies, so a failed attempt
426-        // doesn't burn a valid challenge.
427-        if (!auth.consumeChallengeLocked(challenge_raw, io)) {
428-            return fail(request, .bad_request, "Unknown challenge");
429-        }
430-
431-        var token: [16]u8 = undefined;
432-        io.randomSecure(&token) catch |err| switch (err) {
433-            error.Canceled => return error.Canceled,
434-            error.EntropyUnavailable => return fail(request, .service_unavailable, "Entropy unavailable"),
435-        };
436-
437-        qs.insert_session.run(@src(), db, .{
438-            zqlite.blob(&token),
439-            cred_db_id,
```

The session cookie is `HttpOnly; SameSite=Lax; Path=/`, plus `Secure` unless `secure_cookie = false`. With `cookie_domain` set it also carries `Domain=`, which shares the token with every matching subdomain. Combined with open registration, a subdomain gate that only checks for a session admits anyone who registers. Sessions do not yet expire on the server; they last until logout.

## 3. Request checks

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

`Expect: 100-continue` is honoured (in any letter case). Any other expectation gets `417`, before the handler issues a challenge or deletes a session. Framing that std.http would read leniently, or read but never consume, gets `400`, so no body can be parsed as a second request. That covers a `Transfer-Encoding` not ending in a single `chunked`, `Transfer-Encoding` together with `Content-Length`, a `Content-Length` that isn't plain digits, and any body on GET, HEAD or DELETE. Any response sent over an unread body closes the connection instead of draining it, and doesn't send `100 Continue` first. Before closing, the demo's connection loop discards the rest of the upload (`drainBeforeClose`), so a client still sending gets the response instead of a reset. Error responses close too:

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST http://localhost:8080/auth/login -H 'Origin: http://localhost:8080' -H 'Content-Type: application/json' -H 'Expect: something-else' -d '{}'
```

```output
417
```

## 4. Logout

`POST /auth/logout` deletes the session row and clears the cookie, repeating every attribute (`Domain` in particular) so a domain-scoped cookie does not survive.

```bash
curl -sv -X POST http://localhost:8080/auth/logout -H 'Origin: http://localhost:8080' 2>&1 | tr -d '\r' | grep -E '^< (HTTP|location|set-cookie)'
```

```output
< HTTP/1.1 303 See Other
< location: /
< set-cookie: session=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0
```
