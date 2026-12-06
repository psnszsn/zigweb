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


def assert_alive():
    status, _ = request("GET", "/")
    assert status == 200


def json_post(path, payload, origin=BASE_URL):
    headers = {"Content-Type": "application/json"}
    if origin is not None:
        headers["Origin"] = origin
    return request("POST", path, json.dumps(payload), headers)


def forged_registration(cred_id: bytes) -> dict:
    status, body = request("GET", "/auth/register-challenge")
    assert status == 200
    challenge = json.loads(body)["challenge"]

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
    attestation = cbor({"fmt": "none", "attStmt": {}, "authData": auth_data})
    return {
        "id": b64url(cred_id),
        "clientDataJSON": b64url(client_data),
        "attestationObject": b64url(attestation),
    }


def test_register_challenge_names_rp_id():
    status, body = request("GET", "/auth/register-challenge")
    assert status == 200
    assert json.loads(body)["rp"]["id"] == RP_ID


def test_duplicate_credential_is_a_conflict_not_a_crash():
    cred_id = secrets.token_bytes(16)
    status, _ = json_post("/auth/register", forged_registration(cred_id))
    assert status == 200

    status, body = json_post("/auth/register", forged_registration(cred_id))
    assert status == 409, body
    assert_alive()


def test_overlong_credential_id_is_rejected():
    status, body = json_post("/auth/register", forged_registration(secrets.token_bytes(1024)))
    assert status == 400, body
    assert_alive()


def test_expect_100_continue_is_honoured():
    payload = forged_registration(secrets.token_bytes(16))
    status, body = request(
        "POST",
        "/auth/register",
        json.dumps(payload),
        {"Content-Type": "application/json", "Origin": BASE_URL, "Expect": "100-continue"},
    )
    assert status == 200, body
    assert_alive()


def test_unsupported_expect_is_rejected():
    status, _ = request(
        "POST",
        "/auth/login",
        "{}",
        {"Content-Type": "application/json", "Origin": BASE_URL, "Expect": "something-else"},
    )
    assert status == 417
    assert_alive()


def test_bodiless_post_does_not_crash():
    # No Content-Length and no Transfer-Encoding: an empty body.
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
