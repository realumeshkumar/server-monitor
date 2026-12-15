"""Who may open the dashboard.

Two doors, nothing else gets in:

1. VPN door: Nginx checks the real connection IP against the office/VPN list
   and sets `X-Monitor-Door: vpn`. Only that Nginx block sets it; every other
   block clears it, so a browser cannot fake it.
2. Domain door (optional, added later with `setup.sh add-domain`): Cloudflare
   Access puts a signed JWT on every request. We check its signature, audience
   and issuer, so a request that came through someone else's Cloudflare account
   is refused.

Set ACCESS_GUARD=0 only for local development.
"""
from __future__ import annotations

import asyncio
import json
import os

DOOR_HEADER = b"x-monitor-door"
OPEN_PATHS = {"/api/health"}

_jwk_client = None


def _env(key: str, default: str = "") -> str:
    return os.getenv(key, default).strip()


def guard_enabled() -> bool:
    return _env("ACCESS_GUARD", "1") != "0"


def cloudflare_enabled() -> bool:
    return bool(_env("CF_ACCESS_TEAM_DOMAIN") and _env("CF_ACCESS_AUD"))


def _verify_cloudflare(token: str) -> dict | None:
    """Blocking: may fetch Cloudflare's public keys (cached afterwards)."""
    global _jwk_client
    import jwt  # PyJWT, only needed when the domain door is on

    team = _env("CF_ACCESS_TEAM_DOMAIN").removeprefix("https://").rstrip("/")
    if _jwk_client is None:
        _jwk_client = jwt.PyJWKClient(f"https://{team}/cdn-cgi/access/certs", lifespan=3600)
    try:
        key = _jwk_client.get_signing_key_from_jwt(token)
        return jwt.decode(
            token,
            key.key,
            algorithms=["RS256"],
            audience=_env("CF_ACCESS_AUD"),
            issuer=f"https://{team}",
        )
    except jwt.PyJWTError:
        return None


def _cookie(headers: dict[bytes, bytes], name: str) -> str:
    raw = headers.get(b"cookie", b"").decode("latin-1")
    for part in raw.split(";"):
        k, _, v = part.strip().partition("=")
        if k == name:
            return v
    return ""


async def identify(headers: dict[bytes, bytes]) -> dict | None:
    """Return {"door": ..., "email": ...} for an allowed request, else None."""
    if headers.get(DOOR_HEADER, b"").decode("latin-1").strip() == "vpn":
        return {"door": "vpn", "email": None}
    if cloudflare_enabled():
        token = headers.get(b"cf-access-jwt-assertion", b"").decode("latin-1") or _cookie(
            headers, "CF_Authorization"
        )
        if token:
            claims = await asyncio.to_thread(_verify_cloudflare, token)
            if claims:
                return {"door": "cloudflare", "email": claims.get("email")}
    return None


class AccessGuard:
    """Pure ASGI middleware, so live (SSE) streams pass through untouched."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http" or scope["path"] in OPEN_PATHS:
            await self.app(scope, receive, send)
            return
        if not guard_enabled():
            scope.setdefault("state", {})["user"] = {"door": "dev", "email": None}
            await self.app(scope, receive, send)
            return

        user = await identify(dict(scope["headers"]))
        if user is None:
            body = json.dumps({"detail": "Forbidden: use the VPN or the Cloudflare login"}).encode()
            await send(
                {
                    "type": "http.response.start",
                    "status": 403,
                    "headers": [
                        (b"content-type", b"application/json"),
                        (b"content-length", str(len(body)).encode()),
                    ],
                }
            )
            await send({"type": "http.response.body", "body": body})
            return
        scope.setdefault("state", {})["user"] = user
        await self.app(scope, receive, send)
