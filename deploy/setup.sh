#!/usr/bin/env bash
# Server Monitor setup. Safe to run again: it reads the current settings as defaults.
#
#   sudo ./deploy/setup.sh               install, or change settings
#   sudo ./deploy/setup.sh add-domain    add a Cloudflare Access domain later
#   sudo ./deploy/setup.sh --dry-run     show what would change, write nothing
#
# Every file change is shown as a diff and needs a "y" first.

set -Eeuo pipefail

APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DEPLOY="$APP_DIR/deploy"
ENV_FILE="$APP_DIR/backend/.env"
CONF_DIR=/etc/server-monitor
BACKUP_CONF="$CONF_DIR/backup.conf"
SNIPPETS=/etc/nginx/snippets
TS="$(date +%Y%m%d-%H%M%S)"
CMD=install
DRY=0
for a in "$@"; do
  case "$a" in
    add-domain) CMD=add-domain ;;
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) echo "Unknown argument: $a"; exit 2 ;;
  esac
done
[[ $EUID -eq 0 ]] || { echo "Run with sudo: sudo $0 $*"; exit 1; }

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
title() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
note() { printf '   %s\n' "$*"; }
warn() { printf '\033[33m   ! %s\033[0m\n' "$*"; }

prompt() {  # prompt VAR "Question" "default" [secret]
  local __var=$1 q=$2 def=${3:-} secret=${4:-} ans shown
  shown="$def"
  [[ -n "$secret" && -n "$def" ]] && shown="(keep current)"
  if [[ -n "$secret" ]]; then
    read -r -s -p "   $q${shown:+ [$shown]}: " ans < /dev/tty; echo
  else
    read -r -p "   $q${shown:+ [$shown]}: " ans < /dev/tty
  fi
  printf -v "$__var" '%s' "${ans:-$def}"
}

yesno() {  # yesno "Question" y|n -> 0 for yes
  local def=${2:-n} ans hint="[y/N]"
  [[ $def == y ]] && hint="[Y/n]"
  read -r -p "   $1 $hint " ans < /dev/tty
  ans="${ans:-$def}"
  [[ "$ans" =~ ^[Yy] ]]
}

getenv() {  # getenv KEY [file] -> current value without quotes
  local f=${2:-$ENV_FILE} v
  [[ -f "$f" ]] || return 0
  v="$(grep -E "^$1=" "$f" | tail -1 | cut -d= -f2- || true)"
  v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
  printf '%s' "$v"
}

envq() {  # quote a value for python-dotenv (single quotes = no $ expansion)
  local v=$1
  if [[ "$v" =~ ^[A-Za-z0-9_./:@,+=%-]*$ ]]; then
    printf '%s' "$v"
  elif [[ "$v" != *"'"* ]]; then
    printf "'%s'" "$v"
  else
    v="${v//\\/\\\\}"; v="${v//\"/\\\"}"; v="${v//\$/\\\$}"
    printf '"%s"' "$v"
  fi
}

CHANGED=()
install_file() {  # install_file <new file> <target> <mode> <owner> <group>
  local new=$1 target=$2 mode=$3 owner=$4 group=$5
  if [[ -f "$target" ]] && cmp -s "$new" "$target"; then
    note "unchanged: $target"
    return 0
  fi
  echo
  if [[ -f "$target" ]]; then
    note "changes for $target:"
    diff -u "$target" "$new" | sed 's/^/     /' || true
  else
    note "new file $target:"
    sed 's/^/     + /' "$new" | head -60
  fi
  if (( DRY )); then note "[dry-run] not written"; return 0; fi
  yesno "Write $target?" y || { warn "skipped $target"; return 1; }
  if [[ -f "$target" ]]; then
    cp -p "$target" "$target.bak-$TS"
    note "old copy: $target.bak-$TS"
  fi
  install -D -m "$mode" -o "$owner" -g "$group" "$new" "$target"
  CHANGED+=("$target")
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fill() {  # fill <template> <out> KEY=value ...  (replaces __KEY__)
  local tpl=$1 out=$2; shift 2
  cp "$tpl" "$out"
  local kv k v
  for kv in "$@"; do
    k=${kv%%=*}; v=${kv#*=}
    K="__${k}__" V="$v" python3 - "$out" <<'PY'
import os, sys
p = sys.argv[1]
s = open(p).read().replace(os.environ["K"], os.environ["V"])
open(p, "w").write(s)
PY
  done
}

nginx_files() {  # every real file Nginx loads
  local f
  for f in /etc/nginx/nginx.conf /etc/nginx/conf.d/*.conf /etc/nginx/sites-enabled/*; do
    [[ -e "$f" ]] && readlink -f "$f"
  done | sort -u
}

nginx_conf_dir() {
  if [[ -d /etc/nginx/sites-available && -d /etc/nginx/sites-enabled ]]; then echo sites
  else echo conf.d; fi
}

NGINX_BACKUPS=()
nginx_insert_include() {  # nginx_insert_include <file> <line no> <snippet path>
  local f=$1 n=$2 snip=$3
  if grep -qF "$snip" "$f"; then note "already included in $f"; return 0; fi
  echo
  note "add to $f after line $n:  include $snip;"
  sed -n "${n}p" "$f" | sed 's/^/     line: /'
  if (( DRY )); then note "[dry-run] not changed"; return 0; fi
  yesno "Change $f?" y || { warn "skipped, add it by hand"; return 0; }
  cp -p "$f" "$f.bak-$TS"
  NGINX_BACKUPS+=("$f")
  sed -i "${n}a\\    include $snip;" "$f"
}

nginx_test_or_rollback() {
  (( DRY )) && return 0
  command -v nginx >/dev/null || { warn "nginx not installed"; return 0; }
  if nginx -t; then
    if yesno "Reload Nginx now?" y; then systemctl reload nginx; fi
  else
    warn "nginx -t failed. Putting the old files back."
    local f
    for f in "${NGINX_BACKUPS[@]}"; do cp -p "$f.bak-$TS" "$f"; done
    for f in "${NGINX_NEW[@]}"; do rm -f "$f"; done
    nginx -t || true
    return 1
  fi
}

# ---------------------------------------------------------------------------
# add-domain
# ---------------------------------------------------------------------------
if [[ $CMD == add-domain ]]; then
  [[ -f "$ENV_FILE" ]] || { echo "Run the normal setup first."; exit 1; }
  title "Add a domain behind Cloudflare Access"
  note "Before this: in Cloudflare Zero Trust, create an Access application for the"
  note "domain and copy its 'Application Audience (AUD) Tag'."
  prompt DOMAIN "Domain or subdomain (e.g. monitor.example.com)" ""
  prompt CF_TEAM "Cloudflare team domain (e.g. myteam.cloudflareaccess.com)" "$(getenv CF_ACCESS_TEAM_DOMAIN)"
  prompt CF_AUD "Access application AUD tag" "$(getenv CF_ACCESS_AUD)"
  [[ -n "$DOMAIN" && -n "$CF_TEAM" && -n "$CF_AUD" ]] || { echo "All three are needed."; exit 1; }
  [[ "$DOMAIN" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "That does not look like a domain."; exit 1; }

  NGINX_NEW=()
  fill "$DEPLOY/nginx/server-monitor-domain.conf" "$TMP/domain.conf" "DOMAIN=$DOMAIN"
  if [[ $(nginx_conf_dir) == sites ]]; then
    target="/etc/nginx/sites-available/server-monitor-$DOMAIN"
    install_file "$TMP/domain.conf" "$target" 0644 root root && NGINX_NEW+=("$target")
    (( DRY )) || ln -sf "$target" "/etc/nginx/sites-enabled/server-monitor-$DOMAIN"
  else
    target="/etc/nginx/conf.d/server-monitor-$DOMAIN.conf"
    install_file "$TMP/domain.conf" "$target" 0644 root root && NGINX_NEW+=("$target")
  fi

  cp "$ENV_FILE" "$TMP/env"
  python3 - "$TMP/env" "$CF_TEAM" "$CF_AUD" <<'PY'
import sys
path, team, aud = sys.argv[1:]
lines = open(path).read().splitlines()
want = {"CF_ACCESS_TEAM_DOMAIN": team, "CF_ACCESS_AUD": aud}
out, seen = [], set()
for line in lines:
    key = line.split("=", 1)[0]
    if key in want:
        out.append(f"{key}={want[key]}"); seen.add(key)
    else:
        out.append(line)
out += [f"{k}={v}" for k, v in want.items() if k not in seen]
open(path, "w").write("\n".join(out) + "\n")
PY
  install_file "$TMP/env" "$ENV_FILE" 0600 "$(stat -c %u "$APP_DIR")" "$(stat -c %g "$APP_DIR")" || true
  nginx_test_or_rollback
  if (( ! DRY )) && yesno "Restart the backend so it picks up the new settings?" y; then
    systemctl restart server-monitor
  fi
  title "Next steps in Cloudflare"
  note "1. Tunnel > Public hostname: $DOMAIN -> http://localhost:80 (or your Nginx address)"
  note "2. Access > Applications: the policy should allow only your team's emails."
  note "3. Open https://$DOMAIN/ : Cloudflare login first, then the dashboard."
  exit 0
fi

# ---------------------------------------------------------------------------
# Install / reconfigure
# ---------------------------------------------------------------------------
title "Server Monitor setup ($APP_DIR)"
(( DRY )) && note "Dry run: nothing will be written."

case "$APP_DIR/" in
  /var/www/*|/srv/www/*|/usr/share/nginx/*)
    warn "The project is inside a web folder ($APP_DIR)."
    warn "If any Nginx site uses a parent folder as 'root', backend/.env can be downloaded."
    warn "Best: move it, e.g. to /opt/server-monitor. This setup also blocks /server-monitor on the IP." ;;
esac

# Tools the later steps need. Stop now instead of half way through.
missing=()
command -v nginx >/dev/null || missing+=("nginx (apt install nginx)")
command -v openssl >/dev/null || missing+=("openssl (apt install openssl)")
python3 -c 'import ensurepip' 2>/dev/null || missing+=("python venv (apt install python3-venv)")
command -v npm >/dev/null || missing+=("node + npm (Node 20 or newer)")
command -v pm2 >/dev/null || missing+=("pm2 (npm install -g pm2)")
if (( ${#missing[@]} )); then
  warn "Missing before setup can finish:"
  for m in "${missing[@]}"; do warn "  - $m"; done
  if (( DRY )); then note "Dry run continues anyway."; else exit 1; fi
fi

title "1. Who runs it"
prompt SM_USER "Linux user that runs the dashboard (and owns PM2)" "$(stat -c %U "$APP_DIR")"
id "$SM_USER" >/dev/null 2>&1 || { echo "User $SM_USER does not exist."; exit 1; }
SM_UID="$(id -u "$SM_USER")"
SM_GID="$(id -g "$SM_USER")"
# A dedicated group owns the backups. The user's primary group can be shared
# by many people (e.g. "domain users"), and backups hold every secret.
SM_GROUP=server-monitor
if ! getent group "$SM_GROUP" >/dev/null; then
  note "Creating group $SM_GROUP (only it can read backups)"
  (( DRY )) || groupadd --system "$SM_GROUP"
fi
if ! id -nG "$SM_USER" | tr ' ' '\n' | grep -qx "$SM_GROUP"; then
  (( DRY )) || usermod -aG "$SM_GROUP" "$SM_USER"
fi
USER_PATH="$(runuser -u "$SM_USER" -- bash -lc 'echo $PATH' 2>/dev/null || echo /usr/local/bin:/usr/bin:/bin)"
for d in /usr/local/sbin /usr/sbin /sbin; do [[ ":$USER_PATH:" == *":$d:"* ]] || USER_PATH="$USER_PATH:$d"; done

title "2. Access"
def_ip="$(getenv DASHBOARD_URL | sed -nE 's#https?://([^/]+)/.*#\1#p')"
[[ -z "$def_ip" ]] && def_ip="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)"
prompt SERVER_IP "Server IP you will open in the browser" "$def_ip"
def_office="$(grep -hoP '^\s*allow\s+\K[^;]+' "$SNIPPETS/server-monitor-vpn.conf" 2>/dev/null | paste -sd, - || true)"
prompt OFFICE_IPS "Office / VPN public IPs allowed to open it (comma separated)" "$def_office"
[[ -n "$OFFICE_IPS" ]] || { echo "At least one office/VPN IP is needed."; exit 1; }
ALLOW_LINES=""
IFS=',' read -ra ips <<< "$OFFICE_IPS"
for ip in "${ips[@]}"; do
  ip="$(echo "$ip" | xargs)"
  [[ "$ip" =~ ^[0-9a-fA-F:.]+(/[0-9]+)?$ ]] || { echo "Not an IP: $ip"; exit 1; }
  ALLOW_LINES+="    allow $ip;"$'\n'
done
ALLOW_LINES="${ALLOW_LINES%$'\n'}"

title "3. Notifications"
prompt ADMIN_EMAIL "Admin email(s), comma separated" "$(getenv ADMIN_EMAIL)"
def_domains="$(getenv NOTIFY_EMAIL_DOMAINS)"
[[ -z "$def_domains" && -n "$ADMIN_EMAIL" ]] && def_domains="$(echo "$ADMIN_EMAIL" | tr ',' '\n' | sed -n 's/.*@//p' | sort -u | paste -sd, -)"
prompt NOTIFY_EMAIL_DOMAINS "Email domains allowed in the backup popup" "$def_domains"
prompt SMTP_HOST "SMTP host (empty = no email)" "$(getenv SMTP_HOST)"
SMTP_PORT="$(getenv SMTP_PORT)"; SMTP_SECURITY="$(getenv SMTP_SECURITY)"
SMTP_USER="$(getenv SMTP_USER)"; SMTP_PASSWORD="$(getenv SMTP_PASSWORD)"; SMTP_FROM="$(getenv SMTP_FROM)"
if [[ -n "$SMTP_HOST" ]]; then
  prompt SMTP_PORT "SMTP port" "${SMTP_PORT:-587}"
  prompt SMTP_SECURITY "Security: starttls, ssl or none" "${SMTP_SECURITY:-starttls}"
  prompt SMTP_USER "SMTP user" "$SMTP_USER"
  prompt SMTP_PASSWORD "SMTP password" "$SMTP_PASSWORD" secret
  prompt SMTP_FROM "From address" "${SMTP_FROM:-$SMTP_USER}"
fi
prompt TELEGRAM_BOT_TOKEN "Telegram bot token (optional)" "$(getenv TELEGRAM_BOT_TOKEN)" secret
TELEGRAM_CHAT_ID="$(getenv TELEGRAM_CHAT_ID)"
[[ -n "$TELEGRAM_BOT_TOKEN" ]] && prompt TELEGRAM_CHAT_ID "Telegram chat id" "$TELEGRAM_CHAT_ID"
prompt SLACK_WEBHOOK_URL "Slack webhook URL (optional)" "$(getenv SLACK_WEBHOOK_URL)" secret
prompt TEAMS_WEBHOOK_URL "Teams webhook URL (optional)" "$(getenv TEAMS_WEBHOOK_URL)" secret

title "4. What to watch"
detected="$(systemctl list-units --type=service --state=active --no-legend 2>/dev/null \
  | awk '{print $1}' | sed 's/\.service$//' \
  | grep -E '^(nginx|apache2|httpd|mysql|mariadb|postgresql|php[0-9.]*-fpm|redis-server|cloudflared|opensearch|elasticsearch|supervisor|docker)$' \
  | paste -sd, - || true)"
def_services="$(getenv SERVICES)"
prompt SERVICES "systemd services to watch" "${def_services:-$detected}"
def_logs="$(getenv LOG_FILES)"
if [[ -z "$def_logs" ]]; then
  def_logs=""
  [[ -f /var/log/nginx/error.log ]] && def_logs="nginx-error=/var/log/nginx/error.log"
  [[ -f /var/log/nginx/access.log ]] && def_logs="${def_logs:+$def_logs,}nginx-access=/var/log/nginx/access.log"
fi
prompt LOG_FILES "Log files to show (name=path, comma separated)" "$def_logs"
prompt DISK_MOUNTS "Disks to show (mount points)" "$(getenv DISK_MOUNTS || true)"
DISK_MOUNTS="${DISK_MOUNTS:-/}"

title "5. Backups"
prompt BACKUP_TIME "Daily backup time, server time HH:MM (server timezone: $(date +%Z))" \
  "$(sed -nE 's/^OnCalendar=\*-\*-\* ([0-9:]{5}):00/\1/p' /etc/systemd/system/server-backup.timer 2>/dev/null || true)"
BACKUP_TIME="${BACKUP_TIME:-02:00}"
[[ "$BACKUP_TIME" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { echo "Use HH:MM, like 02:00"; exit 1; }
prompt BACKUP_DIR "Where to keep backups (outside the web root)" "$(getenv BACKUP_DIR "$BACKUP_CONF" || true)"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/server-monitor}"
prompt BACKUP_KEEP_DAILY "How many daily backups to keep" "$(getenv BACKUP_KEEP_DAILY "$BACKUP_CONF")"
prompt BACKUP_KEEP_WEEKLY "How many weekly (Sunday) backups to keep" "$(getenv BACKUP_KEEP_WEEKLY "$BACKUP_CONF")"
BACKUP_KEEP_DAILY="${BACKUP_KEEP_DAILY:-7}"; BACKUP_KEEP_WEEKLY="${BACKUP_KEEP_WEEKLY:-4}"
prompt BACKUP_EXTRA_PATHS "Extra folders to include (auto-discovery covers the usual ones)" "$(getenv BACKUP_EXTRA_PATHS "$BACKUP_CONF")"
prompt BACKUP_EXCLUDE "Folders to skip" \
  "$(getenv BACKUP_EXCLUDE "$BACKUP_CONF")"
BACKUP_EXCLUDE="${BACKUP_EXCLUDE:-node_modules,.next,var/cache,var/page_cache,var/session,generated/code,generated/metadata}"
BACKUP_DB_CNF="$(getenv BACKUP_DB_CNF "$BACKUP_CONF")"
if command -v mysql >/dev/null; then
  if mysql -N -B -e 'SELECT 1' >/dev/null 2>&1; then
    note "MySQL/MariaDB: root can log in, databases will be backed up."
  elif [[ -n "$BACKUP_DB_CNF" && -f "$BACKUP_DB_CNF" ]]; then
    note "MySQL/MariaDB: using $BACKUP_DB_CNF"
  else
    warn "root cannot log in to MySQL without a password."
    note "Create a read-only backup user (run in mysql as an admin):"
    note "  CREATE USER 'smbackup'@'localhost' IDENTIFIED BY '<strong password>';"
    note "  GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES, PROCESS, RELOAD ON *.* TO 'smbackup'@'localhost';"
    note "Then put it in $CONF_DIR/backup.my.cnf (mode 600):"
    note "  [client]"
    note "  user=smbackup"
    note "  password=<strong password>"
    BACKUP_DB_CNF="$CONF_DIR/backup.my.cnf"
  fi
fi

# ---------------------------------------------------------------------------
title "6. Writing files"
# ---------------------------------------------------------------------------
cat > "$TMP/env" <<EOF
# Written by deploy/setup.sh on $(date -Is). Run it again to change settings.

SAMPLE_INTERVAL=$(envq "$(getenv SAMPLE_INTERVAL || true)")
STORE_EVERY=$(envq "$(getenv STORE_EVERY || true)")
RETENTION_DAYS=$(envq "$(getenv RETENTION_DAYS || true)")
DB_PATH=$(envq "$(getenv DB_PATH || true)")
DISK_MOUNTS=$(envq "$DISK_MOUNTS")
SERVICES=$(envq "$SERVICES")
PM2=1
LOG_FILES=$(envq "$LOG_FILES")
JOURNAL=1

ACCESS_GUARD=1
CF_ACCESS_TEAM_DOMAIN=$(envq "$(getenv CF_ACCESS_TEAM_DOMAIN)")
CF_ACCESS_AUD=$(envq "$(getenv CF_ACCESS_AUD)")
CORS_ORIGINS=
DASHBOARD_URL=$(envq "https://$SERVER_IP/server-monitor/")

CPU_ALERT=$(envq "$(getenv CPU_ALERT || true)")
MEM_ALERT=$(envq "$(getenv MEM_ALERT || true)")
DISK_ALERT=$(envq "$(getenv DISK_ALERT || true)")
DISK_FULL_ALERT_DAYS=$(envq "$(getenv DISK_FULL_ALERT_DAYS || true)")
ALERT_COOLDOWN=$(envq "$(getenv ALERT_COOLDOWN || true)")

ADMIN_EMAIL=$(envq "$ADMIN_EMAIL")
NOTIFY_EMAIL_DOMAINS=$(envq "$NOTIFY_EMAIL_DOMAINS")
SMTP_HOST=$(envq "$SMTP_HOST")
SMTP_PORT=$(envq "$SMTP_PORT")
SMTP_SECURITY=$(envq "$SMTP_SECURITY")
SMTP_USER=$(envq "$SMTP_USER")
SMTP_PASSWORD=$(envq "$SMTP_PASSWORD")
SMTP_FROM=$(envq "$SMTP_FROM")
TELEGRAM_BOT_TOKEN=$(envq "$TELEGRAM_BOT_TOKEN")
TELEGRAM_CHAT_ID=$(envq "$TELEGRAM_CHAT_ID")
SLACK_WEBHOOK_URL=$(envq "$SLACK_WEBHOOK_URL")
TEAMS_WEBHOOK_URL=$(envq "$TEAMS_WEBHOOK_URL")

BACKUP_DIR=$(envq "$BACKUP_DIR")
BACKUP_SCRIPT=/usr/local/sbin/server-backup
EOF
# Empty numeric settings fall back to the defaults in main.py.
sed -i -E '/^(SAMPLE_INTERVAL|STORE_EVERY|RETENTION_DAYS|DB_PATH|CPU_ALERT|MEM_ALERT|DISK_ALERT|DISK_FULL_ALERT_DAYS|ALERT_COOLDOWN)=$/d' "$TMP/env"
install_file "$TMP/env" "$ENV_FILE" 0600 "$SM_UID" "$SM_GID" || true

{
  echo "# Server Monitor backup settings. Written by deploy/setup.sh. Root only."
  for k in BACKUP_DIR BACKUP_KEEP_DAILY BACKUP_KEEP_WEEKLY BACKUP_EXTRA_PATHS BACKUP_EXCLUDE BACKUP_DB_CNF; do
    printf '%s=%q\n' "$k" "${!k}"
  done
  printf 'BACKUP_PATHS=auto\nBACKUP_WEEKLY_DAY=7\nBACKUP_VERIFY=1\n'
  printf 'SM_USER=%q\nSM_GROUP=%q\nSM_APP_DIR=%q\n' "$SM_USER" "$SM_GROUP" "$APP_DIR"
  printf 'RESTORE_SCRIPT=/usr/local/share/server-monitor/server-restore.sh\n'
} > "$TMP/backup.conf"
install_file "$TMP/backup.conf" "$BACKUP_CONF" 0644 root root || true

install_file "$DEPLOY/server-backup.sh" /usr/local/sbin/server-backup 0755 root root || true
install_file "$DEPLOY/server-restore.sh" /usr/local/share/server-monitor/server-restore.sh 0755 root root || true

fill "$DEPLOY/sudoers-server-monitor" "$TMP/sudoers" "USER=$SM_USER"
if visudo -cf "$TMP/sudoers" >/dev/null; then
  install_file "$TMP/sudoers" /etc/sudoers.d/server-monitor 0440 root root || true
else
  warn "sudoers rule did not validate; dashboard backups will not start. Check $DEPLOY/sudoers-server-monitor"
fi

if (( ! DRY )); then
  mkdir -p "$BACKUP_DIR"
  chmod 0750 "$BACKUP_DIR"
  chgrp -- "$SM_GROUP" "$BACKUP_DIR"
fi

# --- TLS certificate for the IP ---------------------------------------------
if [[ ! -f "$CONF_DIR/tls/cert.pem" ]] || ! openssl x509 -in "$CONF_DIR/tls/cert.pem" -noout -text 2>/dev/null | grep -q "IP Address:$SERVER_IP"; then
  note "Creating a self-signed certificate for $SERVER_IP (valid 10 years)"
  if (( ! DRY )); then
    mkdir -p "$CONF_DIR/tls"
    chmod 700 "$CONF_DIR/tls"
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$SERVER_IP" \
      -addext "subjectAltName=IP:$SERVER_IP" \
      -keyout "$CONF_DIR/tls/key.pem" -out "$CONF_DIR/tls/cert.pem" 2>/dev/null
    chmod 600 "$CONF_DIR/tls/key.pem"
  fi
fi

# --- Nginx -------------------------------------------------------------------
title "7. Nginx"
NGINX_NEW=()
if command -v nginx >/dev/null; then
  fill "$DEPLOY/nginx/server-monitor-vpn.conf" "$TMP/vpn.conf" "ALLOW=$ALLOW_LINES"
  install_file "$TMP/vpn.conf" "$SNIPPETS/server-monitor-vpn.conf" 0644 root root || true
  install_file "$DEPLOY/nginx/server-monitor-redirect.conf" "$SNIPPETS/server-monitor-redirect.conf" 0644 root root || true

  mapfile -t NFILES < <(nginx_files)
  # Port 80 default server: send /server-monitor to HTTPS.
  hit80="$(grep -HnE '^\s*listen\s+(0\.0\.0\.0:)?80\b[^;]*default_server' "${NFILES[@]}" 2>/dev/null | head -1 || true)"
  if [[ -n "$hit80" ]]; then
    nginx_insert_include "${hit80%%:*}" "$(echo "$hit80" | cut -d: -f2)" "$SNIPPETS/server-monitor-redirect.conf"
  else
    warn "No 'listen 80 default_server' found. Plain http://$SERVER_IP/server-monitor will not redirect."
  fi
  # Port 443 default server: the dashboard itself.
  hit443="$(grep -HnE '^\s*listen\s+(0\.0\.0\.0:)?443\b[^;]*default_server' "${NFILES[@]}" 2>/dev/null | head -1 || true)"
  if [[ -n "$hit443" && "${hit443%%:*}" != */server-monitor-ip.conf ]]; then
    note "Using the existing HTTPS default server in ${hit443%%:*} (its own certificate)."
    nginx_insert_include "${hit443%%:*}" "$(echo "$hit443" | cut -d: -f2)" "$SNIPPETS/server-monitor-vpn.conf"
  else
    if [[ $(nginx_conf_dir) == sites ]]; then
      target=/etc/nginx/sites-available/server-monitor-ip
    else
      target=/etc/nginx/conf.d/server-monitor-ip.conf
    fi
    [[ -f "$target" ]] || NGINX_NEW+=("$target")
    install_file "$DEPLOY/nginx/server-monitor-ip.conf" "$target" 0644 root root || true
    [[ $(nginx_conf_dir) == sites && $DRY -eq 0 ]] && ln -sf "$target" /etc/nginx/sites-enabled/server-monitor-ip
  fi
  # Other sites whose web root holds this project can still serve its files.
  while read -r f; do
    warn "$f has a 'root' that contains $APP_DIR. Add this inside its server block:"
    warn "    location ^~ /server-monitor { return 404; }"
  done < <(for f in "${NFILES[@]}"; do
             grep -hoP '^\s*root\s+\K[^;]+' "$f" 2>/dev/null | while read -r r; do
               r="${r%/}"; [[ -n "$r" && "$APP_DIR" == "$r"/* ]] && echo "$f"
             done
           done | sort -u | grep -v -F -f <(grep -lF "server-monitor-" "${NFILES[@]}" 2>/dev/null || true) || true)
  nginx_test_or_rollback || warn "Nginx was not changed. Fix the error above and run setup again."
else
  warn "Nginx is not installed. Install it and run setup again."
fi

# --- systemd -------------------------------------------------------------------
title "8. Services"
fill "$DEPLOY/systemd/server-monitor.service" "$TMP/sm.service" \
  "UID=$SM_UID" "GID=$SM_GID" "APP_DIR=$APP_DIR" "PATH=$USER_PATH"
install_file "$TMP/sm.service" /etc/systemd/system/server-monitor.service 0644 root root || true
install_file "$DEPLOY/systemd/server-backup.service" /etc/systemd/system/server-backup.service 0644 root root || true
fill "$DEPLOY/systemd/server-backup.timer" "$TMP/timer" "TIME=$BACKUP_TIME"
install_file "$TMP/timer" /etc/systemd/system/server-backup.timer 0644 root root || true

if (( ! DRY )); then
  systemctl daemon-reload
  systemctl enable --now server-backup.timer >/dev/null
  note "Daily backup: $(systemctl list-timers server-backup.timer --no-legend | awk '{print "next run", $1, $2, $3}')"

  if [[ ! -x "$APP_DIR/backend/.venv/bin/uvicorn" ]] || yesno "Install/update Python packages for the backend?" n; then
    note "Setting up the Python environment"
    runuser -u "$SM_USER" -- python3 -m venv "$APP_DIR/backend/.venv"
    runuser -u "$SM_USER" -- "$APP_DIR/backend/.venv/bin/pip" install -q -r "$APP_DIR/backend/requirements.txt"
  fi
  systemctl enable server-monitor >/dev/null
  if yesno "Restart the backend now?" y; then systemctl restart server-monitor; fi

  if yesno "Build the dashboard (npm ci + npm run build) and (re)start it with PM2?" y; then
    runuser -u "$SM_USER" -- bash -lc "cd '$APP_DIR/frontend' && npm ci && npm run build"
    runuser -u "$SM_USER" -- bash -lc "cd '$APP_DIR/frontend' && (pm2 restart server-monitor-web 2>/dev/null || pm2 start npm --name server-monitor-web -- start) && pm2 save"
  fi
fi

# ---------------------------------------------------------------------------
title "Done"
# ---------------------------------------------------------------------------
note "Dashboard: https://$SERVER_IP/server-monitor/   (from the office / VPN only)"
note "The browser warns once about the self-signed certificate: choose 'Proceed'."
echo
note "Firewall: allow HTTPS only from the office/VPN IPs (and Cloudflare, if you use it):"
for ip in "${ips[@]}"; do note "  sudo ufw allow from $(echo "$ip" | xargs) to any port 443 proto tcp"; done
echo
note "Test a backup now:    sudo /usr/local/sbin/server-backup --type manual"
note "Add a domain later:   sudo $0 add-domain"
(( ${#CHANGED[@]} )) && { echo; note "Files changed:"; printf '     %s\n' "${CHANGED[@]}"; }
exit 0
