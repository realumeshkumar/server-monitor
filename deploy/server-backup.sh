#!/usr/bin/env bash
# Server Monitor: full-server backup.
#
# Installed by setup.sh as /usr/local/sbin/server-backup (owner root, 0755).
# Runs as root: from the daily systemd timer, or from the dashboard through one
# sudoers rule that allows only `server-backup --type manual`.
#
# Settings come only from /etc/server-monitor/backup.conf (root owned), never
# from the command line, so the dashboard user cannot point it somewhere else.
#
# Output lines the dashboard understands:
#   STEP n/total label | ESTIMATE bytes | PROGRESS bytes | RESULT name size sha256
#   WARN text | ERROR text
#
# Usage: server-backup --type manual|daily [--notify]

set -Eeuo pipefail
umask 077

CONF=/etc/server-monitor/backup.conf
TYPE=manual
NOTIFY=0
TOTAL_STEPS=7
WARNINGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --type) TYPE="${2:-}"; shift 2 ;;
    --notify) NOTIFY=1; shift ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "ERROR Unknown argument: $1"; exit 2 ;;
  esac
done
[[ "$TYPE" == manual || "$TYPE" == daily ]] || { echo "ERROR --type must be manual or daily"; exit 2; }
[[ $EUID -eq 0 ]] || { echo "ERROR Run as root"; exit 1; }
# systemd starts root services without HOME (sudo sets it to /root). mysql reads
# the root password from ~/.my.cnf, so without this the daily timer run could
# not log in to MySQL while a manual run could.
export HOME=/root

# --- Load settings ---------------------------------------------------------
[[ -f "$CONF" ]] || { echo "ERROR $CONF not found: run deploy/setup.sh"; exit 1; }
read -r conf_owner conf_mode < <(stat -c '%U %a' "$CONF")
if [[ "$conf_owner" != root || "${conf_mode: -2:1}" =~ [2367] || "${conf_mode: -1}" =~ [2367] ]]; then
  echo "ERROR $CONF must be owned by root and not writable by group or others"
  exit 1
fi
# shellcheck source=/dev/null
. "$CONF"

BACKUP_DIR="${BACKUP_DIR:-/var/backups/server-monitor}"
BACKUP_KEEP_DAILY="${BACKUP_KEEP_DAILY:-7}"
BACKUP_KEEP_WEEKLY="${BACKUP_KEEP_WEEKLY:-4}"
BACKUP_WEEKLY_DAY="${BACKUP_WEEKLY_DAY:-7}"   # 1 = Monday ... 7 = Sunday
BACKUP_PATHS="${BACKUP_PATHS:-auto}"
BACKUP_EXTRA_PATHS="${BACKUP_EXTRA_PATHS:-}"
# Patterns match a folder anywhere in a path (tar --exclude, not anchored).
BACKUP_EXCLUDE="${BACKUP_EXCLUDE:-node_modules,.next,var/cache,var/page_cache,var/session,generated/code,generated/metadata}"
BACKUP_DATABASES="${BACKUP_DATABASES:-}"
BACKUP_DB_CNF="${BACKUP_DB_CNF:-}"
BACKUP_VERIFY="${BACKUP_VERIFY:-1}"
SM_USER="${SM_USER:-}"
SM_GROUP="${SM_GROUP:-root}"
SM_APP_DIR="${SM_APP_DIR:-}"
RESTORE_SCRIPT="${RESTORE_SCRIPT:-/usr/local/share/server-monitor/server-restore.sh}"

(( BACKUP_KEEP_DAILY < 1 )) && BACKUP_KEEP_DAILY=1
(( BACKUP_KEEP_WEEKLY < 0 )) && BACKUP_KEEP_WEEKLY=0
if [[ "$TYPE" == daily && "$(date +%u)" == "$BACKUP_WEEKLY_DAY" ]]; then
  TYPE=weekly
fi

# --- Lock: one backup at a time -------------------------------------------
mkdir -p "$BACKUP_DIR"
chmod 0750 "$BACKUP_DIR"
chgrp -- "$SM_GROUP" "$BACKUP_DIR"
exec 9>/run/server-backup.lock
if ! flock -n 9; then
  echo "ERROR Another backup is running"
  exit 75
fi

# From here on everything also goes to .last.log, which the dashboard reads.
LOG="$BACKUP_DIR/.last.log"
: > "$LOG"
chmod 0640 "$LOG"
chgrp -- "$SM_GROUP" "$LOG"
exec > >(tee -a "$LOG") 2>&1

TS="$(date +%Y%m%d-%H%M%S)"
HOST="$(hostname -s | tr -c 'A-Za-z0-9.\n-' '-')"
NAME="backup-${HOST}-${TS}-${TYPE}.tar.gz"
FINAL="$BACKUP_DIR/$NAME"
PART="$FINAL.part"
STAGE="$BACKUP_DIR/.stage-$TS"
SM="$STAGE/__sm__"
STARTED=$(date +%s)
STEP_NO=0
STEP_LABEL=""

step() { STEP_NO=$1; STEP_LABEL=$2; echo "STEP $1/$TOTAL_STEPS $2"; }
warn() { WARNINGS+=("$*"); echo "WARN $*"; }
die() { echo "ERROR $*"; exit 1; }
human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }

send_notification() {
  # Daily runs only: the dashboard mails manual runs itself.
  [[ $NOTIFY -eq 1 && -n "$SM_USER" && -n "$SM_APP_DIR" ]] || return 0
  local py="$SM_APP_DIR/backend/.venv/bin/python"
  [[ -x "$py" ]] || return 0
  runuser -u "$SM_USER" -- "$py" "$SM_APP_DIR/backend/notify.py" \
    --env "$SM_APP_DIR/backend/.env" --subject "$1" --text "$2" || true
}

on_exit() {
  local rc=$?
  rm -f "$BACKUP_DIR/.running" "$PART"
  rm -rf "$STAGE"
  if [[ $rc -ne 0 ]]; then
    echo "ERROR Backup failed at step $STEP_NO ($STEP_LABEL), exit code $rc"
    send_notification "[$HOST] Backup FAILED" \
      "The $TYPE backup failed at step $STEP_NO ($STEP_LABEL). See $LOG on the server."
  fi
}
trap on_exit EXIT

printf '{"type":"%s","pid":%d,"started":%d}\n' "$TYPE" "$$" "$STARTED" > "$BACKUP_DIR/.running"
chmod 0640 "$BACKUP_DIR/.running"
chgrp -- "$SM_GROUP" "$BACKUP_DIR/.running"

# ===========================================================================
step 1 "Checks"
# ===========================================================================
for tool in tar gzip sha256sum df du flock; do
  command -v "$tool" >/dev/null || die "Missing tool: $tool"
done
mkdir -p "$SM/db" "$SM/meta" "$SM/config"
avail=$(df -PB1 "$BACKUP_DIR" | awk 'NR==2 {print $4}')
(( avail > 1024 * 1024 * 1024 )) || die "Less than 1 GB free in $BACKUP_DIR"
echo "Backup type: $TYPE, target: $FINAL"

# ===========================================================================
step 2 "Find what to back up"
# ===========================================================================
declare -A SEEN=()
CANDIDATES=()
add_path() {  # add_path <path> <why>
  local p
  p="$(realpath -m -- "$1" 2>/dev/null)" || return 0
  [[ -e "$p" ]] || return 0
  case "$p" in
    /|/bin|/sbin|/lib|/lib64|/usr|/usr/bin|/usr/sbin|/usr/lib|/usr/share|/var|/var/lib|/var/log|/var/cache|/etc|/boot|/tmp|/var/tmp) return 0 ;;
    /proc*|/sys*|/dev*|/run*|/snap*|/var/lib/mysql*|/var/lib/postgresql*|/var/lib/docker*|/etc*) return 0 ;;
  esac
  [[ "$p" == "$BACKUP_DIR"* ]] && return 0
  [[ -n "${SEEN[$p]:-}" ]] && return 0
  SEEN[$p]=1
  CANDIDATES+=("$p")
  echo "  $p  ($2)" >> "$SM/meta/discovery.txt"
}

echo "Paths found and why:" > "$SM/meta/discovery.txt"
# Restore uses this list to switch the same services back on.
systemctl list-unit-files --type=service --state=enabled --no-legend 2>/dev/null \
  | awk '{print $1}' > "$SM/meta/enabled-units.txt" || true
if [[ "$BACKUP_PATHS" == auto ]]; then
  for p in /home /root /var/www /srv /opt /usr/local /var/spool/cron /var/lib/redis; do
    add_path "$p" "standard place"
  done
  # Web roots from Nginx and Apache
  while read -r p; do
    [[ "$p" == *'$'* ]] && continue
    add_path "${p//[\"\']/}" "nginx root"
  done < <(grep -rhoP '^\s*root\s+\K[^;]+' /etc/nginx 2>/dev/null | sort -u)
  while read -r p; do
    add_path "${p//[\"\']/}" "apache DocumentRoot"
  done < <(grep -rhoP '^\s*DocumentRoot\s+\K\S+' /etc/apache2 /etc/httpd 2>/dev/null | sort -u)
  # Working folders of enabled systemd services
  while read -r unit; do
    wd="$(systemctl show -p WorkingDirectory --value "$unit" 2>/dev/null || true)"
    [[ -n "$wd" && "$wd" != "/" && "$wd" != "~" ]] && add_path "$wd" "systemd $unit"
  done < "$SM/meta/enabled-units.txt"
  # PM2 apps (from each user's saved process list)
  for dump in /root/.pm2/dump.pm2 /home/*/.pm2/dump.pm2; do
    [[ -f "$dump" ]] || continue
    while read -r p; do
      [[ -n "$p" ]] && add_path "$p" "pm2 app"
    done < <(python3 -c 'import json,sys
for a in json.load(open(sys.argv[1])):
    print(a.get("pm_cwd") or "")' "$dump" 2>/dev/null || true)
  done
else
  IFS=',' read -ra list <<< "$BACKUP_PATHS"
  for p in "${list[@]}"; do add_path "$(echo "$p" | xargs)" "BACKUP_PATHS"; done
fi
IFS=',' read -ra extra <<< "$BACKUP_EXTRA_PATHS"
for p in "${extra[@]}"; do [[ -n "${p// }" ]] && add_path "$(echo "$p" | xargs)" "BACKUP_EXTRA_PATHS"; done

# Drop paths that sit inside another path already on the list.
mapfile -t SORTED < <(printf '%s\n' "${CANDIDATES[@]}" | sort)
PATHS=()
for p in "${SORTED[@]}"; do
  inside=0
  for k in "${PATHS[@]}"; do [[ "$p" == "$k"/* ]] && inside=1 && break; done
  (( inside )) || PATHS+=("$p")
done
(( ${#PATHS[@]} )) || die "Nothing to back up"
printf 'Final list:\n' >> "$SM/meta/discovery.txt"
printf '  %s\n' "${PATHS[@]}" | tee -a "$SM/meta/discovery.txt"

# Things this script does not copy, so the restore checklist can mention them.
for svc in mongod elasticsearch opensearch docker; do
  if systemctl is-active --quiet "$svc" 2>/dev/null; then
    case "$svc" in
      elasticsearch|opensearch) warn "$svc data is not backed up. Rebuild the index after restore (Magento: bin/magento indexer:reindex)" ;;
      docker) warn "Docker volumes in /var/lib/docker are not backed up" ;;
      mongod) warn "MongoDB is running but not backed up (use mongodump)" ;;
    esac
  fi
done
[[ -d /var/lib/redis ]] && warn "Redis is copied from its last saved dump.rdb, not a live snapshot"

# ===========================================================================
step 3 "Databases"
# ===========================================================================
DB_LIST=()
DB_OK=0
MYSQL_OPTS=()
[[ -n "$BACKUP_DB_CNF" && -f "$BACKUP_DB_CNF" ]] && MYSQL_OPTS=("--defaults-extra-file=$BACKUP_DB_CNF")
if command -v mysql >/dev/null && command -v mysqldump >/dev/null; then
  if mysql_err="$(mysql "${MYSQL_OPTS[@]}" -N -B -e 'SELECT 1' 2>&1 >/dev/null)"; then
    if [[ -n "$BACKUP_DATABASES" ]]; then
      IFS=',' read -ra DB_LIST <<< "$BACKUP_DATABASES"
    else
      mapfile -t DB_LIST < <(mysql "${MYSQL_OPTS[@]}" -N -B -e 'SHOW DATABASES' \
        | grep -Ev '^(information_schema|performance_schema|mysql|sys)$')
    fi
    DUMP_OPTS=(--single-transaction --quick --routines --triggers --events --hex-blob
               --default-character-set=utf8mb4)
    mysqldump --help 2>/dev/null | grep -q -- '--set-gtid-purged' && DUMP_OPTS+=(--set-gtid-purged=OFF)
    for db in "${DB_LIST[@]}"; do
      db="$(echo "$db" | xargs)"
      [[ -n "$db" ]] || continue
      echo "Dumping MySQL database $db"
      # One broken database must not stop the others, or the files after it.
      if nice -n 10 mysqldump "${MYSQL_OPTS[@]}" "${DUMP_OPTS[@]}" --databases "$db" 2>"$SM/db/.err" \
          | gzip -6 > "$SM/db/mysql-$db.sql.gz"; then
        DB_OK=$((DB_OK + 1))
      else
        warn "MySQL database $db NOT backed up: $(tr '\n' ' ' < "$SM/db/.err" | cut -c1-300)"
        rm -f "$SM/db/mysql-$db.sql.gz"
      fi
    done
    rm -f "$SM/db/.err"
    # Database users and their grants (not the system accounts).
    echo "Saving MySQL users and grants"
    {
      echo "-- MySQL users and grants, made by server-backup"
      while read -r account; do
        [[ -n "$account" ]] || continue
        create="$(mysql "${MYSQL_OPTS[@]}" -N -B --raw -e \
          "SET SESSION print_identified_with_as_hex=ON; SHOW CREATE USER $account" 2>/dev/null \
          || mysql "${MYSQL_OPTS[@]}" -N -B --raw -e "SHOW CREATE USER $account" 2>/dev/null || true)"
        [[ -n "$create" ]] && echo "${create/CREATE USER /CREATE USER IF NOT EXISTS };"
        mysql "${MYSQL_OPTS[@]}" -N -B --raw -e "SHOW GRANTS FOR $account" 2>/dev/null | sed 's/$/;/' || true
      done < <(mysql "${MYSQL_OPTS[@]}" -N -B -e \
        "SELECT CONCAT(QUOTE(user),'@',QUOTE(host)) FROM mysql.user
         WHERE user NOT IN ('','root','mysql.sys','mysql.session','mysql.infoschema','debian-sys-maint','mariadb.sys')")
    } > "$SM/db/mysql-users.sql"
    mysql --version > "$SM/meta/mysql-version.txt" 2>&1 || true
  else
    warn "MySQL databases NOT backed up: cannot log in ($(echo "$mysql_err" | tr '\n' ' ' | cut -c1-200)). Put a login in /root/.my.cnf, or set BACKUP_DB_CNF in $CONF"
  fi
fi
if command -v pg_dumpall >/dev/null && systemctl is-active --quiet postgresql 2>/dev/null; then
  echo "Dumping PostgreSQL (all databases and roles)"
  runuser -u postgres -- pg_dumpall | gzip -6 > "$SM/db/postgres-all.sql.gz"
fi
(cd "$SM/db" && sha256sum -- * > ../meta/db.sha256 2>/dev/null) || true
echo "MySQL databases saved: $DB_OK of ${#DB_LIST[@]}"

# ===========================================================================
step 4 "Server settings and package list"
# ===========================================================================
tar -cf "$SM/config/etc.tar" -C / etc 2>/dev/null || [[ $? -eq 1 ]] || die "Could not copy /etc"
if [[ -d /usr/share/keyrings ]]; then
  tar -cf "$SM/config/usr-share-keyrings.tar" -C / usr/share/keyrings 2>/dev/null || true
fi
M="$SM/meta"
cp /etc/os-release "$M/os-release" 2>/dev/null || true
{ hostname; uname -r; } > "$M/host.txt"
ip -br addr > "$M/ip-addr.txt" 2>/dev/null || true
apt-mark showmanual > "$M/apt-manual.txt" 2>/dev/null || true
dpkg-query -W -f='${Package}=${Version}\n' > "$M/dpkg-versions.txt" 2>/dev/null || true
snap list > "$M/snap.txt" 2>/dev/null || true
if command -v npm >/dev/null; then
  npm ls -g --depth=0 --json 2>/dev/null | python3 -c 'import json,sys
for n in (json.load(sys.stdin).get("dependencies") or {}):
    if n not in ("npm", "corepack"): print(n)' > "$M/npm-global.txt" 2>/dev/null || true
fi
# Tools the sites use: where each one was and which package gave it. Some come
# only as a dependency (git on a cloud image) and are not in apt-manual.txt, and
# some were copied by hand (composer). Restore installs them from this list.
: > "$M/tools.txt"
for t in git composer php node npm pm2 yarn pnpm wp drush certbot rsync curl wget unzip zip jq \
         mysql psql redis-cli nginx apache2 supervisorctl python3 pip3; do
  p="$(command -v "$t" 2>/dev/null)" || continue
  owner_pkg="$(dpkg-query -S "$p" 2>/dev/null || dpkg-query -S "$(readlink -f "$p")" 2>/dev/null || true)"
  owner_pkg="$(sed -n '1{s/:.*//;s/,.*//;p}' <<< "$owner_pkg")"
  printf '%s\t%s\t%s\n' "$t" "$p" "${owner_pkg:--}" >> "$M/tools.txt"
done
# Node from nvm lives in each user's ~/.nvm. Its npm and global packages (pm2,
# yarn ...) sit in node_modules, which backups skip, so ~/.nvm is left out and
# restore installs nvm, the same Node versions and the same packages again.
# One line per Node version: user, home, nvm version, default alias, node, globals.
: > "$M/nvm.txt"
for h in /root /home/*; do
  [[ -s "$h/.nvm/nvm.sh" && -d "$h/.nvm/versions/node" ]] || continue
  u="$(stat -c %U "$h")"
  nvm_ver="$(python3 -c 'import json,sys; print("v" + json.load(open(sys.argv[1]))["version"])' \
             "$h/.nvm/package.json" 2>/dev/null || echo -)"
  alias_default="$(head -1 "$h/.nvm/alias/default" 2>/dev/null || true)"
  for vdir in "$h"/.nvm/versions/node/v*; do
    [[ -d "$vdir" ]] || continue
    globals="$(python3 - "$vdir/lib/node_modules" <<'PY' 2>/dev/null || true
import json, os, sys
root = sys.argv[1]
names = []
for n in sorted(os.listdir(root)):
    subs = [n + "/" + s for s in sorted(os.listdir(os.path.join(root, n)))] if n.startswith("@") else [n]
    for s in subs:
        if s in ("npm", "corepack"):
            continue
        try:
            names.append(s + "@" + json.load(open(os.path.join(root, s, "package.json")))["version"])
        except Exception:
            names.append(s)
print(" ".join(names))
PY
)"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$u" "$h" "$nvm_ver" "${alias_default:--}" "${vdir##*/}" "${globals:--}" \
      >> "$M/nvm.txt"
  done
done
[[ -s "$M/nvm.txt" ]] && echo "Node from nvm: $(cut -f1,5 "$M/nvm.txt" | tr '\t\n' ' ,')"
{
  for c in "nginx -v" "apache2 -v" "php -v" "node -v" "npm -v" "composer --version" "git --version" "mysql --version" "psql --version" "redis-server --version"; do
    command -v "${c%% *}" >/dev/null && { echo "## $c"; $c 2>&1 | head -2; }
  done
} > "$M/versions.txt" || true
ufw status verbose > "$M/firewall-ufw.txt" 2>/dev/null || true
iptables-save > "$M/iptables.txt" 2>/dev/null || true
# Normal login users (uid 1000-59999), so restore can recreate them with the same ids.
getent passwd | awk -F: '$3 >= 1000 && $3 < 60000' > "$M/users.passwd"
cut -d: -f1 "$M/users.passwd" | while read -r u; do getent shadow "$u" || true; done > "$M/users.shadow"
getent group > "$M/groups.txt"
crontab -l > "$M/root-crontab.txt" 2>/dev/null || true

if [[ -f "$RESTORE_SCRIPT" ]]; then
  install -m 0755 "$RESTORE_SCRIPT" "$SM/restore.sh"
else
  warn "Restore script not found at $RESTORE_SCRIPT. Copy deploy/server-restore.sh by hand when restoring"
  echo "Restore script was missing when this backup was made." > "$SM/restore.sh"
fi
cat > "$SM/RESTORE.md" <<EOF
# Restore $NAME

1. Copy this archive to the new server.
2. Unpack the restore script:   tar -xzf $NAME restore.sh RESTORE.md
3. See what it would do:        sudo ./restore.sh --dry-run $NAME
4. Restore everything:          sudo ./restore.sh $NAME

Made on $(hostname) at $(date -Is). Discovery report: meta/discovery.txt
After a hack: restore a backup from BEFORE the hack, then change every password.
EOF

python3 - "$SM/meta/manifest.json" "$NAME" "$TYPE" "${PATHS[@]}" <<'PY'
import json, os, socket, sys, time
out, name, kind, *paths = sys.argv[1:]
db_dir = os.path.join(os.path.dirname(os.path.dirname(out)), "db")
json.dump({
    "name": name, "type": kind, "host": socket.gethostname(),
    "created": int(time.time()), "paths": paths,
    "databases": sorted(os.listdir(db_dir)),
    "format": 1,
}, open(out, "w"), indent=2)
PY

# ===========================================================================
step 5 "Pack files"
# ===========================================================================
EXCLUDES=(--exclude="${BACKUP_DIR#/}" --exclude='home/*/.cache' --exclude='root/.cache'
          --exclude='*/.npm/_cacache' --exclude='*/.composer/cache' --exclude='*/.cache/composer'
          --exclude='root/.nvm' --exclude='home/*/.nvm')   # reinstalled from meta/nvm.txt
IFS=',' read -ra ex <<< "$BACKUP_EXCLUDE"
for e in "${ex[@]}"; do
  e="$(echo "$e" | xargs)"
  [[ -n "$e" ]] && EXCLUDES+=(--exclude="$e")
done
REL=()
for p in "${PATHS[@]}"; do REL+=("${p#/}"); done

DU_EX=()
for e in "${ex[@]}"; do e="$(echo "$e" | xargs)"; [[ -n "$e" && "$e" != */* ]] && DU_EX+=(--exclude="$e"); done
estimate=$(du -sbc "${DU_EX[@]}" "${PATHS[@]}" 2>/dev/null | tail -1 | cut -f1)
estimate=$(( estimate + $(du -sb "$STAGE" | cut -f1) ))
echo "ESTIMATE $estimate"
avail=$(df -PB1 "$BACKUP_DIR" | awk 'NR==2 {print $4}')
need=$(( estimate * 11 / 10 ))
if (( avail < need )); then
  die "Not enough space in $BACKUP_DIR: need about $(human $need), free $(human $avail)"
fi
echo "About $(human "$estimate") to pack, $(human "$avail") free"

COMPRESS=gzip
if command -v pigz >/dev/null; then
  COMPRESS="pigz -p $(( $(nproc) > 2 ? $(nproc) / 2 : 1 ))"
fi
rc=0
nice -n 10 ionice -c3 tar --create --file="$PART" --use-compress-program="$COMPRESS" \
  --ignore-failed-read --warning=no-file-changed --warning=no-file-removed \
  --checkpoint=1000 --checkpoint-action='echo=PROGRESS %{r}T' \
  --transform='s,^,files/,S' --transform='s,^files/__sm__/,,S' \
  "${EXCLUDES[@]}" \
  -C "$STAGE" __sm__/restore.sh __sm__/RESTORE.md __sm__/meta __sm__/db __sm__/config \
  -C / "${REL[@]}" || rc=$?
if (( rc == 1 )); then
  warn "Some files changed while being copied (normal for live logs)"
elif (( rc != 0 )); then
  die "tar failed with code $rc"
fi

# ===========================================================================
step 6 "Verify"
# ===========================================================================
if [[ "$BACKUP_VERIFY" == 1 ]]; then
  echo "Testing the archive"
  ${COMPRESS%% *} -t "$PART" || die "Archive test failed"
fi
sha=$(sha256sum "$PART" | cut -d' ' -f1)
mv "$PART" "$FINAL"
echo "$sha  $NAME" > "$FINAL.sha256"
chmod 0640 "$FINAL" "$FINAL.sha256"
chgrp -- "$SM_GROUP" "$FINAL" "$FINAL.sha256"
size=$(stat -c %s "$FINAL")
echo "RESULT $NAME $size $sha"

# ===========================================================================
step 7 "Remove old backups"
# ===========================================================================
prune() {  # prune <keep> <type regex>
  local keep=$1 pattern=$2 n=0 f
  while read -r f; do
    n=$((n + 1))
    if (( n > keep )); then
      echo "Removing old backup $(basename "$f")"
      rm -f -- "$f" "$f.sha256"
    fi
  done < <(find "$BACKUP_DIR" -maxdepth 1 -type f -regextype posix-extended \
             -regex ".*/backup-.*-($pattern)\.tar\.gz" -printf '%T@ %p\n' | sort -rn | cut -d' ' -f2-)
}
prune "$BACKUP_KEEP_DAILY" 'daily|manual'
prune "$BACKUP_KEEP_WEEKLY" 'weekly'
find "$BACKUP_DIR" -maxdepth 1 -name '*.part' -mmin +720 -delete 2>/dev/null || true

took=$(( $(date +%s) - STARTED ))
echo "Done: $NAME, $(human "$size"), took $((took / 60)) min"
if [[ $NOTIFY -eq 1 ]]; then
  text="Backup $NAME is ready ($(human "$size"), took $((took / 60)) min).
SHA-256: $sha"
  if (( ${#WARNINGS[@]} )); then
    text+=$'\n\nWarnings:'
    for w in "${WARNINGS[@]}"; do text+=$'\n'"- $w"; done
  fi
  subject="[$HOST] $TYPE backup ready"
  (( ${#WARNINGS[@]} )) && subject+=" (with ${#WARNINGS[@]} warnings)"
  send_notification "$subject" "$text"
fi
