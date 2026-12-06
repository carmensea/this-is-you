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
        assert c.get("/api/status", headers={"host": HOST}).status_code == 200
        assert c.get("/api/documents", headers={"host": HOST}).status_code == 401  # Allowed through, then asks for sign-in.


def test_wrong_host_refused(served):
    with _client(served) as c:
        assert c.get("/api/documents", headers={"host": "evil.example"}).status_code == 403
        assert c.get("/api/documents", headers={"host": "voyager.example.ts.net"}).status_code == 403  # Right name, missing port.


def test_wrong_origin_refused(served):
    with _client(served) as c:
        assert c.get("/api/documents", headers={"host": HOST, "origin": "https://evil.example"}).status_code == 403
        assert c.get("/api/documents", headers={"host": HOST, "origin": ORIGIN}).status_code == 401


def test_missing_custom_header_on_post_refused(served):
    with _client(served) as c:
        assert c.post("/api/auth/login", headers={"host": HOST}, json={"passphrase": "x"}).status_code == 403
        assert c.post("/api/auth/login", headers={"host": HOST, **CLIENT_HEADERS}, json={"passphrase": "x"}).status_code != 403


def test_healthcheck_command_over_the_socket(served, tmp_path):
    env = _env(tmp_path, served)
    assert subprocess.run([sys.executable, "-I", "-m", "this_is_you", "healthcheck"], env=env).returncode == 0
    env["THIS_IS_YOU_SOCKET"] = str(tmp_path / "nothing.sock")
    assert subprocess.run([sys.executable, "-I", "-m", "this_is_you", "healthcheck"], env=env).returncode == 1


def test_allowlist(served_allowlist):
    with _client(served_allowlist, login=None) as c:
        h = {"host": HOST}
        assert c.get("/api/documents", headers=h).status_code == 403
        assert c.get("/api/documents", headers={**h, "tailscale-user-login": "eve@example.com"}).status_code == 403
        assert c.get("/api/documents", headers={**h, "tailscale-user-login": "ANN@example.com"}).status_code == 401
        # The health check is exempt.
        assert c.get("/api/status", headers={"host": "localhost"}).status_code == 200
        assert c.get("/api/status", headers=h).status_code == 403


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
