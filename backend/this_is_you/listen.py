"""Listening on a unix socket: who may reach it is decided by file permissions, so they are set up carefully here."""
from __future__ import annotations

import http.client
import os
import socket
import stat
from pathlib import Path

SOCKET_MODE = 0o660


class SocketProblem(Exception):
    pass


def check_parent(path: Path) -> None:
    """The folder holding the socket is the real protection. Deployment makes it private; this refuses to run if it is not."""
    try:
        mode = stat.S_IMODE(path.parent.stat().st_mode)
    except OSError:
        raise SocketProblem(f"The folder for the socket, {path.parent}, does not exist. Create it first, private to the service, with chmod 700.") from None
    if mode & 0o077:
        raise SocketProblem(f"Refusing to listen: {path.parent} is open to other accounts (mode {mode:03o}). Run chmod 700 on it.")


def _remove_stale(path: Path) -> None:
    try:
        info = path.lstat()
    except FileNotFoundError:
        return
    if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.getuid():
        raise SocketProblem(f"Refusing to replace {path}: it is not a socket made by this account.")
    path.unlink()


def bind(path: Path) -> socket.socket:
    """A listening socket that was never reachable by anyone beyond its owner and group, not even for an instant."""
    check_parent(path)
    _remove_stale(path)
    previous = os.umask(0o777 & ~SOCKET_MODE)  # 0o117: created as 0660, never wider.
    try:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.bind(str(path))
    finally:
        os.umask(previous)
    sock.listen(128)
    return sock


class _UnixConnection(http.client.HTTPConnection):
    def __init__(self, path: str, timeout: float) -> None:
        super().__init__("localhost", timeout=timeout)
        self._path = path

    def connect(self) -> None:
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self._path)


def healthy(socket_path: str | None, port: int = 8000) -> bool:
    """For a container health check. Asks for the status page by a name the Host check always allows."""
    try:
        connection = _UnixConnection(socket_path, 5) if socket_path else http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        connection.request("GET", "/api/status", headers={"Host": "localhost"})
        return connection.getresponse().status == 200
    except OSError:
        return False
