"""Every request passes through here. Only this computer, only this app, and only when signed in.

Refusal is the default: a route is open without a session only if it is listed in PUBLIC, so a route added later is
protected without anyone remembering to protect it. docs/threat-model.md explains what each check is for.
"""
from __future__ import annotations

import ipaddress
import json

from fastapi.concurrency import run_in_threadpool
from sqlalchemy.orm import sessionmaker
from starlette.requests import cookie_parser
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from . import auth
from .config import Settings

CLIENT_HEADER = b"x-this-is-you-client"
TAILSCALE_LOGIN_HEADER = b"tailscale-user-login"
FORWARDED_HOST_HEADER = b"x-forwarded-host"
ALLOWED_HOSTS = {"localhost", "127.0.0.1", "[::1]"}
SAFE_METHODS = {"GET", "HEAD", "OPTIONS"}
PUBLIC = {("GET", "/api/status"), ("POST", "/api/auth/login")}
# A provider's sign-in page sends the browser here, from another site and without the session cookie (SameSite=Strict).
# It is proven by its single-use state instead, which only a signed-in start could have made, and it shows nothing.
PROVIDER_RETURN = ("GET", "/api/connections/callback")

_SECURITY_HEADERS = {
    b"content-security-policy": b"default-src 'none'; frame-ancestors 'none'",
    b"x-content-type-options": b"nosniff",
    b"referrer-policy": b"no-referrer",
    b"cross-origin-resource-policy": b"same-origin",
    b"cache-control": b"no-store",
}
# Only for the app's own files: API answers keep the stricter policy above.
_APP_HEADERS = {
    b"content-security-policy": b"default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; font-src 'self'; img-src 'self' data:; connect-src 'self'; frame-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'",
}
_PRODUCTION_HEADERS = {b"strict-transport-security": b"max-age=31536000"}


def _is_loopback(address: str) -> bool:
    try:
        ip = ipaddress.ip_address(address)
    except ValueError:
        return False
    return ip.is_loopback or (getattr(ip, "ipv4_mapped", None) is not None and ip.ipv4_mapped.is_loopback)


def _hostname(host_header: str) -> str:
    return host_header[: host_header.index("]") + 1] if host_header.startswith("[") else host_header.split(":", 1)[0]


def _refusal(scope: Scope, headers: dict[bytes, bytes], settings: Settings) -> str | None:
    # On a unix socket the client has no IP address, and the socket's file permissions decide who can connect at all.
    # Only an app started in socket mode accepts that. Over TCP, in production the proxy shares this service's network
    # and nothing else does, so the proxy is the only loopback client.
    client = scope.get("client")
    if settings.socket is None and (client is None or not _is_loopback(client[0])):
        return "This service only accepts connections from this computer."
    # A Host check defeats DNS rebinding, where a website points its own name at 127.0.0.1.
    host = headers.get(b"host", b"").decode("latin-1")
    forwarded = headers.get(FORWARDED_HOST_HEADER)
    if settings.production and settings.socket is not None:
        # Behind tailscaled's unix-socket proxy the Host it sends is always "localhost", and the authority the browser used
        # is in X-Forwarded-Host. Only that daemon can reach the socket, and it sets the header itself, so it is trusted here
        # and nowhere else: over TCP, X-Forwarded-* is never read.
        if host.lower() != "localhost":
            return "Unrecognized host."
        health_check = scope["method"] == "GET" and scope["path"] == "/api/status" and forwarded is None
        authority = forwarded.decode("latin-1") if forwarded is not None else host
        if not health_check and authority.lower().removesuffix(":443") != settings.public_host:
            return "Unrecognized host."
    else:
        health_check = scope["method"] == "GET" and scope["path"] == "/api/status" and _hostname(host) in ALLOWED_HOSTS
        if settings.production:
            # One exact address, with its port unless that is 443. The container's health check is the only thing that reaches status by another name.
            if host.lower().removesuffix(":443") != settings.public_host and not health_check:
                return "Unrecognized host."
        elif _hostname(host) not in ALLOWED_HOSTS:
            return "Unrecognized host."
    # Same-site is refused too: another app on this machine or a sibling name is still not this app.
    if headers.get(b"sec-fetch-site") in (b"cross-site", b"same-site") and (scope["method"], scope["path"]) != PROVIDER_RETURN:
        return "Requests from other websites are not allowed."
    origin = headers.get(b"origin")
    if origin is not None:
        expected = origin.decode("latin-1") == settings.public_origin if settings.production else origin.decode("latin-1").split("://", 1)[-1] == host
        if not expected:
            return "Requests from other websites are not allowed."
    # A custom header cannot be sent cross-site without a CORS approval this service never gives.
    if scope["method"] not in SAFE_METHODS and CLIENT_HEADER not in headers:
        return "Requests must come from the This Is You app."
    # Tailscale serve states who is calling in these headers. They can be trusted only because the socket is reachable
    # solely by the tailscaled daemon, through filesystem permissions, and tailscaled overwrites any copy a client sends.
    if settings.allowed_logins and settings.production and settings.socket is not None and not health_check:
        if headers.get(TAILSCALE_LOGIN_HEADER, b"").decode("latin-1").strip().lower() not in settings.allowed_logins:
            return "This account is not allowed."
    return None


def _session_token(headers: dict[bytes, bytes], settings: Settings) -> str | None:
    # Cookies ignore ports, so other local apps' cookies arrive here too. This parser tolerates whatever they hold.
    return cookie_parser(headers.get(b"cookie", b"").decode("latin-1")).get(settings.cookie_name)


def _is_app_file(scope: Scope, settings: Settings) -> bool:
    """The built app holds no records: it is what shows the sign-in screen, so it has to load without a session."""
    return settings.web_dir is not None and scope["method"] in ("GET", "HEAD") and (scope["path"] == "/" or scope["path"].startswith("/assets/"))


class LocalOnlyMiddleware:
    def __init__(self, app: ASGIApp, sessions: sessionmaker, settings: Settings) -> None:
        self.app = app
        self.sessions = sessions
        self.settings = settings

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] == "lifespan":
            await self.app(scope, receive, send)
            return
        if scope["type"] != "http":  # This app has no WebSockets, so nothing may open one past these checks.
            await send({"type": "websocket.close", "code": 1008})
            return

        settings = self.settings
        app_file = _is_app_file(scope, settings)

        async def send_with_headers(message: Message) -> None:
            if message["type"] == "http.response.start":
                present = {name.lower() for name, _ in message.get("headers", [])}
                message.setdefault("headers", [])
                wanted = {**_SECURITY_HEADERS, **(_APP_HEADERS if app_file else {}), **(_PRODUCTION_HEADERS if settings.production else {})}
                if app_file and scope["path"].startswith("/assets/"):
                    wanted[b"cache-control"] = b"public, max-age=31536000, immutable"  # Named by content hash, and no records.
                message["headers"] = list(message["headers"]) + [(k, v) for k, v in wanted.items() if k not in present]
            await send(message)

        async def refuse(status: int, code: str, reason: str) -> None:
            body = json.dumps({"code": code, "message": reason}).encode()
            await send_with_headers({"type": "http.response.start", "status": status, "headers": [(b"content-type", b"application/json"), (b"content-length", str(len(body)).encode())]})
            await send({"type": "http.response.body", "body": body})

        headers = dict(scope["headers"])
        reason = _refusal(scope, headers, settings)
        if reason is not None:
            await refuse(403, "forbidden", reason)
        elif app_file or (scope["method"], scope["path"]) in PUBLIC or (scope["method"], scope["path"]) == PROVIDER_RETURN or await run_in_threadpool(auth.session_is_valid, self.sessions, _session_token(headers, settings)):
            await self.app(scope, receive, send_with_headers)
        else:
            await refuse(401, "signed_out", "Sign in to reach your archive.")
