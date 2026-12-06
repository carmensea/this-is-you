"""The service really listening on a unix socket, in a subprocess, with fictional data only."""
from __future__ import annotations

import os
import socket
import stat
import subprocess
import sys
import time
from pathlib import Path

import httpx
import pytest

from this_is_you import listen
from this_is_you.config import Settings, UnsafeConfiguration, load_settings, validate
from this_is_you.main import create_app
from fastapi.testclient import TestClient

from .conftest import CLIENT_HEADERS

ORIGIN = "https://voyager.example.ts.net:8450"
HOST = "voyager.example.ts.net:8450"
# What tailscaled sends to a unix-socket backend: Host is rewritten to localhost, the browser's authority moves to X-Forwarded-Host.
PROXIED = {"host": "localhost", "x-forwarded-host": HOST, "x-forwarded-proto": "https"}


def _env(tmp_path: Path, sock: Path, **extra) -> dict:
    return {**os.environ, "THIS_IS_YOU_DATA_DIR": str(tmp_path / "data"), "THIS_IS_YOU_SOCKET": str(sock), "THIS_IS_YOU_PUBLIC_ORIGIN": ORIGIN, "THIS_IS_YOU_ALLOWED_LOGINS": "ann@example.com", **extra}


def _start(tmp_path: Path, **extra):
    run = tmp_path / "run"
    run.mkdir(mode=0o700)
    sock = run / "app.sock"
    process = subprocess.Popen([sys.executable, "-I", "-m", "this_is_you"], env=_env(tmp_path, sock, **extra), stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    for _ in range(100):
        if sock.exists() or process.poll() is not None:
            break
        time.sleep(0.1)
    return process, sock


def _stop(process) -> None:
    process.terminate()
    process.wait(10)


def _client(sock: Path, login: str | None = "ann@example.com") -> httpx.Client:
    """Behind the socket the allowlist is always on, so by default this acts as an allowed tailnet login."""
    headers = {"tailscale-user-login": login} if login else {}
    return httpx.Client(transport=httpx.HTTPTransport(uds=str(sock)), base_url="http://x", timeout=10, headers=headers)


@pytest.fixture
def served(tmp_path):
    process, sock = _start(tmp_path)
    yield sock
    _stop(process)


@pytest.fixture
def served_allowlist(tmp_path):
    process, sock = _start(tmp_path, THIS_IS_YOU_ALLOWED_LOGINS="Ann@example.com, bob@example.com")
    yield sock
    _stop(process)


def test_normal_request_and_socket_mode(served):
    assert stat.S_IMODE(served.stat().st_mode) == 0o660
    with _client(served) as c:
        assert c.get("/api/status", headers=PROXIED).status_code == 200
        assert c.get("/api/documents", headers=PROXIED).status_code == 401  # Allowed through, then asks for sign-in.


def test_wrong_forwarded_host_refused(served):
    with _client(served) as c:
        assert c.get("/api/documents", headers={**PROXIED, "x-forwarded-host": "evil.example"}).status_code == 403
        assert c.get("/api/documents", headers={**PROXIED, "x-forwarded-host": "voyager.example.ts.net"}).status_code == 403  # Right name, missing port.
        assert c.get("/api/documents", headers={**PROXIED, "x-forwarded-host": "voyager.example.ts.net:8451"}).status_code == 403


def test_right_authority_but_no_forwarded_host_refused(served):
    with _client(served) as c:
        assert c.get("/api/documents", headers={"host": HOST}).status_code == 403  # Not what tailscaled sends.
        assert c.get("/api/documents", headers={"host": "localhost"}).status_code == 403
        assert c.get("/", headers={"host": "localhost"}).status_code == 403
        assert c.post("/api/auth/login", headers={"host": "localhost", **CLIENT_HEADERS}, json={"passphrase": "x"}).status_code == 403


def test_host_must_be_localhost_even_with_the_right_forwarded_host(served):
    with _client(served) as c:
        for host in (HOST, "evil.example", "localhost:8450", "127.0.0.1"):
            assert c.get("/api/documents", headers={**PROXIED, "host": host}).status_code == 403
        assert c.get("/api/status", headers={**PROXIED, "host": HOST}).status_code == 403


def test_default_https_port_in_forwarded_host_is_handled_as_before(tmp_path):
    process, sock = _start(tmp_path, THIS_IS_YOU_PUBLIC_ORIGIN="https://voyager.example.ts.net")
    try:
        with _client(sock) as c:
            ok = {**PROXIED, "x-forwarded-host": "voyager.example.ts.net:443"}
            assert c.get("/api/documents", headers=ok).status_code == 401
            assert c.get("/api/documents", headers={**ok, "x-forwarded-host": "voyager.example.ts.net"}).status_code == 401
            assert c.get("/api/documents", headers={**ok, "x-forwarded-host": HOST}).status_code == 403
    finally:
        _stop(process)


def test_the_app_page_and_sign_in_work_through_the_proxy_headers(served):
    with _client(served) as c:
        assert c.post("/api/auth/login", headers={**PROXIED, **CLIENT_HEADERS, "origin": ORIGIN}, json={"passphrase": "x"}).status_code != 403


def test_forwarded_host_is_ignored_over_tcp(data_dir):
    dev = TestClient(create_app(Settings(data_dir=data_dir)), base_url="http://localhost", client=("127.0.0.1", 5))
    assert dev.get("/api/documents", headers={"x-forwarded-host": "evil.example"}).status_code == 401  # Not consulted.
    assert TestClient(create_app(Settings(data_dir=data_dir)), base_url="http://evil.example", client=("127.0.0.1", 5)).get("/api/documents", headers={"x-forwarded-host": "localhost"}).status_code == 403
    prod = TestClient(create_app(Settings(data_dir=data_dir, public_origin=ORIGIN)), base_url="https://evil.example", client=("127.0.0.1", 5))
    assert prod.get("/api/documents", headers={"x-forwarded-host": HOST}).status_code == 403
    right = TestClient(create_app(Settings(data_dir=data_dir, public_origin=ORIGIN)), base_url=f"https://{HOST}", client=("127.0.0.1", 5))
    assert right.get("/api/documents", headers={"x-forwarded-host": "evil.example"}).status_code == 401


def test_wrong_origin_refused(served):
    with _client(served) as c:
        assert c.get("/api/documents", headers={**PROXIED, "origin": "https://evil.example"}).status_code == 403
        assert c.get("/api/documents", headers={**PROXIED, "origin": ORIGIN}).status_code == 401


def test_missing_custom_header_on_post_refused(served):
    with _client(served) as c:
        assert c.post("/api/auth/login", headers=PROXIED, json={"passphrase": "x"}).status_code == 403
        assert c.post("/api/auth/login", headers={**PROXIED, **CLIENT_HEADERS}, json={"passphrase": "x"}).status_code != 403


def test_healthcheck_command_over_the_socket(served, tmp_path):
    env = _env(tmp_path, served)
    assert subprocess.run([sys.executable, "-I", "-m", "this_is_you", "healthcheck"], env=env).returncode == 0
    env["THIS_IS_YOU_SOCKET"] = str(tmp_path / "nothing.sock")
    assert subprocess.run([sys.executable, "-I", "-m", "this_is_you", "healthcheck"], env=env).returncode == 1


def test_allowlist(served_allowlist):
    with _client(served_allowlist, login=None) as c:
        h = PROXIED
        assert c.get("/api/documents", headers=h).status_code == 403
        assert c.get("/api/documents", headers={**h, "tailscale-user-login": "eve@example.com"}).status_code == 403
        assert c.get("/api/documents", headers={**h, "tailscale-user-login": "ANN@example.com"}).status_code == 401
        # The health check is exempt.
        assert c.get("/api/status", headers={"host": "localhost"}).status_code == 200
        assert c.get("/api/status", headers={**h, "x-forwarded-host": "evil.example"}).status_code == 403


def test_too_open_parent_refused(tmp_path):
    run = tmp_path / "run"
    run.mkdir()
    run.chmod(0o750)
    result = subprocess.run([sys.executable, "-I", "-m", "this_is_you"], env=_env(tmp_path, run / "app.sock"), capture_output=True, text=True, timeout=30)
    assert result.returncode != 0 and "open to other accounts" in result.stderr
    assert not (run / "app.sock").exists()


def test_stale_socket_replaced_but_other_files_kept(tmp_path):
    run = tmp_path / "run"
    run.mkdir(mode=0o700)
    path = run / "app.sock"
    old = socket.socket(socket.AF_UNIX)
    old.bind(str(path))
    old.close()
    listen.bind(path).close()
    assert stat.S_IMODE(path.stat().st_mode) == 0o660
    path.unlink()
    path.write_text("not a socket")
    with pytest.raises(listen.SocketProblem):
        listen.bind(path)
    assert path.read_text() == "not a socket"


def test_umask_restored_after_bind(tmp_path):
    (tmp_path / "r").mkdir(mode=0o700)
    before = os.umask(0o077)
    try:
        listen.bind(tmp_path / "r" / "s").close()
        assert os.umask(0o077) == 0o077
    finally:
        os.umask(before)


def test_tcp_mode_still_requires_loopback(data_dir):
    app = create_app(Settings(data_dir=data_dir))
    assert TestClient(app, base_url="http://localhost", client=("10.0.0.5", 1)).get("/api/documents").status_code == 403
    assert TestClient(app, base_url="http://localhost", client=None).get("/api/documents").status_code == 403


def test_socket_settings_validation(data_dir):
    with pytest.raises(UnsafeConfiguration):
        validate(Settings(data_dir=data_dir, socket=Path("relative.sock")))
    with pytest.raises(UnsafeConfiguration):
        validate(Settings(data_dir=data_dir, allowed_logins=frozenset({"a@b.c"})))
    s = load_settings({"THIS_IS_YOU_DATA_DIR": str(data_dir), "THIS_IS_YOU_SOCKET": "/run/x/app.sock", "THIS_IS_YOU_PUBLIC_ORIGIN": ORIGIN, "THIS_IS_YOU_ALLOWED_LOGINS": " A@x.io,b@x.io,"})
    assert s.allowed_logins == {"a@x.io", "b@x.io"} and s.public_host == HOST


@pytest.mark.parametrize("raw", [",", " , ", ",,,", " ", "a b@x.io", "a@x.io,bad login", "a\x01@x.io"])
def test_a_set_but_unusable_login_allowlist_refuses_startup(tmp_path, raw):
    data_dir = tmp_path / "d"
    data_dir.mkdir()
    env = {"THIS_IS_YOU_DATA_DIR": str(data_dir), "THIS_IS_YOU_SOCKET": "/run/x/app.sock", "THIS_IS_YOU_PUBLIC_ORIGIN": ORIGIN, "THIS_IS_YOU_ALLOWED_LOGINS": raw}
    with pytest.raises(UnsafeConfiguration):
        load_settings(env)


def test_production_socket_mode_refuses_to_start_without_an_allowlist(tmp_path):
    env = {"THIS_IS_YOU_DATA_DIR": str(tmp_path / "data"), "THIS_IS_YOU_SOCKET": "/run/x/app.sock", "THIS_IS_YOU_PUBLIC_ORIGIN": ORIGIN}
    with pytest.raises(UnsafeConfiguration, match="ALLOWED_LOGINS is required"):
        load_settings(env)
