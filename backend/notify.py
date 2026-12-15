"""Notifications: email (SMTP), Telegram, Slack and Microsoft Teams.

Each channel is on when its settings are present in .env. The backend imports
`send()`; the daily backup job (which runs without the backend) calls this file
as a small CLI:

    python notify.py --subject "Backup ready" --text "..." [--to a@x.com]
"""
from __future__ import annotations

import argparse
import asyncio
import os
import re
import smtplib
import ssl
import sys
from email.message import EmailMessage
from pathlib import Path

import httpx

EMAIL_RE = re.compile(r"^[^@\s]+@([A-Za-z0-9-]+\.)+[A-Za-z]{2,}$")


def env(key: str, default: str = "") -> str:
    # Read at call time, so the values loaded by main.py's load_dotenv() apply.
    return os.getenv(key, default).strip()


def env_list(key: str) -> list[str]:
    return [x.strip() for x in env(key).split(",") if x.strip()]


def allowed_domains() -> list[str]:
    return [d.lower().lstrip("@") for d in env_list("NOTIFY_EMAIL_DOMAINS")]


def email_allowed(address: str) -> bool:
    """True when the address looks valid and its domain is on the allowlist."""
    address = address.strip()
    if not EMAIL_RE.match(address):
        return False
    domains = allowed_domains()
    return not domains or address.rsplit("@", 1)[1].lower() in domains


def admin_emails() -> list[str]:
    return env_list("ADMIN_EMAIL")


# --------------------------------------------------------------------------
# Channels
# --------------------------------------------------------------------------
def _send_email(subject: str, text: str, to: list[str]) -> None:
    host = env("SMTP_HOST")
    if not host or not to:
        return
    port = int(env("SMTP_PORT", "587"))
    security = env("SMTP_SECURITY", "starttls").lower()
    msg = EmailMessage()
    msg["Subject"] = subject
    msg["From"] = env("SMTP_FROM") or env("SMTP_USER")
    msg["To"] = ", ".join(to)
    msg.set_content(text)

    context = ssl.create_default_context()
    if security == "ssl":
        server = smtplib.SMTP_SSL(host, port, timeout=20, context=context)
    else:
        server = smtplib.SMTP(host, port, timeout=20)
    with server:
        if security == "starttls":
            server.starttls(context=context)
        if env("SMTP_USER"):
            server.login(env("SMTP_USER"), env("SMTP_PASSWORD"))
        server.send_message(msg)


async def _send_telegram(client: httpx.AsyncClient, text: str) -> None:
    token, chat = env("TELEGRAM_BOT_TOKEN"), env("TELEGRAM_CHAT_ID")
    if token and chat:
        r = await client.post(
            f"https://api.telegram.org/bot{token}/sendMessage",
            json={"chat_id": chat, "text": text},
        )
        r.raise_for_status()


async def _send_webhook(client: httpx.AsyncClient, url: str, text: str) -> None:
    # Slack incoming webhooks and Teams incoming webhooks both accept {"text": ...}.
    if url:
        r = await client.post(url, json={"text": text})
        r.raise_for_status()


async def send(subject: str, text: str, to: list[str] | None = None) -> list[str]:
    """Send to every configured channel. Returns a list of error messages.

    `to` only affects email. Without it the mail goes to ADMIN_EMAIL.
    Errors never raise: a broken channel must not stop the others.
    """
    errors: list[str] = []
    recipients = [a for a in (to or admin_emails()) if a]
    chat_text = f"{subject}\n{text}"

    try:
        await asyncio.to_thread(_send_email, subject, text, recipients)
    except Exception as exc:  # noqa: BLE001 (report and carry on)
        errors.append(f"email: {exc!r}")

    async with httpx.AsyncClient(timeout=15) as client:
        jobs = {
            "telegram": _send_telegram(client, chat_text),
            "slack": _send_webhook(client, env("SLACK_WEBHOOK_URL"), chat_text),
            "teams": _send_webhook(client, env("TEAMS_WEBHOOK_URL"), chat_text),
        }
        results = await asyncio.gather(*jobs.values(), return_exceptions=True)
        for name, result in zip(jobs, results):
            if isinstance(result, Exception):
                # Keep the message short: an httpx error can carry the URL, and
                # the Telegram URL holds the bot token.
                errors.append(f"{name}: {type(result).__name__}")

    for e in errors:
        print(f"[notify] {e}", file=sys.stderr)
    return errors


# --------------------------------------------------------------------------
# CLI, used by the daily backup job
# --------------------------------------------------------------------------
def main() -> int:
    parser = argparse.ArgumentParser(description="Send a Server Monitor notification")
    parser.add_argument("--subject", required=True)
    parser.add_argument("--text", required=True)
    parser.add_argument("--to", action="append", default=[], help="email address, repeatable")
    parser.add_argument("--env", default=str(Path(__file__).with_name(".env")))
    args = parser.parse_args()

    from dotenv import load_dotenv

    load_dotenv(args.env)
    to = [a for a in args.to if email_allowed(a)] or None
    text = args.text
    if env("DASHBOARD_URL"):
        text += f"\n\nDashboard: {env('DASHBOARD_URL')}"
    errors = asyncio.run(send(args.subject, text, to))
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
