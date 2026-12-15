# Manual setup (without setup.sh)

The same result as `deploy/setup.sh`, one step at a time. Every step has a
check. Do not go to the next step until the check passes.

Run the commands as the normal user. `sudo` is written where root is needed.

Two ways to open the dashboard. Pick one:

| Way | URL | Login | Do these steps |
|---|---|---|---|
| A. Server IP, office / VPN only | `https://<server-ip>/server-monitor/` | IP allow list, then the dashboard login | 0 to 13 |
| B. Own domain | `https://<domain>/` | the dashboard login | 0 to 9 (Step 5 replaced by B2), then [Way B](#way-b-own-domain-with-the-dashboard-login) |

---

## Step 0. Set your values

Open one terminal and keep it open for the whole setup. These variables are
used in every step below.

```bash
APP_DIR=/opt/server-monitor          # where the project lives (not inside /var/www)
SM_USER="$(id -un)"                  # Linux user that runs the dashboard and owns PM2
SERVER_IP=203.0.113.10               # IP you will type in the browser
OFFICE_IP=198.51.100.7               # office / VPN public IP (one per allow line)
BACKUP_DIR=/var/backups/server-monitor
BACKUP_TIME=02:00                    # daily backup, server time
```

Check:

```bash
echo "$APP_DIR | $SM_USER | $SERVER_IP | $OFFICE_IP | $BACKUP_DIR | $BACKUP_TIME"
```

---

## Step 1. Tools

```bash
sudo apt update
sudo apt install -y nginx openssl python3-venv
node -v                    # must be 20 or newer (nvm is fine)
npm install -g pm2         # as SM_USER, not with sudo, when Node comes from nvm
```

Check:

```bash
nginx -v; openssl version; python3 -c 'import ensurepip; print("venv ok")'
node -v; npm -v; pm2 -v
```

---

## Step 2. Put the code in place

```bash
sudo mkdir -p "$APP_DIR"
sudo rsync -a --exclude node_modules --exclude .next --exclude .venv \
  --exclude backend/.env --exclude __pycache__ \
  /path/to/server-monitor/ "$APP_DIR"/
sudo chown -R "$SM_USER": "$APP_DIR"
```

Check:

```bash
ls "$APP_DIR"             # backend  deploy  frontend  README.md ...
stat -c %U "$APP_DIR"     # SM_USER
```

Why not `/var/www`: if any Nginx site has a parent folder as `root`, the
browser can download `backend/.env`.

---

## Step 3. Backup group

Only this group can read the backups. Do not use the user's primary group: on
domain-joined machines that group (for example "domain users") holds many people.

```bash
sudo groupadd --system server-monitor
sudo usermod -aG server-monitor "$SM_USER"
```

Check:

```bash
getent group server-monitor       # shows SM_USER at the end
```

---

## Step 4. Backend

### 4a. Python packages

```bash
cd "$APP_DIR/backend"
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt
```

### 4b. Settings file

```bash
cp .env.example .env
chmod 600 .env
nano .env
```

Change these lines:

| Key | Value |
|---|---|
| `SERVICES` | services that exist here, see `systemctl list-units --type=service` |
| `DASHBOARD_URL` | `https://<SERVER_IP>/server-monitor/` |
| `ADMIN_EMAIL` | your email |
| `NOTIFY_EMAIL_DOMAINS` | `alletec.com,alletechno.com` |
| `SMTP_*` | company SMTP, or leave `SMTP_HOST` empty for no email |
| `BACKUP_DIR` | same as Step 0 |

Keep `ACCESS_GUARD=1`. If a value has `#`, `$` or a space, put it in single
quotes, for example `SMTP_PASSWORD='p@ss#1$x'`.

### 4c. Test run (stop it with Ctrl+C after the check)

```bash
.venv/bin/uvicorn main:app --host 127.0.0.1 --port 8010
```

Check, from a second terminal:

```bash
curl -s http://127.0.0.1:8010/api/health                     # {"ok":true...}
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8010/api/stats   # 401 = login needed
```

### 4d. Set the dashboard login (once)

One username and password. The password is kept only as a hash in
`backend/auth.json` (mode 600).

```bash
cd "$APP_DIR/backend"
.venv/bin/python auth.py set-login
```

It asks for a username and a password (at least 12 characters), twice. Run it
again any time to change them: everyone is logged out, no restart needed.

Check:

```bash
ls -l auth.json            # -rw------- SM_USER
```

---

## Step 5. Dashboard (Next.js with PM2)

```bash
cd "$APP_DIR/frontend"
npm ci
npm run build
pm2 start npm --name server-monitor-web -- start
pm2 save
```

Check:

```bash
pm2 ls                                                          # server-monitor-web online
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3006/server-monitor/   # 200
```

Start PM2 after a reboot:

```bash
pm2 startup systemd       # prints one sudo command: copy it and run it
pm2 save
```

---

## Step 6. Backend as a service

The unit uses numeric ids because domain user names (with `@`) upset systemd.
PATH must hold the folders of `pm2` (nvm) and `sudo`.

```bash
USER_PATH="$(dirname "$(command -v pm2)"):/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
sed -e "s|__UID__|$(id -u "$SM_USER")|" \
    -e "s|__GID__|$(id -g "$SM_USER")|" \
    -e "s|__APP_DIR__|$APP_DIR|g" \
    -e "s|__PATH__|$USER_PATH|" \
    "$APP_DIR/deploy/systemd/server-monitor.service" \
  | sudo tee /etc/systemd/system/server-monitor.service
sudo systemctl daemon-reload
sudo systemctl enable --now server-monitor
```

Check:

```bash
systemctl status server-monitor --no-pager        # active (running)
grep -n __ /etc/systemd/system/server-monitor.service   # nothing: all filled in
curl -s http://127.0.0.1:8010/api/health
```

If it fails: `journalctl -u server-monitor -n 50 --no-pager`.

---

## Step 7. Backup script and its settings

### 7a. Copy the scripts (root owned, so the dashboard user cannot change them)

```bash
sudo install -D -m 0755 -o root -g root "$APP_DIR/deploy/server-backup.sh" /usr/local/sbin/server-backup
sudo install -D -m 0755 -o root -g root "$APP_DIR/deploy/server-restore.sh" /usr/local/share/server-monitor/server-restore.sh
```

### 7b. Settings (root only)

```bash
sudo mkdir -p /etc/server-monitor
sudo tee /etc/server-monitor/backup.conf >/dev/null <<EOF
# Server Monitor backup settings. Root only.
BACKUP_DIR='$BACKUP_DIR'
BACKUP_KEEP_DAILY=7
BACKUP_KEEP_WEEKLY=4
BACKUP_EXTRA_PATHS=''
BACKUP_EXCLUDE='node_modules,.next,var/cache,var/page_cache,var/session,generated/code,generated/metadata'
BACKUP_DB_CNF=''
BACKUP_PATHS=auto
BACKUP_WEEKLY_DAY=7
BACKUP_VERIFY=1
SM_USER='$SM_USER'
SM_GROUP=server-monitor
SM_APP_DIR='$APP_DIR'
RESTORE_SCRIPT=/usr/local/share/server-monitor/server-restore.sh
EOF
sudo chmod 0644 /etc/server-monitor/backup.conf
```

### 7c. Backup folder

```bash
sudo mkdir -p "$BACKUP_DIR"
sudo chgrp server-monitor "$BACKUP_DIR"
sudo chmod 0750 "$BACKUP_DIR"
```

### 7d. MySQL (skip if `sudo mysql -e 'SELECT 1'` works)

Create a read-only backup user, in `sudo mysql` or as a MySQL admin:

```sql
CREATE USER 'smbackup'@'localhost' IDENTIFIED BY '<strong password>';
GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES, PROCESS, RELOAD ON *.* TO 'smbackup'@'localhost';
```

Then:

```bash
sudo tee /etc/server-monitor/backup.my.cnf >/dev/null <<'EOF'
[client]
user=smbackup
password=<strong password>
EOF
sudo chmod 600 /etc/server-monitor/backup.my.cnf
sudo sed -i "s|^BACKUP_DB_CNF=.*|BACKUP_DB_CNF=/etc/server-monitor/backup.my.cnf|" /etc/server-monitor/backup.conf
```

### 7e. First backup by hand

```bash
sudo /usr/local/sbin/server-backup --type manual
```

Check:

```bash
ls -lh "$BACKUP_DIR"                       # backup-...tar.gz and .sha256
cd "$BACKUP_DIR" && sudo sha256sum -c backup-*manual*.sha256
```

---

## Step 8. Let the dashboard start a backup

One sudo rule: this user may run exactly `server-backup --type manual`, nothing else.

```bash
sed "s|__USER__|$SM_USER|" "$APP_DIR/deploy/sudoers-server-monitor" > /tmp/sm-sudoers
sudo visudo -cf /tmp/sm-sudoers            # must say "parsed OK"
sudo install -m 0440 -o root -g root /tmp/sm-sudoers /etc/sudoers.d/server-monitor
rm /tmp/sm-sudoers
```

Check:

```bash
sudo -l -U "$SM_USER" | grep server-backup
```

Never put a broken file in `/etc/sudoers.d/`: it can lock sudo for everyone.
That is why `visudo -cf` comes first.

---

## Step 9. Daily backup timer

```bash
sudo install -m 0644 "$APP_DIR/deploy/systemd/server-backup.service" /etc/systemd/system/
sed "s|__TIME__|$BACKUP_TIME|" "$APP_DIR/deploy/systemd/server-backup.timer" \
  | sudo tee /etc/systemd/system/server-backup.timer
sudo systemctl daemon-reload
sudo systemctl enable --now server-backup.timer
```

Check:

```bash
systemctl list-timers server-backup.timer --no-pager     # shows the next run
```

---

## Step 10. HTTPS certificate for the IP

Self-signed, valid 10 years. The browser warns once.

```bash
sudo mkdir -p /etc/server-monitor/tls
sudo chmod 700 /etc/server-monitor/tls
sudo openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$SERVER_IP" \
  -addext "subjectAltName=IP:$SERVER_IP" \
  -keyout /etc/server-monitor/tls/key.pem -out /etc/server-monitor/tls/cert.pem
sudo chmod 600 /etc/server-monitor/tls/key.pem
```

Check:

```bash
sudo openssl x509 -in /etc/server-monitor/tls/cert.pem -noout -ext subjectAltName
```

---

## Step 11. Nginx

### 11a. Back up the current config

```bash
sudo tar czf /root/nginx-before-server-monitor.tar.gz /etc/nginx
```

### 11b. The two snippets

```bash
sudo mkdir -p /etc/nginx/snippets
sed "s|^__ALLOW__$|    allow $OFFICE_IP;|" "$APP_DIR/deploy/nginx/server-monitor-vpn.conf" \
  | sudo tee /etc/nginx/snippets/server-monitor-vpn.conf
sudo install -m 0644 "$APP_DIR/deploy/nginx/server-monitor-redirect.conf" /etc/nginx/snippets/
```

More than one office IP: open `/etc/nginx/snippets/server-monitor-vpn.conf`
and add one `allow <ip>;` line per IP, above `deny all;`.

### 11c. Find the default servers

```bash
sudo grep -rnE 'listen\s+[^;]*\b(80|443)\b[^;]*default_server' /etc/nginx/
```

### 11d. Port 443

- **A 443 `default_server` exists:** open that file and add this line inside its
  `server { }` block, after the `listen` lines:

  ```nginx
  include /etc/nginx/snippets/server-monitor-vpn.conf;
  ```

- **No 443 `default_server`:** add the ready-made one.

  ```bash
  # Nginx with conf.d (no sites-enabled folder)
  sudo install -m 0644 "$APP_DIR/deploy/nginx/server-monitor-ip.conf" /etc/nginx/conf.d/server-monitor-ip.conf

  # Nginx with sites-available / sites-enabled
  sudo install -m 0644 "$APP_DIR/deploy/nginx/server-monitor-ip.conf" /etc/nginx/sites-available/server-monitor-ip
  sudo ln -s /etc/nginx/sites-available/server-monitor-ip /etc/nginx/sites-enabled/server-monitor-ip
  ```

### 11e. Port 80

In the file with `listen 80 ... default_server`, add inside its `server { }` block:

```nginx
include /etc/nginx/snippets/server-monitor-redirect.conf;
```

This sends `http://<ip>/server-monitor` to HTTPS, and stops that site from
serving the project's own files.

### 11f. Other sites over the project folder

Only if the project stays inside a web folder. Find sites whose `root` is a
parent of `APP_DIR`:

```bash
sudo grep -rnE '^\s*root\s' /etc/nginx/
```

In each of those `server { }` blocks add:

```nginx
location ^~ /server-monitor { return 404; }
```

### 11g. Test, then reload

```bash
sudo nginx -t                     # must say "test is successful"
sudo systemctl reload nginx
```

If `nginx -t` fails, do not reload. Undo with:

```bash
sudo tar xzf /root/nginx-before-server-monitor.tar.gz -C /
sudo nginx -t
```

### 11h. realip warning

`allow` checks the real connection address. If this Nginx has
`set_real_ip_from`, it must trust only Cloudflare ranges. Otherwise a forged
header can pass as the office IP.

```bash
sudo grep -rn 'set_real_ip_from\|real_ip_header' /etc/nginx/
```

---

## Step 12. Firewall

Allow HTTPS only from the office / VPN IP (and Cloudflare, if you use it).

```bash
sudo ufw status numbered
sudo ufw allow from "$OFFICE_IP" to any port 443 proto tcp
```

---

## Step 13. Final checks

| Check | Command or action | Expected |
|---|---|---|
| Dashboard from VPN | open `https://<SERVER_IP>/server-monitor/` | login page after the certificate warning, then the dashboard |
| Dashboard from mobile data | same URL | blocked |
| Secret file | `curl -k -o /dev/null -w '%{http_code}\n' https://<SERVER_IP>/server-monitor/backend/.env` | 403 or 404 |
| Plain HTTP | `curl -sI http://<SERVER_IP>/server-monitor/ \| head -3` | 301 to https |
| Backup from the dashboard | click "Create backup", enter your email | progress bar, then email, then Download |
| Timer | `systemctl list-timers server-backup.timer` | next run at BACKUP_TIME |

---

## Way B. Own domain with the dashboard login

The dashboard takes over the whole domain: `https://dev.alletec.com/` opens the
login page, then the dashboard. No `/server-monitor` path, no Cloudflare Access.
Use a domain that serves nothing else: whatever it shows today stops at B4.

The domain must already have its Nginx server block with SSL.

Do Steps 0 to 9 first (with the login from Step 4d), but in Step 5 use B2
instead. Skip Steps 10 to 12: no IP door, no self-signed certificate.

### B1. Check the ports are free

```bash
sudo ss -ltnp | grep -E ':(3006|8010)\b'      # nothing, or only server-monitor
```

If another app already uses 3006 or 8010, stop here and pick other ports first.

### B2. Build the dashboard for the domain root (instead of Step 5)

`NEXT_PUBLIC_BASE_PATH=/` puts the dashboard at `/` instead of
`/server-monitor/`. Next.js bakes it in at build time, so build and start must
both get it.

```bash
cd "$APP_DIR/frontend"
npm ci
NEXT_PUBLIC_BASE_PATH=/ npm run build
pm2 delete server-monitor-web 2>/dev/null
NEXT_PUBLIC_BASE_PATH=/ pm2 start npm --name server-monitor-web -- start
pm2 save
pm2 startup systemd       # first time only: prints one sudo command, run it
```

Check:

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3006/    # 200
```

Later rebuilds: run the build with `NEXT_PUBLIC_BASE_PATH=/` again, then
`pm2 restart server-monitor-web` (PM2 keeps the value it was started with).

### B3. Backend settings

```bash
nano "$APP_DIR/backend/.env"
```

| Key | Value |
|---|---|
| `ACCESS_GUARD` | `1` |
| `COOKIE_SECURE` | `1` |
| `DASHBOARD_URL` | `https://dev.alletec.com/` |

```bash
sudo systemctl restart server-monitor
systemctl status server-monitor --no-pager
```

### B4. Nginx

```bash
sudo tar czf /root/nginx-before-server-monitor.tar.gz /etc/nginx
sudo mkdir -p /etc/nginx/snippets
sudo install -m 0644 "$APP_DIR/deploy/nginx/server-monitor-domain.conf" /etc/nginx/snippets/
```

Find the domain's server blocks:

```bash
sudo grep -rnE 'server_name[^;]*\bdev\.alletec\.com\b' /etc/nginx/
```

Open that file and change only the `server { }` block that has `listen 443 ssl`:

1. Keep `listen`, `server_name`, `ssl_certificate`, `ssl_certificate_key` and
   the other `ssl_*` lines.
2. Comment out (`#`) every `location ... { }` block, and `root` / `index` if present.
3. Add this line after `server_name`:

   ```nginx
   include /etc/nginx/snippets/server-monitor-domain.conf;
   ```

Leave the port 80 block as it is (it usually redirects to HTTPS).

The result looks like this:

```nginx
server {
    listen 443 ssl;
    server_name dev.alletec.com;
    ssl_certificate     /path/you/already/have/fullchain.pem;
    ssl_certificate_key /path/you/already/have/privkey.pem;

    include /etc/nginx/snippets/server-monitor-domain.conf;

    # location / { ...the old app... }
}
```

Then:

```bash
sudo nginx -t                     # must say "test is successful"
sudo systemctl reload nginx
```

`duplicate location "/"` from `nginx -t` means an old `location /` is still
there: comment it out. If anything else fails:
`sudo tar xzf /root/nginx-before-server-monitor.tar.gz -C /`.

### B5. Real visitor IP (only if the domain goes through Cloudflare)

Five wrong passwords block one IP for 15 minutes. Behind Cloudflare, Nginx sees
Cloudflare's IP unless told otherwise, and one bad guesser would block everyone
on that Cloudflare server. Check:

```bash
sudo grep -rn 'set_real_ip_from\|real_ip_header' /etc/nginx/
```

If nothing shows up, create `/etc/nginx/conf.d/cloudflare-realip.conf` with one
`set_real_ip_from <range>;` line per range from
https://www.cloudflare.com/ips-v4 and https://www.cloudflare.com/ips-v6, and
at the end:

```nginx
real_ip_header CF-Connecting-IP;
```

Trust only Cloudflare's ranges here: any other range could fake its IP.
Then `sudo nginx -t && sudo systemctl reload nginx`.

### B6. Checks

| Check | Command or action | Expected |
|---|---|---|
| Login page | open `https://dev.alletec.com/` | username and password form |
| API needs a login | `curl -s -o /dev/null -w '%{http_code}\n' https://dev.alletec.com/api/stats` | 401 |
| Health is open | `curl -s https://dev.alletec.com/api/health` | `{"ok":true,...}` |
| Wrong password | log in with a wrong password 6 times | 6th try: "Too many failed logins" |
| Good login | right username and password (from another network if you are blocked) | the dashboard |
| Log out | "Log out" button, then reload | login page |
| Backup | "Create backup", then Download | file downloads |
| Who tried | `journalctl -u server-monitor \| grep login` | `login ok` / `login failed` lines with the IP |

### B7. Good to know

- Change the username or password any time, no restart needed. Everyone is
  logged out:

  ```bash
  cd "$APP_DIR/backend" && .venv/bin/python auth.py set-login
  ```

- Forgot the password: run the same command on the server.
- A login lasts 12 hours (`SESSION_HOURS` in `.env`).
- Behind Cloudflare: a request that sends nothing for 100 seconds is closed.
  The live data sends every few seconds, so it stays open.
- Backup downloads send `Cache-Control: private, no-store`, so no proxy keeps
  a copy of the archive.

---

## Undo everything

```bash
pm2 delete server-monitor-web && pm2 save
sudo systemctl disable --now server-monitor server-backup.timer
sudo rm -f /etc/systemd/system/server-monitor.service \
           /etc/systemd/system/server-backup.service \
           /etc/systemd/system/server-backup.timer
sudo systemctl daemon-reload
sudo rm -f /etc/sudoers.d/server-monitor /usr/local/sbin/server-backup
sudo rm -rf /usr/local/share/server-monitor
sudo tar xzf /root/nginx-before-server-monitor.tar.gz -C /
sudo rm -f /etc/nginx/snippets/server-monitor-*.conf /etc/nginx/conf.d/server-monitor-ip.conf
sudo nginx -t && sudo systemctl reload nginx
```

`/etc/server-monitor` and the backups in `BACKUP_DIR` are left on purpose.
Delete them by hand only when you are sure.
