"""HTTP-level checks on the auth endpoints that a browser never exercises:
forged ceremonies, unusual framing, and cross-site requests. Each test also
confirms the server is still up afterwards, since the failures these guard
against used to abort the process."""

import base64
import hashlib
import http.client
import json
import os
import secrets
import socket
import urllib.parse

BASE_URL = os.environ.get("BASE_URL", "http://localhost:8080")
RP_ID = os.environ.get("RP_ID", "localhost")
_url = urllib.parse.urlsplit(BASE_URL)

# The P-256 generator: a valid public key no authenticator is needed for.
P256_GX = bytes.fromhex("6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296")
P256_GY = bytes.fromhex("4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5")


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def cbor(value) -> bytes:
    def head(major: int, n: int) -> bytes:
        if n < 24:
            return bytes([major << 5 | n])
        if n < 256:
            return bytes([major << 5 | 24, n])
        return bytes([major << 5 | 25]) + n.to_bytes(2, "big")

    if isinstance(value, int):
        return head(0, value) if value >= 0 else head(1, -1 - value)
    if isinstance(value, bytes):
        return head(2, len(value)) + value
    if isinstance(value, str):
        raw = value.encode()
        return head(3, len(raw)) + raw
    if isinstance(value, list):
        return head(4, len(value)) + b"".join(cbor(v) for v in value)
    if isinstance(value, dict):
        return head(5, len(value)) + b"".join(cbor(k) + cbor(v) for k, v in value.items())
    raise TypeError(type(value))


def request(method, path, body=None, headers=None):
    conn = http.client.HTTPConnection(_url.hostname, _url.port, timeout=5)
    try:
        conn.request(method, path, body=body, headers=headers or {})
        resp = conn.getresponse()
        return resp.status, resp.read()
    finally:
        conn.close()


def raw_exchange(*chunks, wait_for=None, until=None):
    """Sends raw bytes and returns everything the server writes before it
    closes the connection, or until `until` arrives. With `wait_for`, sends
    the first chunk, reads until that marker arrives, then sends the rest."""
    with socket.create_connection((_url.hostname, _url.port), timeout=5) as sock:
        received = b""
        sock.sendall(chunks[0])
        if wait_for is not None:
            while wait_for not in received:
                data = sock.recv(4096)
                assert data, f"closed before {wait_for!r}: {received!r}"
                received += data
        for chunk in chunks[1:]:
            sock.sendall(chunk)
        while True:
            try:
                data = sock.recv(4096)
            except socket.timeout:
                raise AssertionError(f"connection left open after: {received!r}")
            if not data:
                return received
            received += data
            if until is not None and until in received:
                return received


def status_lines(response: bytes):
    return [line for line in response.split(b"\r\n") if line.startswith(b"HTTP/1.1 ")]


def assert_alive():
    status, _ = request("GET", "/")
    assert status == 200


def json_post(path, payload, origin=BASE_URL, cookie=None):
    headers = {"Content-Type": "application/json"}
    if origin is not None:
        headers["Origin"] = origin
    if cookie is not None:
        headers["Cookie"] = cookie
    return request("POST", path, json.dumps(payload), headers)


def fetch_challenge(path):
    """GETs a challenge endpoint. Returns its options and the `Set-Cookie`
    header that binds the challenge to the caller."""
    conn = http.client.HTTPConnection(_url.hostname, _url.port, timeout=5)
    try:
        conn.request("GET", path)
        resp = conn.getresponse()
        assert resp.status == 200
        assert resp.getheader("Cache-Control") == "no-store"
        return json.loads(resp.read()), resp.getheader("Set-Cookie")
    finally:
        conn.close()


def cookie_pair(set_cookie: str) -> str:
    return set_cookie.split(";")[0]


def forged_registration(cred_id: bytes, fmt="none", att_stmt=None, extra=None):
    """A registration payload signed for no authenticator, and the cookie
    its challenge was issued with."""
    options, set_cookie = fetch_challenge("/auth/register-challenge")
    challenge = options["challenge"]

    client_data = json.dumps(
        {"type": "webauthn.create", "challenge": challenge, "origin": BASE_URL}
    ).encode()
    cose_key = cbor({1: 2, 3: -7, -1: 1, -2: P256_GX, -3: P256_GY})
    auth_data = (
        hashlib.sha256(RP_ID.encode()).digest()
        + bytes([0x41])  # UP | AT
        + (0).to_bytes(4, "big")  # signCount
        + bytes(16)  # aaguid
        + len(cred_id).to_bytes(2, "big")
        + cred_id
        + cose_key
    )
    attestation = cbor({"fmt": fmt, "attStmt": {} if att_stmt is None else att_stmt, "authData": auth_data, **(extra or {})})
    return {
        "id": b64url(cred_id),
        "clientDataJSON": b64url(client_data),
        "attestationObject": b64url(attestation),
    }, cookie_pair(set_cookie)


def register(cred_id: bytes, **kwargs):
    payload, cookie = forged_registration(cred_id, **kwargs)
    return json_post("/auth/register", payload, cookie=cookie)


def test_register_challenge_names_rp_id():
    options, _ = fetch_challenge("/auth/register-challenge")
    assert options["rp"]["id"] == RP_ID
    assert options["attestation"] == "none"


def test_challenge_cookies_are_short_lived_and_http_only():
    for path, name in (
        ("/auth/register-challenge", "webauthn_create"),
        ("/auth/login-challenge", "webauthn_get"),
    ):
        _, set_cookie = fetch_challenge(path)
        attrs = [a.strip() for a in set_cookie.split(";")]
        assert attrs[0].startswith(name + "="), set_cookie
        assert {"HttpOnly", "SameSite=Strict", "Path=/", "Max-Age=300"} <= set(attrs[1:]), set_cookie


def test_registration_needs_its_challenge_cookie():
    payload, cookie = forged_registration(secrets.token_bytes(16))
    name, value = cookie.split("=", 1)
    flipped = value[:-2] + ("A" if value[-2] != "A" else "B") + value[-1]
    _, login_set_cookie = fetch_challenge("/auth/login-challenge")
    for wrong in (
        None,  # no cookie
        f"{name}={flipped}",  # tampered state
        f"webauthn_get={value}",  # the right state under the login cookie's name
        cookie_pair(login_set_cookie),  # another ceremony's cookie
        cookie_pair(forged_registration(secrets.token_bytes(16))[1]),  # another challenge's cookie
    ):
        status, body = json_post("/auth/register", payload, cookie=wrong)
        assert (status, body) == (400, b"Unknown challenge"), wrong
    status, body = json_post("/auth/register", payload, cookie=cookie)
    assert status == 200, body


def test_login_needs_its_challenge_cookie():
    options, set_cookie = fetch_challenge("/auth/login-challenge")
    client_data = json.dumps(
        {"type": "webauthn.get", "challenge": options["challenge"], "origin": BASE_URL}
    ).encode()
    payload = {
        "id": b64url(b"\x01" * 16),
        "clientDataJSON": b64url(client_data),
        "authenticatorData": b64url(hashlib.sha256(RP_ID.encode()).digest() + bytes([0x01]) + bytes(4)),
        "signature": b64url(b"not a DER signature"),
    }
    _, register_set_cookie = fetch_challenge("/auth/register-challenge")
    name, value = cookie_pair(set_cookie).split("=", 1)
    for wrong in (None, f"webauthn_create={value}", cookie_pair(register_set_cookie)):
        status, body = json_post("/auth/login", payload, cookie=wrong)
        assert (status, body) == (400, b"Unknown challenge"), wrong
    # With its cookie, the request gets past the challenge to signature parsing.
    status, body = json_post("/auth/login", payload, cookie=cookie_pair(set_cookie))
    assert (status, body) == (400, b"Invalid signature format")


def test_unknown_attestation_fields_are_skipped():
    nested = 0
    for _ in range(100):
        nested = [nested]
    status, body = register(secrets.token_bytes(16), extra={"x": nested})
    assert status == 200, body
    assert_alive()


def test_successful_registration_clears_the_challenge_cookie():
    payload, cookie = forged_registration(secrets.token_bytes(16))
    conn = http.client.HTTPConnection(_url.hostname, _url.port, timeout=5)
    try:
        conn.request("POST", "/auth/register", json.dumps(payload), {
            "Content-Type": "application/json", "Origin": BASE_URL, "Cookie": cookie,
        })
        resp = conn.getresponse()
        assert resp.status == 200
        cleared = resp.getheader("Set-Cookie")
    finally:
        conn.close()
    assert cleared.startswith("webauthn_create=;") and "Max-Age=0" in cleared, cleared


def test_only_none_attestation_is_accepted():
    for kwargs in (
        {"fmt": "packed"},
        {"fmt": "packed", "att_stmt": {"alg": -7, "sig": b"\x30"}},
        {"att_stmt": {"alg": -7}},
    ):
        status, body = register(secrets.token_bytes(16), **kwargs)
        assert (status, body) == (400, b"Unsupported attestation format"), kwargs
    assert_alive()


def test_duplicate_credential_is_a_conflict_not_a_crash():
    cred_id = secrets.token_bytes(16)
    status, _ = register(cred_id)
    assert status == 200

    status, body = register(cred_id)
    assert status == 409, body
    assert_alive()


def test_overlong_credential_id_is_rejected():
    status, body = register(secrets.token_bytes(1024))
    assert (status, body) == (400, b"Invalid credential ID length")
    assert_alive()


def test_longest_credential_id_registers_and_reaches_login_verification():
    cred_id = secrets.token_bytes(1023)
    status, body = register(cred_id)
    assert status == 200, body

    options, set_cookie = fetch_challenge("/auth/login-challenge")
    challenge = options["challenge"]
    client_data = json.dumps(
        {"type": "webauthn.get", "challenge": challenge, "origin": BASE_URL}
    ).encode()
    auth_data = hashlib.sha256(RP_ID.encode()).digest() + bytes([0x01]) + bytes(4)
    status, body = json_post("/auth/login", {
        "id": b64url(cred_id),
        "clientDataJSON": b64url(client_data),
        "authenticatorData": b64url(auth_data),
        "signature": b64url(b"not a DER signature"),
    }, cookie=cookie_pair(set_cookie))
    # Past the credential ID limit and on to signature parsing.
    assert (status, body) == (400, b"Invalid signature format")


def register_with_expect(expect: str):
    payload, cookie = forged_registration(secrets.token_bytes(16))
    body = json.dumps(payload).encode()
    head = (
        "POST /auth/register HTTP/1.1\r\n"
        f"Host: {_url.netloc}\r\n"
        f"Origin: {BASE_URL}\r\n"
        f"Cookie: {cookie}\r\n"
        "Content-Type: application/json\r\n"
        f"Content-Length: {len(body)}\r\n"
        f"Expect: {expect}\r\n\r\n"
    ).encode()
    # The body goes out only once the interim response has arrived, as a
    # waiting client would send it.
    return raw_exchange(head, body, wait_for=b"\r\n\r\n", until=b'{"ok":true}')


def test_expect_100_continue_is_honoured():
    for expect in ("100-continue", "100-Continue"):
        response = register_with_expect(expect)
        assert status_lines(response) == [b"HTTP/1.1 100 Continue", b"HTTP/1.1 200 OK"], response
    assert_alive()


def test_unsupported_expect_is_rejected():
    for method, path, body in (
        ("POST", "/auth/login", "{}"),
        ("POST", "/auth/logout", ""),
        ("GET", "/auth/login-challenge", None),
        ("GET", "/auth/register-challenge", None),
    ):
        headers = {"Content-Type": "application/json", "Origin": BASE_URL, "Expect": "something-else"}
        status, _ = request(method, path, body, headers)
        assert status == 417, (method, path)
    assert_alive()


def test_error_after_reading_body_closes_connection():
    # A complete, well-framed request that fails validation, followed by a
    # second request on the same connection: only the first is answered.
    first = (
        "POST /auth/login HTTP/1.1\r\n"
        f"Host: {_url.netloc}\r\nOrigin: {BASE_URL}\r\n"
        "Content-Type: application/json\r\nContent-Length: 2\r\n\r\n{}"
    ).encode()
    second = f"GET /auth/login-challenge HTTP/1.1\r\nHost: {_url.netloc}\r\n\r\n".encode()
    response = raw_exchange(first + second)
    assert status_lines(response) == [b"HTTP/1.1 400 Bad Request"], response


def test_any_unsupported_expect_line_is_rejected():
    # std.http keeps only the last Expect line; an earlier one still counts.
    raw = (
        f"GET /auth/login-challenge HTTP/1.1\r\nHost: {_url.netloc}\r\n"
        "Expect: something-else\r\nExpect: 100-continue\r\n\r\n"
    ).encode()
    assert status_lines(raw_exchange(raw)) == [b"HTTP/1.1 417 Expectation Failed"]
    assert_alive()


def send_truncated_body(path, origin=True):
    """Declares a 100-byte body, sends 3 bytes, then ends the write side."""
    with socket.create_connection((_url.hostname, _url.port), timeout=5) as sock:
        origin_line = f"Origin: {BASE_URL}\r\n" if origin else ""
        sock.sendall(
            f"POST {path} HTTP/1.1\r\nHost: {_url.netloc}\r\n{origin_line}"
            "Content-Length: 100\r\n\r\nabc".encode()
        )
        sock.shutdown(socket.SHUT_WR)
        received = b""
        while data := sock.recv(4096):
            received += data
        return received


def test_truncated_body_on_unread_routes_does_not_crash():
    # Logout and the unauthenticated redirect both answer without reading the
    # body; draining a body that ends early used to trip a std.http assert.
    assert status_lines(send_truncated_body("/auth/logout")) == [b"HTTP/1.1 303 See Other"]
    assert status_lines(send_truncated_body("/notes/add", origin=False)) == [b"HTTP/1.1 303 See Other"]
    assert_alive()


def test_gate_does_not_invite_a_body_it_will_drop():
    # The unauthenticated redirect leaves the body unread and closes, so it
    # must not send 100 Continue first.
    raw = (
        f"POST /notes/add HTTP/1.1\r\nHost: {_url.netloc}\r\n"
        "Content-Length: 5\r\nExpect: 100-continue\r\n\r\n"
    ).encode()
    assert status_lines(raw_exchange(raw)) == [b"HTTP/1.1 303 See Other"]
    assert_alive()


def test_logout_does_not_invite_a_body_it_will_drop():
    raw = (
        f"POST /auth/logout HTTP/1.1\r\nHost: {_url.netloc}\r\nOrigin: {BASE_URL}\r\n"
        "Content-Length: 5\r\nExpect: 100-continue\r\n\r\n"
    ).encode()
    assert status_lines(raw_exchange(raw)) == [b"HTTP/1.1 303 See Other"]
    assert_alive()


def test_bodiless_post_does_not_crash():
    # No Content-Length and no Transfer-Encoding: unframed, so the server closes.
    conn = http.client.HTTPConnection(_url.hostname, _url.port, timeout=5)
    try:
        conn.putrequest("POST", "/auth/logout", skip_accept_encoding=True)
        conn.putheader("Origin", BASE_URL)
        conn.endheaders()
        assert conn.getresponse().status == 303
    finally:
        conn.close()
    assert_alive()


def test_cross_origin_ceremony_post_is_rejected():
    status, _ = json_post("/auth/login", {}, origin="https://evil.example")
    assert status == 403
    status, _ = json_post("/auth/login", {}, origin=None)
    assert status == 403


def test_form_encoded_ceremony_post_is_rejected():
    status, _ = request(
        "POST",
        "/auth/login",
        '{"id":"x"}',
        {"Content-Type": "text/plain", "Origin": BASE_URL},
    )
    assert status == 415


def test_cross_origin_logout_is_rejected():
    status, _ = request("POST", "/auth/logout", "", {"Origin": "https://evil.example"})
    assert status == 403
