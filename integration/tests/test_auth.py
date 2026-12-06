import http.client
import os
import socket
import threading
import urllib.parse
from playwright.sync_api import expect

from conftest import AUTHENTICATOR, new_auth_page

BASE_URL = os.environ.get("BASE_URL", "http://localhost:8080")


def test_register_and_login(auth_page):
    page = auth_page

    # Register a new credential
    page.click("#btn-register")
    page.wait_for_selector("#btn-register", state="detached")

    # Verify credential was created
    creds = page.auth_cdp.send(
        "WebAuthn.getCredentials", {"authenticatorId": page.auth_id}
    )
    assert len(creds["credentials"]) == 1

    # Login with that credential
    page.click("#btn-login")
    page.wait_for_url(BASE_URL + "/")

    # Should be authenticated
    expect(page.locator('a[href="/notes"]')).to_be_visible()

    # Both ceremonies cleared their challenge cookies.
    names = {c["name"] for c in page.context.cookies()}
    assert not names & {"webauthn_create", "webauthn_get"}, names


def test_login_without_credential_fails(auth_page):
    page = auth_page

    # Try to login without registering first — should stay unauthenticated
    page.click("#btn-login")
    page.wait_for_timeout(1000)

    expect(page.locator("#btn-login")).to_be_visible()


def test_logout_clears_session(auth_page):
    page = auth_page

    # Register + login
    page.click("#btn-register")
    page.wait_for_selector("#btn-register", state="detached")
    page.click("#btn-login")
    page.wait_for_url(BASE_URL + "/")
    expect(page.locator('a[href="/notes"]')).to_be_visible()

    session = next(c for c in page.context.cookies() if c["name"] == "session")

    # Logout
    page.click("#btn-logout")
    expect(page.locator("#btn-login")).to_be_visible()

    # The old token no longer authenticates, even if replayed
    page.context.add_cookies([session])
    page.goto(BASE_URL + "/notes")
    page.wait_for_url(BASE_URL + "/")
    expect(page.locator("#btn-login")).to_be_visible()


def test_session_persists_across_navigation(auth_page):
    page = auth_page

    # Register + login
    page.click("#btn-register")
    page.wait_for_selector("#btn-register", state="detached")
    page.click("#btn-login")
    page.wait_for_url(BASE_URL + "/")

    # Navigate to notes and back
    page.click('a[href="/notes"]')
    page.wait_for_url(BASE_URL + "/notes")
    page.click('a[href="/"]')
    page.wait_for_url(BASE_URL + "/")

    # Still authenticated
    expect(page.locator('a[href="/notes"]')).to_be_visible()


def test_cross_origin_logout_keeps_session(auth_page):
    page = auth_page

    page.click("#btn-register")
    page.wait_for_selector("#btn-register", state="detached")
    page.click("#btn-login")
    expect(page.locator('a[href="/notes"]')).to_be_visible()

    resp = page.request.post(BASE_URL + "/auth/logout", headers={"Origin": "https://evil.example"})
    assert resp.status == 403

    page.goto(BASE_URL + "/notes")
    page.wait_for_url(BASE_URL + "/notes")


def sign_in(page):
    page.click("#btn-register")
    page.wait_for_selector("#btn-register", state="detached")
    page.click("#btn-login")
    expect(page.locator('a[href="/notes"]')).to_be_visible()
    return next(c for c in page.context.cookies() if c["name"] == "session")["value"]


def test_added_passkey_signs_in_as_the_same_user(auth_page):
    page = auth_page
    sign_in(page)
    assert page.request.post(BASE_URL + "/notes/add", form={"content": "kept-note"}).ok

    # Swap in a second authenticator and add its passkey while signed in.
    cdp = page.auth_cdp
    cdp.send("WebAuthn.removeVirtualAuthenticator", {"authenticatorId": page.auth_id})
    second = cdp.send("WebAuthn.addVirtualAuthenticator", {"options": AUTHENTICATOR})["authenticatorId"]
    with page.expect_event("dialog") as dialog:
        page.click("#btn-add-passkey")
    assert dialog.value.message == "Passkey added"
    dialog.value.accept()
    assert len(cdp.send("WebAuthn.getCredentials", {"authenticatorId": second})["credentials"]) == 1

    # Signing in with only the new passkey reaches the same notes.
    page.click("#btn-logout")
    page.click("#btn-login")
    expect(page.locator('a[href="/notes"]')).to_be_visible()
    page.goto(BASE_URL + "/notes")
    expect(page.get_by_text("kept-note")).to_be_visible()


def read_head(sock, buffered=b""):
    """Reads one response head through its blank line; returns (head, rest)."""
    while b"\r\n\r\n" not in buffered:
        data = sock.recv(4096)
        assert data, f"closed mid-head: {buffered!r}"
        buffered += data
    head, _, rest = buffered.partition(b"\r\n\r\n")
    return head, rest


def test_signed_in_post_with_expect_continue_does_not_crash(auth_page):
    page = auth_page
    session = sign_in(page)

    body = b"content=hello"
    url = urllib.parse.urlsplit(BASE_URL)
    with socket.create_connection((url.hostname, url.port), timeout=5) as sock:
        sock.sendall(
            f"POST /notes/add HTTP/1.1\r\nHost: {url.netloc}\r\n"
            f"Cookie: session={session}\r\n"
            "Content-Type: application/x-www-form-urlencoded\r\n"
            f"Content-Length: {len(body)}\r\nExpect: 100-continue\r\n\r\n".encode()
        )
        interim, rest = read_head(sock)
        assert interim == b"HTTP/1.1 100 Continue", interim
        sock.sendall(body)
        final, _ = read_head(sock, rest)
        lines = final.split(b"\r\n")
        assert lines[0] == b"HTTP/1.1 303 See Other", final
        assert b"location: /notes" in [line.lower() for line in lines], final

    page.goto(BASE_URL + "/notes")
    expect(page.get_by_text("hello")).to_be_visible()


def test_signed_in_truncated_body_does_not_crash(auth_page):
    # The toggle handler answers without reading the body; draining one that
    # ends early used to trip a std.http assert and take the server down.
    page = auth_page
    session = sign_in(page)

    url = urllib.parse.urlsplit(BASE_URL)
    with socket.create_connection((url.hostname, url.port), timeout=5) as sock:
        sock.sendall(
            f"POST /notes/1/toggle HTTP/1.1\r\nHost: {url.netloc}\r\n"
            f"Cookie: session={session}\r\nContent-Length: 100\r\n\r\nabc".encode()
        )
        sock.shutdown(socket.SHUT_WR)
        received = b""
        while data := sock.recv(4096):
            received += data
    assert received.startswith(b"HTTP/1.1 "), received

    page.goto(BASE_URL + "/")
    expect(page.locator('a[href="/notes"]')).to_be_visible()


def test_signed_in_unframed_post_gets_a_response(auth_page):
    # No Content-Length or Transfer-Encoding: std would read the body until
    # the client closes, so the handler must answer without waiting for it.
    session = sign_in(auth_page)

    url = urllib.parse.urlsplit(BASE_URL)
    with socket.create_connection((url.hostname, url.port), timeout=5) as sock:
        sock.sendall(
            f"POST /notes/add HTTP/1.1\r\nHost: {url.netloc}\r\n"
            f"Cookie: session={session}\r\n\r\n".encode()
        )
        received = b""
        while b"\r\n\r\n" not in received:
            data = sock.recv(4096)
            assert data, received
            received += data
    assert received.startswith(b"HTTP/1.1 411 "), received


def test_concurrent_requests_never_cross_users(browser):
    # Concurrent requests each use their own pooled connection and prepared
    # statements. Sharing one let a request read another's bound session
    # (serving one user's notes to another) and eventually crash the server.
    url = urllib.parse.urlsplit(BASE_URL)
    users = {}
    for name in ("alice", "bob"):
        page = new_auth_page(browser)
        try:
            session = sign_in(page)
        finally:
            page.context.close()
        note = f"{name}-{session[:8]}"
        conn = http.client.HTTPConnection(url.hostname, url.port, timeout=5)
        conn.request(
            "POST",
            "/notes/add",
            f"content={note}",
            {"Cookie": f"session={session}", "Content-Type": "application/x-www-form-urlencoded"},
        )
        assert conn.getresponse().status == 303
        conn.close()
        users[name] = (session, note)

    failures = []
    lock = threading.Lock()

    def fetch(name, other):
        session, mine = users[name]
        theirs = users[other][1]
        for _ in range(100):
            conn = http.client.HTTPConnection(url.hostname, url.port, timeout=5)
            try:
                conn.request("GET", "/notes", headers={"Cookie": f"session={session}"})
                resp = conn.getresponse()
                body = resp.read().decode()
            except Exception as err:  # any failure, not just OSError, must fail the test
                with lock:
                    failures.append((name, repr(err)))
                return
            finally:
                conn.close()
            if resp.status != 200 or mine not in body or theirs in body:
                with lock:
                    failures.append((name, resp.status, theirs in body))

    threads = [
        threading.Thread(target=fetch, args=pair)
        for pair in [("alice", "bob"), ("bob", "alice")] * 12
    ]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert not failures, failures[:5]
