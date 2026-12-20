#!/usr/bin/env bash
# Server Monitor: restore in one command, on the new (or test) server.
#
#   sudo bash easy-restore.sh --test root@OLD_SERVER_IP      # test VM: fetch the newest backup and restore it
#   sudo bash easy-restore.sh root@OLD_SERVER_IP             # real recovery onto a new server
#   sudo bash easy-restore.sh --test /root/backup-....tar.gz  # a backup that is already here
#   sudo bash easy-restore.sh --test --dir /data/backups root@OLD_SERVER_IP   # backups in another folder
#
# It does, in order:
#   1. gets the newest backup from the old server over SSH (resumes if cut off)
#   2. checks free space and takes restore.sh out of the backup
#   3. with --test: stops cron, blocks outgoing mail, keeps this VM's SSH keys
#   4. asks once, then runs restore.sh --yes (Cloudflare Tunnel and firewall stay off)
#   5. checks Node, npm, pm2, Composer, git, nginx, services, databases, PM2 apps
#      and prints one report
#
# Runs inside tmux, so a dropped SSH session does not stop it:
#   sudo tmux attach -t server-restore

set -Eeuo pipefail

TEST=0
SOURCE=""
REMOTE_DIR=""
ARGS=("$@")
while [[ $# -gt 0 ]]; do
  case "$1" in
    --test) TEST=1; shift ;;
    --dir=*) REMOTE_DIR="${1#--dir=}"; shift ;;
    --dir) REMOTE_DIR="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    -*) echo "Unknown option: $1"; exit 2 ;;
    *) SOURCE="$1"; shift ;;
  esac
done
set -- "${ARGS[@]}"
[[ -n "$SOURCE" ]] || { echo "Usage: sudo bash $0 [--test] root@OLD_SERVER_IP | backup.tar.gz"; exit 2; }
[[ $EUID -eq 0 ]] || { echo "Run as root: sudo bash $0 $*"; exit 1; }

# --- Run inside tmux -----------------------------------------------------------
if [[ -z "${TMUX:-}" && -z "${EASY_RESTORE_NO_TMUX:-}" ]]; then
  if ! command -v tmux >/dev/null; then
    echo "Installing tmux (keeps the restore running if SSH drops)"
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq tmux >/dev/null 2>&1 || true
  fi
  if command -v tmux >/dev/null; then
    if tmux has-session -t server-restore 2>/dev/null; then
      echo "A restore is already running. Watch it with: sudo tmux attach -t server-restore"
      exit 1
    fi
    self="$(realpath "$0")"
    printf -v cmd '%q ' bash "$self" "$@"
    exec tmux new-session -s server-restore "EASY_RESTORE_NO_TMUX=1 $cmd; echo; read -r -p 'Press Enter to close this window. ' _"
  fi
fi

HERE="/root/server-restore"
mkdir -p "$HERE"
chmod 700 "$HERE"
LOG="$HERE/restore-$(date +%Y%m%d-%H%M%S).log"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

say() { printf '\n==== %s\n' "$*"; }
ok() { printf '   OK    %s\n' "$*"; }
bad() { printf '   FAIL  %s\n' "$*"; FAILS=$((FAILS + 1)); }
FAILS=0

# ==============================================================================
say "1/5 Get the backup"
# ==============================================================================
if [[ -f "$SOURCE" ]]; then
  ARCHIVE="$(realpath "$SOURCE")"
  echo "   Using $ARCHIVE"
else
  REMOTE="$SOURCE"
  echo "   Connecting to $REMOTE (it may ask for its password)"
  if [[ -z "$REMOTE_DIR" ]]; then
    # Read backup.conf the way server-backup does (it is a shell file), so
    # 'export', spaces, quotes and comments after the value all work.
    REMOTE_DIR="$(ssh "$REMOTE" bash -s <<'EOS' || true
. /etc/server-monitor/backup.conf >/dev/null 2>&1
echo "${BACKUP_DIR:-}"
EOS
)"
    REMOTE_DIR="${REMOTE_DIR:-/var/backups/server-monitor}"
  fi
  REMOTE_DIR="${REMOTE_DIR%/}"
  echo "   Backup folder on the server: $REMOTE_DIR"
  NAME="$(ssh "$REMOTE" "ls -1t '$REMOTE_DIR'/backup-*.tar.gz 2>/dev/null | head -1" | xargs -r basename || true)"
  [[ -n "$NAME" ]] || { echo "   No backup-*.tar.gz in $REMOTE:$REMOTE_DIR"; echo "   If it is in another folder: --dir /that/folder"; exit 1; }
  echo "   Newest backup: $NAME"
  ARCHIVE="$HERE/$NAME"
  if ssh "$REMOTE" 'command -v rsync' >/dev/null 2>&1 && { command -v rsync >/dev/null || apt-get install -y -qq rsync >/dev/null 2>&1; }; then
    rsync -e ssh --partial --info=progress2 "$REMOTE:$REMOTE_DIR/$NAME" "$HERE/"
  else
    scp "$REMOTE:$REMOTE_DIR/$NAME" "$HERE/"
  fi
  # The checksum file is optional: restore only skips the check without it.
  scp -q "$REMOTE:$REMOTE_DIR/$NAME.sha256" "$HERE/" 2>/dev/null \
    || echo "   No $NAME.sha256 next to it on the server: the checksum check is skipped"
fi
[[ -f "$ARCHIVE" ]] || { echo "   Backup file not found: $ARCHIVE"; exit 1; }

# ==============================================================================
say "2/5 Check space and unpack the restore script"
# ==============================================================================
size=$(stat -c %s "$ARCHIVE")
free=$(df -PB1 / | awk 'NR==2 {print $4}')
echo "   Backup $(numfmt --to=iec "$size"), free on / $(numfmt --to=iec "$free")"
if (( free < size * 2 )); then
  echo "   !! Probably not enough space: the unpacked files are bigger than the backup."
  read -r -p "   Continue anyway? [y/N] " a < /dev/tty
  [[ "$a" =~ ^[Yy] ]] || exit 1
fi
META="$HERE/meta-$(date +%s)"
mkdir -p "$META"
tar -xzf "$ARCHIVE" -C "$META" --occurrence restore.sh meta/manifest.json
RESTORE="$META/restore.sh"
if ! grep -q 'if want tools' "$RESTORE"; then
  if [[ -f "$SCRIPT_DIR/server-restore.sh" ]] && grep -q 'if want tools' "$SCRIPT_DIR/server-restore.sh"; then
    echo "   The restore script inside this backup is old, using $SCRIPT_DIR/server-restore.sh"
    RESTORE="$SCRIPT_DIR/server-restore.sh"
  else
    echo "   !! This backup has an old restore script: Node, npm, pm2 and Composer will not be installed."
    echo "      Better: install the new scripts on the old server and take a new backup (README, Backups)."
    read -r -p "   Continue anyway? [y/N] " a < /dev/tty
    [[ "$a" =~ ^[Yy] ]] || exit 1
  fi
else
  # New backup: these lists exist, use them for the final checks.
  tar -xzf "$ARCHIVE" -C "$META" --occurrence meta/nvm.txt meta/tools.txt 2>/dev/null || true
fi
chmod 700 "$RESTORE"
python3 - "$META/meta/manifest.json" <<'PY'
import json, sys, time
m = json.load(open(sys.argv[1]))
print("   From server: %s, made %s (%s)" % (m.get("host"), time.strftime("%Y-%m-%d %H:%M", time.localtime(m.get("created", 0))), m.get("type")))
dbs = [d for d in m.get("databases", []) if d.endswith(".sql.gz")]
print("   Folders: %d, database dumps: %d" % (len(m.get("paths", [])), len(dbs)))
PY

# ==============================================================================
say "3/5 Safety"
# ==============================================================================
KEYS="$HERE/ssh-keys-before"
mkdir -p "$KEYS"
for f in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
  [[ -f "$f" ]] && install -D -m 600 "$f" "$KEYS$f"
done
echo "   Saved this machine's SSH keys (added back after the restore, so you can still log in)"
if (( TEST )); then
  systemctl stop cron 2>/dev/null || true
  echo "   Test mode: cron stopped (the old server's cron jobs will not run here)"
  for port in 25 465 587; do
    iptables -C OUTPUT -p tcp --dport "$port" -j REJECT 2>/dev/null \
      || iptables -I OUTPUT -p tcp --dport "$port" -j REJECT
  done
  echo "   Test mode: outgoing mail ports 25, 465, 587 blocked until reboot"
else
  echo "   Real mode: cron and mail stay on. Use --test on a test machine."
fi
echo
echo "   This overwrites files, settings and databases on $(hostname) with the backup."
echo "   The Cloudflare Tunnel and the old firewall rules are NOT switched on."
read -r -p "   Type 'restore' to start: " confirm < /dev/tty
[[ "$confirm" == restore ]] || { echo "Stopped."; exit 1; }

# ==============================================================================
say "4/5 Restore (log: $LOG)"
# ==============================================================================
set +e
bash "$RESTORE" --yes "$ARCHIVE" 2>&1 | tee "$LOG"
rc=${PIPESTATUS[0]}
set -e

# SSH keys of this machine back in, next to the restored ones.
for f in $(cd "$KEYS" && find . -type f -name authorized_keys | sed 's,^\.,,'); do
  mkdir -p "$(dirname "$f")"
  touch "$f"
  while IFS= read -r line; do
    [[ -n "$line" ]] && ! grep -qxF -- "$line" "$f" && echo "$line" >> "$f"
  done < "$KEYS$f"
  owner="$(stat -c %U "$(dirname "$(dirname "$f")")")"
  chown "$owner": "$f" 2>/dev/null || true
  chmod 600 "$f"
done
(( TEST )) && systemctl stop cron 2>/dev/null || true

# ==============================================================================
say "5/5 Checks"
# ==============================================================================
(( rc == 0 )) && ok "restore script finished" || bad "restore script stopped (exit $rc): see the end of $LOG"

as_nvm() {  # as_nvm <user> <home> <code>
  local u="$1" h="$2" code="$3"
  if [[ "$u" == root ]]; then
    env HOME="$h" NVM_DIR="$h/.nvm" bash -c '. "$NVM_DIR/nvm.sh" >/dev/null 2>&1; '"$code"
  else
    runuser -u "$u" -- env HOME="$h" NVM_DIR="$h/.nvm" bash -c '. "$NVM_DIR/nvm.sh" >/dev/null 2>&1; '"$code"
  fi
}

# Node, npm, pm2 for every user that had nvm
if [[ -s "$META/meta/nvm.txt" ]]; then
  declare -A seen=()
  while IFS=$'\t' read -r u h _ _ ver globals; do
    [[ -n "${seen[$u]:-}" ]] && continue
    seen[$u]=1
    v="$(as_nvm "$u" "$h" 'node -v; npm -v' 2>/dev/null | tr '\n' ' ' || true)"
    [[ "$v" == v* ]] && ok "Node and npm for $u: $v" || bad "Node/npm for $u not working"
    if grep -qP "^\Q$u\E\t.*\bpm2@" "$META/meta/nvm.txt"; then
      p="$(as_nvm "$u" "$h" 'pm2 -v' 2>/dev/null | tail -1 || true)"
      [[ -n "$p" ]] && ok "pm2 for $u: $p" || bad "pm2 for $u not installed"
    fi
  done < "$META/meta/nvm.txt"
fi
# Other tools the old server had
if [[ -s "$META/meta/tools.txt" ]]; then
  while IFS=$'\t' read -r t p _; do
    case "$t" in node|npm|pm2|yarn|pnpm) continue ;; esac
    if command -v "$t" >/dev/null || [[ -x "$p" ]]; then ok "$t"; else bad "$t missing (was $p)"; fi
  done < "$META/meta/tools.txt"
fi
# Web server
if command -v nginx >/dev/null; then
  nginx -t >/dev/null 2>&1 && ok "nginx config" || bad "nginx -t fails: run nginx -t"
  systemctl is-active --quiet nginx && ok "nginx running" || bad "nginx not running"
fi
# Services
failed="$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
[[ -z "${failed// }" ]] && ok "no failed services" || bad "failed services: $failed"
# Databases
want_dbs="$(python3 -c 'import json,sys; print(" ".join(d[6:-7] for d in json.load(open(sys.argv[1])).get("databases", []) if d.startswith("mysql-") and d.endswith(".sql.gz")))' "$META/meta/manifest.json")"
if [[ -n "$want_dbs" ]]; then
  have_dbs=" $(mysql -N -B -e 'SHOW DATABASES' 2>/dev/null | tr '\n' ' ') "
  missing=""
  for d in $want_dbs; do [[ "$have_dbs" == *" $d "* ]] || missing+="$d "; done
  n=$(wc -w <<< "$want_dbs")
  [[ -z "$missing" ]] && ok "all $n MySQL databases are here" || bad "MySQL databases missing: $missing"
fi
# PM2 apps
for dump in /root/.pm2/dump.pm2 /home/*/.pm2/dump.pm2; do
  [[ -f "$dump" ]] || continue
  u="$(stat -c %U "$dump")"
  h="$(getent passwd "$u" | cut -d: -f6)"
  state="$(as_nvm "$u" "$h" 'pm2 jlist' 2>/dev/null | python3 -c 'import json,sys
apps = json.load(sys.stdin)
on = [a["name"] for a in apps if a.get("pm2_env", {}).get("status") == "online"]
off = [a["name"] for a in apps if a["name"] not in on]
print(len(on), len(apps), " ".join(off))' 2>/dev/null || echo "0 0 ?")"
  read -r on total off <<< "$state"
  if (( total > 0 && on == total )); then ok "PM2 apps of $u: $on of $total online"
  else bad "PM2 apps of $u: $on of $total online ${off:+(not online: $off)}"; fi
done

say "Result"
if (( FAILS == 0 )); then
  echo "   Everything checked is working."
else
  echo "   $FAILS check(s) failed. See above, and the 'Still to do by hand' list:"
fi
sed -n '/^Still to do by hand:/,/^After a hack/p' "$LOG" | sed '$d'
echo
echo "   Full log: $LOG"
if (( TEST )); then
  echo "   Test mode: cron is stopped and mail ports are blocked. To undo: systemctl start cron; reboot"
  echo "   To open the site from your laptop: add '<this VM IP> your.domain' to your hosts file."
fi
