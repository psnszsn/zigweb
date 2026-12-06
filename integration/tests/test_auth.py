import os
import socket
import urllib.parse
from playwright.sync_api import expect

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


def test_signed_in_post_with_expect_continue_does_not_crash(auth_page):
    page = auth_page

    page.click("#btn-register")
    page.wait_for_selector("#btn-register", state="detached")
    page.click("#btn-login")
    expect(page.locator('a[href="/notes"]')).to_be_visible()
    session = next(c for c in page.context.cookies() if c["name"] == "session")

    body = b"content=hello"
    url = urllib.parse.urlsplit(BASE_URL)
    with socket.create_connection((url.hostname, url.port), timeout=5) as sock:
        sock.sendall(
            f"POST /notes/add HTTP/1.1\r\nHost: {url.netloc}\r\n"
            f"Cookie: session={session['value']}\r\n"
            "Content-Type: application/x-www-form-urlencoded\r\n"
            f"Content-Length: {len(body)}\r\nExpect: 100-continue\r\n\r\n".encode()
        )
        interim = sock.recv(4096)
        assert interim.startswith(b"HTTP/1.1 100 Continue"), interim
        sock.sendall(body)
        assert sock.recv(4096).startswith(b"HTTP/1.1 "), "no final response"

    page.goto(BASE_URL + "/")
    expect(page.locator('a[href="/notes"]')).to_be_visible()
