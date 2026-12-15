# Server Monitor

One dashboard for a Linux server: live health, early warnings, alerts, and
one-click full-server backups that can be restored on a new or the same server.

- Live CPU, RAM, disk, network, systemd services, PM2 apps, top processes, live logs
- Early warning: "disk reaches 90% in 12 days", "RAM reaches 90% in 25 min"
- Alerts by email (SMTP), Telegram, Slack or Teams
- Full backup from the dashboard or every night: databases, website files,
  server settings, users and the package list, in one `.tar.gz`
- `restore.sh` inside every backup rebuilds the server

| Folder | What |
|---|---|
| `backend/` | FastAPI + psutil, live data over SSE, 7 days of history in SQLite (port 8010, localhost only) |
| `frontend/` | Next.js + Tailwind + Recharts, served under `/server-monitor/` or at a domain root (port 3006, localhost only) |
| `deploy/` | `setup.sh`, backup and restore scripts, Nginx, systemd and sudoers templates |

## 1. Install

Copy the project to the server (outside the web root is best, e.g. `/opt/server-monitor`), then:

    sudo ./deploy/setup.sh

It asks a few questions (each with a default), shows every file change as a diff,
and writes nothing without a "y":

- the user that runs it, the server IP, the office/VPN IPs allowed in
- the dashboard username and password (once)
- admin email, allowed email domains, SMTP, optional Telegram/Slack/Teams
- services and log files to watch
- daily backup time, how many backups to keep, extra folders

Then open `https://<server-ip>/server-monitor/` from the office or the VPN. The
certificate is self-signed, so the browser warns once.

Run `sudo ./deploy/setup.sh` again any time to change settings, or
`sudo ./deploy/setup.sh --dry-run` to see what it would change.

## 2. Access

One username and password, set once on the server. setup.sh asks for it; to
set or change it by hand:

    cd backend && .venv/bin/python auth.py set-login

- The password is kept only as a scrypt hash in `backend/auth.json` (mode 600).
- A login gives a session cookie for 12 hours (`SESSION_HOURS`): HttpOnly,
  Secure, SameSite=Strict.
- Every `/api` call needs it (HTTP 401 without), except `/api/health`.
- 5 wrong passwords from one IP block that IP for 15 minutes; 50 from all IPs
  together block every login for 15 minutes.
- Changing the password logs everybody out. No restart needed.
- `journalctl -u server-monitor | grep login` shows who logged in, or tried.

Two ways to open it:

| URL | Extra protection | Setup |
|---|---|---|
| `https://<server-ip>/server-monitor/` | Nginx allows only the office / VPN IPs | `setup.sh`, or [docs/manual-setup.md](docs/manual-setup.md) Steps 0 to 13 |
| `https://<domain>/` (own domain, at the root) | none besides the login: use a long password | [docs/manual-setup.md](docs/manual-setup.md), Way B |

Nginx passes the visitor's address in `X-Real-IP` for the failed-login limit.
Behind Cloudflare, set `real_ip_header CF-Connecting-IP` with Cloudflare's
ranges only (Way B5), or every visitor looks like a Cloudflare server.

## 3. Backups

**From the dashboard:** Backups panel > Create backup > enter the email to notify
(prefilled with the admin email) > Start. It runs in the
background; the email arrives when it is done. Download from the list.

**Every night:** `server-backup.timer` runs at the chosen time (server time) and
mails the admin. Sunday's run is kept as a weekly backup.

**Kept:** 7 daily (manual ones count as daily) + 4 weekly by default. A new backup
is finished and checked before any old one is deleted.

**What goes in** (found automatically, see `meta/discovery.txt` inside a backup):

| Part | Contents |
|---|---|
| `db/` | Every MySQL/MariaDB database (`mysqldump --single-transaction`, no downtime), DB users and grants, PostgreSQL if running |
| `files/` | `/home`, `/root`, `/var/www`, `/srv`, `/opt`, `/usr/local`, crontabs, Redis dump, every Nginx/Apache web root, systemd service folders, PM2 app folders |
| `config/` | All of `/etc`, package keyrings |
| `meta/` | Installed packages, versions, users and groups, enabled services, firewall rules, checksums |

**Skipped:** `node_modules`, `.next`, Magento `var/cache`, `var/page_cache`,
`var/session`, `generated/code`, `generated/metadata`, user caches. `vendor` is
kept so a restore needs no Composer or internet. Change the list with setup.sh.

**Not backed up** (the backup lists a warning when they run): Elasticsearch/OpenSearch
indexes (rebuild them), Docker volumes, MongoDB.

**Where:** `/var/backups/server-monitor`, readable only by root and the
`server-monitor` group. Backups hold every password and customer record:
download them and keep a copy off the server.

Test a backup by hand:

    sudo /usr/local/sbin/server-backup --type manual

How it is wired: the backend runs as a normal user. One sudoers rule
(`/etc/sudoers.d/server-monitor`) lets it run exactly
`/usr/local/sbin/server-backup --type manual` as root, nothing else. The script
reads its settings only from `/etc/server-monitor/backup.conf` (root owned).

## 4. Restore

On the new server (fresh Ubuntu/Debian, same version as the old one is easiest):

    tar -xzf backup-<host>-<date>-<type>.tar.gz restore.sh RESTORE.md
    sudo ./restore.sh --dry-run backup-<host>-<date>-<type>.tar.gz   # shows the plan
    sudo ./restore.sh backup-<host>-<date>-<type>.tar.gz

Keep the `.sha256` file next to the archive: restore checks it first.

Steps: packages > users > files > settings in `/etc` > databases > services
(`--only db,services` runs just some of them). It saves the current `/etc` to
`/var/backups/pre-restore-etc-<time>.tar.gz` first and stops at the first error.

Never applied automatically: `/etc/fstab`, netplan, hostname, `/etc/hosts`, SSH
host keys. Asked first: the Cloudflare Tunnel credentials (if the old server is
still running, both would take live traffic) and firewall rules.

At the end it lists what is left by hand, such as `npm ci && npm run build` for
Node apps.

**After a hack:** restore a backup from **before** the hack (old backups are kept
for this reason), then change every password and update the OS and apps before
pointing DNS or the tunnel to the new server.

## 5. Alerts

| When | Rule |
|---|---|
| CPU | above `CPU_ALERT` for a full minute |
| RAM, disk | above `MEM_ALERT`, `DISK_ALERT` |
| Disk filling up | will reach `DISK_ALERT` in fewer than `DISK_FULL_ALERT_DAYS` days |
| Service | a watched systemd service or PM2 app is not running |
| Backup | done or failed |

Each alert repeats at most once per `ALERT_COOLDOWN` seconds. Every channel whose
settings are filled in `backend/.env` gets it. Emails carry a link, never the
backup file.

## API

All under `/server-monitor/api/` through Nginx (`/api/` on port 8010).

Every endpoint except login, logout and health needs the session cookie (401 without).

| Endpoint | What it returns |
|---|---|
| `GET /api/stats` | Latest snapshot, with `forecast` |
| `GET /api/stream` | Live snapshots (SSE) |
| `GET /api/history?minutes=60` | Averaged history for charts |
| `GET /api/logs?limit=200` | Recent log lines |
| `GET /api/logs/stream` | Live log lines (SSE, resumes with Last-Event-ID) |
| `GET /api/backups` | Backups, the running job, default email |
| `POST /api/backups` | Start a backup. Body `{"email": "..."}`, header `X-Requested-With: server-monitor` |
| `GET /api/backups/<name>` | Download a backup |
| `POST /api/login` | Body `{"username", "password"}`, header `X-Requested-With: server-monitor`. Sets the session cookie |
| `POST /api/logout` | Clears the session cookie (same header) |
| `GET /api/session` | `{"user", "expires"}`, or 401 when not logged in |
| `GET /api/health` | Health check (no login needed) |

## Development

    cd backend && python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
    cp .env.example .env    # set ACCESS_GUARD=0 and CORS_ORIGINS=http://localhost:3006
    .venv/bin/uvicorn main:app --host 127.0.0.1 --port 8010

    cd frontend && npm install
    echo NEXT_PUBLIC_API_BASE=http://127.0.0.1:8010 > .env.local
    npm run dev             # http://localhost:3006/server-monitor/

Never set `ACCESS_GUARD=0` on a server.

## Troubleshooting

- **403 from Nginx:** you are not on the VPN, or the office IP changed. Run setup.sh again.
- **Login page keeps coming back:** the cookie is Secure, so open the site over https. For plain http in development set `COOKIE_SECURE=0`.
- **"Too many failed logins":** wait 15 minutes, or restart the backend to clear the counter.
- **Log panel empty for Nginx:** the service user needs group `adm` (set in the unit file).
- **PM2 apps missing:** the service must run as the user that owns PM2, and its `PATH` must include `which pm2`.
- **A service shows "unknown":** the unit name is wrong; check `systemctl list-units --type=service`.
- **"Backup is not set up yet":** run setup.sh; check `/usr/local/sbin/server-backup` exists.
- **Backup fails to start from the dashboard:** `sudo -l -U <user>` must list `server-backup --type manual`.
- **Databases not in the backup:** root cannot log in to MySQL; create the read-only user setup.sh prints.
- **Restore on a server without your domain login users:** users with uid above 60000 (AD/SSSD) are not recreated; create the service user first.
- **Temp not available:** install `lm-sensors` and run `sudo sensors-detect`.
