"""Login for the dashboard: one username and password, set once on the server.

    cd backend && .venv/bin/python auth.py set-login    # create or change it

The password is kept only as a scrypt hash in auth.json (mode 600, next to
this file unless AUTH_FILE says otherwise). A good login gets a signed session
cookie: HttpOnly (page scripts cannot read it), Secure (HTTPS only) and
SameSite=Strict (other sites cannot use it). Changing the password signs
everybody out; no restart is needed.

Brute force: 5 failed logins from one IP in 15 minutes blocks that IP for the
rest of the window; 50 failures from all IPs together block every login.

Set ACCESS_GUARD=0 only for local development.
"""
from __future__ import annotations

import asyncio
import base64
import getpass
import hashlib
import hmac
import json
import os
import re
import secrets
import sys
import time
from collections import deque
from datetime import datetime, timezone
from pathlib import Path

from fastapi import APIRouter, HTTPException, Request, Response

COOKIE = "sm_session"
CSRF_HEADER = "server-monitor"  # value of X-Requested-With on every POST
OPEN_PATHS = {"/api/health", "/api/login", "/api/logout"}

FAIL_WINDOW = 15 * 60
MAX_FAILS_PER_IP = 5
MAX_FAILS_TOTAL = 50

MIN_PASSWORD = 12
SCRYPT_N, SCRYPT_R, SCRYPT_P = 2**15, 8, 1  # about 32 MB and 0.1 s per check
SCRYPT_MAXMEM = 64 * 1024 * 1024


# --------------------------------------------------------------------------
# Settings
# --------------------------------------------------------------------------
def _env(key: str, default: str = "") -> str:
    return os.getenv(key, default).strip()


def guard_enabled() -> bool:
    return _env("ACCESS_GUARD", "1") != "0"


def auth_file() -> Path:
    p = Path(_env("AUTH_FILE") or "auth.json")
    return p if p.is_absolute() else Path(__file__).parent / p


def session_seconds() -> int:
    return int(float(_env("SESSION_HOURS", "12")) * 3600)


def cookie_secure() -> bool:
    # 0 only for local development over plain http
    return _env("COOKIE_SECURE", "1") != "0"


_cache: dict = {"mtime": None, "data": None}


def load() -> dict | None:
    """The saved login, re-read when the file changes. None if not set yet."""
    f = auth_file()
    try:
        mtime = f.stat().st_mtime_ns
    except FileNotFoundError:
        return None
    if _cache["mtime"] != mtime:
        _cache["data"] = json.loads(f.read_text())
        _cache["mtime"] = mtime
    return _cache["data"]


# --------------------------------------------------------------------------
# Passwords and sessions
# --------------------------------------------------------------------------
def hash_password(password: str) -> str:
    salt = secrets.token_bytes(16)
    dk = hashlib.scrypt(
        password.encode(), salt=salt, n=SCRYPT_N, r=SCRYPT_R, p=SCRYPT_P, maxmem=SCRYPT_MAXMEM, dklen=32
    )
    return f"scrypt${SCRYPT_N}${SCRYPT_R}${SCRYPT_P}${salt.hex()}${dk.hex()}"


def verify_password(password: str, stored: str) -> bool:
    try:
        algo, n, r, p, salt, want = stored.split("$")
        if algo != "scrypt":
            return False
        dk = hashlib.scrypt(
            password.encode(),
            salt=bytes.fromhex(salt),
            n=int(n),
            r=int(r),
            p=int(p),
            maxmem=SCRYPT_MAXMEM,
            dklen=len(want) // 2,
        )
    except (ValueError, TypeError):
        return False
    return hmac.compare_digest(dk.hex(), want)


def check_login(data: dict, username: str, password: str) -> bool:
    # Always hash, so a wrong username takes as long as a wrong password.
    pw_ok = verify_password(password, data["password"])
    user_ok = hmac.compare_digest(username.encode(), data["username"].encode())
    return pw_ok and user_ok


def _sign(data: dict, payload: str) -> str:
    return hmac.new(bytes.fromhex(data["secret"]), payload.encode(), hashlib.sha256).hexdigest()


def make_session(data: dict) -> tuple[str, int]:
    exp = int(time.time()) + session_seconds()
    payload = f"{data['username']}|{exp}"
    b64 = base64.urlsafe_b64encode(payload.encode()).decode().rstrip("=")
    return f"{b64}.{_sign(data, payload)}", exp


def read_session(token: str) -> dict | None:
    data = load()
    if not data or "." not in token:
        return None
    b64, _, sig = token.rpartition(".")
    try:
        payload = base64.urlsafe_b64decode(b64 + "=" * (-len(b64) % 4)).decode()
    except ValueError:
        return None
    if not hmac.compare_digest(_sign(data, payload), sig):
        return None
    user, _, exp = payload.rpartition("|")
    if not exp.isdigit() or int(exp) < time.time() or user != data["username"]:
        return None
    return {"user": user, "expires": int(exp)}


# --------------------------------------------------------------------------
# Failed login limits (in memory, reset on restart)
# --------------------------------------------------------------------------
_fails: dict[str, deque] = {}
_all_fails: deque = deque()


def _prune(dq: deque, now: float) -> None:
    while dq and dq[0] < now - FAIL_WINDOW:
        dq.popleft()


def blocked_for(ip: str) -> int:
    """Seconds this IP must wait before the next try; 0 = may try now."""
    now = time.time()
    _prune(_all_fails, now)
    waits = []
    if len(_all_fails) >= MAX_FAILS_TOTAL:
        waits.append(_all_fails[0] + FAIL_WINDOW - now)
    dq = _fails.get(ip)
    if dq is not None:
        _prune(dq, now)
        if len(dq) >= MAX_FAILS_PER_IP:
            waits.append(dq[0] + FAIL_WINDOW - now)
    return int(max(waits)) + 1 if waits else 0


def record_fail(ip: str) -> None:
    now = time.time()
    if len(_fails) > 10_000:  # many IPs: forget old ones, the total limit still holds
        _fails.clear()
    _fails.setdefault(ip, deque()).append(now)
    _all_fails.append(now)


def client_ip(scope) -> str:
    """Nginx puts the visitor's address in X-Real-IP. Trust it only from Nginx on this host."""
    peer = (scope.get("client") or ("", 0))[0]
    if peer in ("127.0.0.1", "::1"):
        for k, v in scope["headers"]:
            if k == b"x-real-ip":
                return v.decode("latin-1").strip()
    return peer


def _cookie(headers, name: str) -> str:
    for k, v in headers:
        if k != b"cookie":
            continue
        for part in v.decode("latin-1").split(";"):
            key, _, val = part.strip().partition("=")
            if key == name:
                return val
    return ""


# --------------------------------------------------------------------------
# Middleware: every /api call needs a session, except the open ones
# --------------------------------------------------------------------------
class LoginGuard:
    """Pure ASGI middleware, so live (SSE) streams pass through untouched."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http" or scope["path"] in OPEN_PATHS:
            await self.app(scope, receive, send)
            return
        if not guard_enabled():
            scope.setdefault("state", {})["user"] = {"user": "dev", "expires": None}
            await self.app(scope, receive, send)
            return

        user = read_session(_cookie(scope["headers"], COOKIE))
        if user is None:
            body = json.dumps({"detail": "Login required"}).encode()
            await send(
                {
                    "type": "http.response.start",
                    "status": 401,
                    "headers": [
                        (b"content-type", b"application/json"),
                        (b"content-length", str(len(body)).encode()),
                        (b"cache-control", b"no-store"),
                    ],
                }
            )
            await send({"type": "http.response.body", "body": body})
            return
        scope.setdefault("state", {})["user"] = user
        await self.app(scope, receive, send)


# --------------------------------------------------------------------------
# Routes
# --------------------------------------------------------------------------
router = APIRouter()


def require_csrf_header(request: Request) -> None:
    # A plain form on another site cannot send a custom header.
    if request.headers.get("x-requested-with") != CSRF_HEADER:
        raise HTTPException(403, "Missing X-Requested-With header")


def _set_cookie(response: Response, value: str, max_age: int) -> None:
    response.set_cookie(
        COOKIE,
        value,
        max_age=max_age,
        httponly=True,
        secure=cookie_secure(),
        samesite="strict",
        path="/",
    )


@router.post("/api/login")
async def login(request: Request, response: Response):
    require_csrf_header(request)
    data = load()
    if data is None:
        raise HTTPException(503, "No login is set. On the server run: .venv/bin/python auth.py set-login")

    ip = client_ip(request.scope)
    wait = blocked_for(ip)
    if wait:
        raise HTTPException(
            429,
            f"Too many failed logins. Try again in {wait // 60 + 1} min.",
            headers={"Retry-After": str(wait)},
        )

    try:
        body = await request.json()
    except ValueError:
        body = {}
    username = str(body.get("username") or "")[:200]
    password = str(body.get("password") or "")[:1000]

    if not await asyncio.to_thread(check_login, data, username, password):
        record_fail(ip)
        print(f"login failed from {ip} (user {username!r})", flush=True)
        await asyncio.sleep(1)
        raise HTTPException(401, "Wrong username or password")

    _fails.pop(ip, None)
    token, exp = make_session(data)
    _set_cookie(response, token, session_seconds())
    print(f"login ok from {ip} (user {data['username']!r})", flush=True)
    return {"user": data["username"], "expires": exp}


@router.post("/api/logout")
async def logout(request: Request, response: Response):
    require_csrf_header(request)
    _set_cookie(response, "", 0)
    return {"ok": True}


@router.get("/api/session")
async def session(request: Request):
    return getattr(request.state, "user", None) or {}


# --------------------------------------------------------------------------
# Shell: set the login
# --------------------------------------------------------------------------
def _save(data: dict) -> Path:
    f = auth_file()
    tmp = f.with_name(f.name + ".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, f)
    return f


def set_login() -> int:
    try:
        from dotenv import load_dotenv

        load_dotenv(Path(__file__).with_name(".env"))  # for AUTH_FILE
    except ImportError:
        pass
    current = load()
    if current:
        print(f"A login exists (user {current['username']!r}). Saving a new one signs everybody out.")
    username = input("Username: ").strip()
    if not re.fullmatch(r"[A-Za-z0-9._@-]{3,64}", username):
        print("Username: 3 to 64 characters, letters, digits and . _ @ - only.")
        return 1
    password = getpass.getpass(f"Password (at least {MIN_PASSWORD} characters): ")
    if len(password) < MIN_PASSWORD:
        print(f"Too short: use at least {MIN_PASSWORD} characters.")
        return 1
    if password != getpass.getpass("Same password again: "):
        print("The two passwords are different. Nothing saved.")
        return 1
    f = _save(
        {
            "username": username,
            "password": hash_password(password),
            "secret": secrets.token_hex(32),  # new secret = old sessions stop working
            "changed": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        }
    )
    print(f"Saved to {f} (mode 600). The running backend picks it up by itself.")
    return 0


if __name__ == "__main__":
    if sys.argv[1:] == ["set-login"]:
        sys.exit(set_login())
    print("Usage: .venv/bin/python auth.py set-login")
    sys.exit(2)
