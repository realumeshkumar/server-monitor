# Server Monitor

One dashboard for a Linux server: live health, early warnings, alerts, and
one-click full-server backups that can be restored on a new or the same server.

- Live CPU, RAM, disk, network, systemd services, PM2 apps, top processes, live logs
- Early warning: "disk reaches 90% in 12 days", "RAM reaches 90% in 25 min"
- Alerts by email (SMTP), Telegram, Slack or Teams
- Full backup from the dashboard or every night: databases, website files,
  server settings, users and the package list, in one `.tar.gz`
- `restore.sh` inside every backup rebuilds the server
- Username and password login

| Part | What | Port (127.0.0.1 only) |
|---|---|---|
| `backend/` | FastAPI + psutil, live data over SSE, history in SQLite | 8010 |
| `frontend/` | Next.js dashboard | 3006 |
| `deploy/` | PM2 file, Nginx snippet, backup and restore scripts | |

## Run it on your computer (local)

Needs Python 3.10+, Node 20+.

**Terminal 1, backend:**

```bash
cd backend
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt
cp .env.example .env
sed -i 's/^COOKIE_SECURE=1/COOKIE_SECURE=0/' .env     # local is plain http
.venv/bin/python auth.py set-login                    # choose username + password
.venv/bin/uvicorn main:app --host 127.0.0.1 --port 8010
```

**Terminal 2, dashboard:**

```bash
cd frontend
npm ci
npm run dev
```

Open http://localhost:3006/ and log in.

## Put it on a server

Example: the dashboard at `https://dev.alletec.com/`, on a server that already
has Nginx and an SSL certificate for that domain. Run everything as your
normal user; `sudo` is written where it is needed.

### Step 1. Tools and groups

```bash
sudo apt install -y python3-venv
node -v                         # must be 20 or newer
pm2 -v || npm install -g pm2

sudo groupadd -f -r server-monitor               # only this group can read backups
sudo gpasswd -a "$USER" adm                      # read Nginx logs
sudo gpasswd -a "$USER" systemd-journal          # read the system journal
sudo gpasswd -a "$USER" server-monitor           # see the backups
```

Log out and log in again (new SSH session), so the new groups apply.

### Step 2. Code

```bash
sudo mkdir -p /opt/server-monitor
sudo chown "$USER": /opt/server-monitor
git clone <this repo> /opt/server-monitor        # or copy the folder there
```

Keep it out of `/var/www`: a site with a parent folder as its root could hand
out `backend/.env`.

### Step 3. Backend

```bash
cd /opt/server-monitor/backend
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt
cp .env.example .env
chmod 600 .env
nano .env
```

In `.env` change at least:

| Key | Value |
|---|---|
| `DASHBOARD_URL` | `https://dev.alletec.com/` |
| `SERVICES` | services on this server, e.g. `nginx,mysql,php8.2-fpm` |
| `ADMIN_EMAIL` | your email |
| `SMTP_HOST`, `SMTP_USER`, `SMTP_PASSWORD`, `SMTP_FROM` | company SMTP, or leave `SMTP_HOST` empty |

Then set the login:

```bash
.venv/bin/python auth.py set-login
```

### Step 4. Build the dashboard

```bash
cd /opt/server-monitor/frontend
npm ci
npm run build
```

### Step 5. Start both with PM2

```bash
cd /opt/server-monitor
pm2 update                                   # PM2 picks up the groups from Step 1 (other apps restart once)
pm2 start deploy/ecosystem.config.cjs
pm2 save
pm2 startup                                  # only if PM2 does not start on boot yet: run the line it prints
```

Check:

```bash
pm2 ls                                                       # server-monitor-api and -web online
curl -s http://127.0.0.1:8010/api/health                     # {"ok":true,...}
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3006/   # 200
```

### Step 6. Nginx

```bash
sudo cp -r /etc/nginx /root/nginx-backup-$(date +%F)          # backup first
sudo mkdir -p /etc/nginx/snippets
sudo cp /opt/server-monitor/deploy/nginx/server-monitor-domain.conf /etc/nginx/snippets/
sudo grep -rln 'dev.alletec.com' /etc/nginx/                  # the domain's config file
```

Open that file. In the `server { }` block with `listen 443 ssl`:

- keep `listen`, `server_name` and the `ssl_...` lines
- put `#` before the old `location` blocks (and `root`, `index`)
- add one line:

```nginx
server {
    listen 443 ssl;
    server_name dev.alletec.com;
    ssl_certificate     ...;          # yours, unchanged
    ssl_certificate_key ...;          # yours, unchanged

    include /etc/nginx/snippets/server-monitor-domain.conf;
}
```

```bash
sudo nginx -t && sudo systemctl reload nginx
```

If `nginx -t` fails, nothing changed yet: fix the file, or copy it back from
`/root/nginx-backup-<date>`.

**Behind Cloudflare (orange cloud)?** Nginx must see the visitor's IP, or one
person's wrong passwords block everyone. If
`sudo grep -rn real_ip_header /etc/nginx/` finds nothing, create
`/etc/nginx/conf.d/cloudflare-realip.conf` with one `set_real_ip_from <range>;`
per range from https://www.cloudflare.com/ips/ and the line
`real_ip_header CF-Connecting-IP;`, then `nginx -t` and reload again.

### Step 7. Open it

`https://dev.alletec.com/` shows the login page. Log in, and the dashboard opens.

```bash
curl -s -o /dev/null -w '%{http_code}\n' https://dev.alletec.com/api/stats   # 401 (login needed)
```

### Step 8 (optional). Backups

```bash
cd /opt/server-monitor
sudo install -m 755 deploy/server-backup.sh /usr/local/sbin/server-backup
sudo install -D -m 755 deploy/server-restore.sh /usr/local/share/server-monitor/server-restore.sh

sudo mkdir -p /etc/server-monitor
printf 'SM_USER=%q\nSM_GROUP=server-monitor\nSM_APP_DIR=/opt/server-monitor\n' "$USER" \
  | sudo tee /etc/server-monitor/backup.conf

# let the dashboard start a backup (exactly this command, nothing else)
echo "\"$USER\" ALL=(root) NOPASSWD: /usr/local/sbin/server-backup --type manual" > /tmp/sm-sudoers
sudo visudo -cf /tmp/sm-sudoers && sudo install -m 440 /tmp/sm-sudoers /etc/sudoers.d/server-monitor
rm /tmp/sm-sudoers

# every night at 02:00 (server time)
sudo cp deploy/systemd/server-backup.service /etc/systemd/system/
sed 's/__TIME__/02:00/' deploy/systemd/server-backup.timer | sudo tee /etc/systemd/system/server-backup.timer
sudo systemctl daemon-reload
sudo systemctl enable --now server-backup.timer

# first backup now
sudo /usr/local/sbin/server-backup --type manual
```

After that, the Backups panel in the dashboard lists it, and "Create backup" works.

### Update later

```bash
cd /opt/server-monitor && git pull
cd backend && .venv/bin/pip install -r requirements.txt
cd ../frontend && npm ci && npm run build
cd .. && pm2 restart deploy/ecosystem.config.cjs
```

## Login

```bash
cd /opt/server-monitor/backend && .venv/bin/python auth.py set-login
```

Use it to set, change or reset the username and password. Everybody is logged
out; no restart needed.

- The password is kept only as a scrypt hash in `backend/auth.json` (mode 600).
- A login lasts 12 hours (`SESSION_HOURS`). The cookie is HttpOnly, Secure, SameSite=Strict.
- 5 wrong passwords from one IP block that IP for 15 minutes; 50 from all IPs
  together block every login for 15 minutes.
- Who logged in, or tried: `pm2 logs server-monitor-api --lines 200 | grep login`.

## Backups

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
`var/session`, `generated/code`, `generated/metadata`, user caches, and each
user's `~/.nvm` (restore installs nvm, the same Node versions and the same global
npm packages such as pm2 again, from `meta/nvm.txt`). `vendor` is kept so the
sites need no `composer install`. Change the list with
`BACKUP_EXCLUDE` in `/etc/server-monitor/backup.conf`.

**Not backed up** (the backup lists a warning when they run): Elasticsearch/OpenSearch
indexes (rebuild them), Docker volumes, MongoDB.

**Where:** `/var/backups/server-monitor`, readable only by root and the
`server-monitor` group. To use another folder, set it in one place,
`/etc/server-monitor/backup.conf`:

    echo 'BACKUP_DIR=/data/backups' | sudo tee -a /etc/server-monitor/backup.conf

The backup script reads only that file, never `backend/.env`, and the dashboard
reads `BACKUP_DIR` from it too (no restart needed). Backups hold every password and customer record:
download them and keep a copy off the server.

Test a backup by hand:

    sudo /usr/local/sbin/server-backup --type manual

How it is wired: the backend runs as a normal user. One sudoers rule
(`/etc/sudoers.d/server-monitor`) lets it run exactly
`/usr/local/sbin/server-backup --type manual` as root, nothing else. The script
reads its settings only from `/etc/server-monitor/backup.conf` (root owned).

## Restore

### One command (easiest)

On the new or test server (fresh Ubuntu/Debian, same version as the old one):

    scp root@OLD_SERVER_IP:/opt/server-monitor/deploy/{easy-restore.sh,server-restore.sh} /root/
    sudo bash /root/easy-restore.sh --test root@OLD_SERVER_IP

It fetches the newest backup, restores it, and ends with a report of what works.
Type `restore` once when it asks. `--test` stops cron and blocks outgoing mail, so
a test machine does not run the old server's jobs or send emails. Leave it out for
a real recovery. The Cloudflare Tunnel and the old firewall rules are never
switched on by it. It runs in tmux: if SSH drops, `sudo tmux attach -t server-restore`.
A backup already on the machine works too: `sudo bash easy-restore.sh --test /root/backup-....tar.gz`.
It finds the backup folder from `BACKUP_DIR` in the old server's `backup.conf`. For a
backup kept in another folder, add `--dir /that/folder`.

### By hand

On the new server (fresh Ubuntu/Debian, same version as the old one is easiest):

    tar -xzf backup-<host>-<date>-<type>.tar.gz restore.sh RESTORE.md
    sudo ./restore.sh --dry-run backup-<host>-<date>-<type>.tar.gz   # shows the plan
    sudo ./restore.sh backup-<host>-<date>-<type>.tar.gz

Keep the `.sha256` file next to the archive: restore checks it first.

Steps: packages > users > files > settings in `/etc` > tools > databases > services
(`--only tools,services` runs just some of them). The tools step installs nvm,
Node, global npm packages (pm2) and Composer the way the old server had them.
Tools like git that came only as a dependency are installed from `meta/tools.txt`. It saves the current `/etc` to
`/var/backups/pre-restore-etc-<time>.tar.gz` first and stops at the first error.

Never applied automatically: `/etc/fstab`, netplan, hostname, `/etc/hosts`, SSH
host keys. Asked first: the Cloudflare Tunnel credentials (if the old server is
still running, both would take live traffic) and firewall rules.

At the end it lists what is left by hand, such as `npm ci && npm run build` for
Node apps.

**After a hack:** restore a backup from **before** the hack (old backups are kept
for this reason), then change every password and update the OS and apps before
pointing DNS or the tunnel to the new server.

## Alerts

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

Under `/api/` (port 8010, through Nginx).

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

## Troubleshooting

- **Login page keeps coming back:** the cookie needs https. For local plain http, `COOKIE_SECURE=0` in `.env`.
- **"Too many failed logins":** wait 15 minutes, or `pm2 restart server-monitor-api` to clear the counter.
- **Dashboard empty, tiles show "-":** `pm2 logs server-monitor-api`; check `curl http://127.0.0.1:8010/api/health`.
- **Nginx log panel empty:** your user needs group `adm`, then `pm2 update` (Step 1, Step 5).
- **A service shows "unknown":** the name in `SERVICES` is wrong; check `systemctl list-units --type=service`.
- **"Backup is not set up yet":** do Step 8; check `/usr/local/sbin/server-backup` exists.
- **Backup does not start from the dashboard:** `sudo -l -U $USER` must list `server-backup --type manual`.
- **Databases not in the backup:** `sudo mysql -e 'SELECT 1'` must work. If root needs a password, put a read-only MySQL user in `/etc/server-monitor/backup.my.cnf` (mode 600) and add `BACKUP_DB_CNF=/etc/server-monitor/backup.my.cnf` to `backup.conf`.
- **Restore on a server without your domain login users:** users with uid above 60000 (AD/SSSD) are not recreated; create the service user first.
- **Temp not available:** install `lm-sensors` and run `sudo sensors-detect`.

## Other way: automatic install, IP only

`sudo ./deploy/setup.sh` installs everything in one go for a different setup:
`https://<server-ip>/server-monitor/`, open only to office / VPN IPs, with a
self-signed certificate, the backend as a systemd service. Do not mix it with
the steps above on the same server.
