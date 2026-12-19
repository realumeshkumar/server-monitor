#!/usr/bin/env bash
# Server Monitor: restore a full-server backup made by server-backup.
#
# Copied into every backup archive as restore.sh. On the new (or the same) server:
#
#   tar -xzf backup-....tar.gz restore.sh RESTORE.md
#   sudo ./restore.sh --dry-run backup-....tar.gz     # show what would happen
#   sudo ./restore.sh backup-....tar.gz               # do it
#
# Options:
#   --dry-run        print the plan, change nothing
#   --yes            do not ask questions (risky items stay skipped)
#   --only LIST      comma list of: packages,users,files,config,tools,db,services
#
# Never applied on its own: /etc/fstab, netplan, hostname, SSH host keys.
# Asked first: cloudflared tunnel credentials, firewall rules.

set -Eeuo pipefail

DRY=0
YES=0
ONLY="packages,users,files,config,tools,db,services"
ARCHIVE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --yes) YES=1; shift ;;
    --only) ONLY="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    -*) echo "Unknown option: $1"; exit 2 ;;
    *) ARCHIVE="$1"; shift ;;
  esac
done
[[ -n "$ARCHIVE" && -f "$ARCHIVE" ]] || { echo "Usage: sudo $0 [--dry-run] [--yes] [--only LIST] backup.tar.gz"; exit 2; }
[[ $EUID -eq 0 ]] || { echo "Run as root (sudo)"; exit 1; }
ARCHIVE="$(realpath "$ARCHIVE")"

TS="$(date +%Y%m%d-%H%M%S)"
WORK="/var/tmp/server-restore-$TS"
DONE=()
CURRENT=""
MANUAL=()

say() { printf '\n== %s\n' "$*"; }
info() { printf '   %s\n' "$*"; }
want() { [[ ",$ONLY," == *",$1,"* ]]; }
run() {
  if (( DRY )); then printf '   [dry-run] %s\n' "$*"; else "$@"; fi
}
ask() {  # ask "question" -> 0 for yes
  (( YES )) && return 1
  local a
  read -r -p "   $1 [y/N] " a < /dev/tty || return 1
  [[ "$a" =~ ^[Yy] ]]
}
# Run bash code as a user, in their home. Extra arguments are $1, $2 ... in the code.
as_user() {  # as_user <user> <home> <code> [args...]
  local user="$1" home="$2" code="$3"
  shift 3
  if [[ "$user" == root ]]; then
    env HOME="$home" NVM_DIR="$home/.nvm" bash -c "$code" _ "$@"
  else
    runuser -u "$user" -- env HOME="$home" NVM_DIR="$home/.nvm" bash -c "$code" _ "$@"
  fi
}
as_nvm() {  # like as_user, with the user's nvm loaded
  local user="$1" home="$2" code="$3"
  shift 3
  # shellcheck disable=SC2016
  as_user "$user" "$home" '. "$NVM_DIR/nvm.sh" >/dev/null 2>&1 || { echo "   nvm not found in $NVM_DIR"; exit 3; }; '"$code" "$@"
}
install_composer() {  # install_composer <path>: official installer, checksum checked
  local dest="$1" setup="$WORK/composer-setup.php" sig have
  sig="$(curl -fsSL https://composer.github.io/installer.sig)" || return 1
  curl -fsSL https://getcomposer.org/installer -o "$setup" || return 1
  have="$(php -r 'echo hash_file("sha384", $argv[1]);' "$setup")" || return 1
  [[ -n "$sig" && "$sig" == "$have" ]] || { echo "   Composer installer checksum does not match"; return 1; }
  mkdir -p "$(dirname "$dest")"
  php "$setup" --quiet --install-dir="$(dirname "$dest")" --filename="$(basename "$dest")"
}
on_error() {
  local rc=$?
  echo
  echo "!! Restore stopped in step: $CURRENT (exit code $rc)"
  (( ${#DONE[@]} )) && echo "   Finished: ${DONE[*]}"
  echo "   Fix the problem, then run again with: --only <the steps left>"
  echo "   Unpacked metadata is in $WORK"
  exit "$rc"
}
trap on_error ERR

# ---------------------------------------------------------------------------
say "Checking the archive"
# ---------------------------------------------------------------------------
if [[ -f "$ARCHIVE.sha256" ]]; then
  info "Checking SHA-256 (this reads the whole file)"
  # Compare the hash itself: the name inside .sha256 may differ after a download.
  want_sum="$(awk '{print $1; exit}' "$ARCHIVE.sha256")"
  have_sum="$(sha256sum "$ARCHIVE" | awk '{print $1}')"
  [[ -n "$want_sum" && "$want_sum" == "$have_sum" ]] \
    || { echo "!! SHA-256 does not match: the file is damaged or was changed"; exit 1; }
  info "SHA-256 OK"
else
  info "No .sha256 file next to the archive, skipping the checksum"
fi
mkdir -p "$WORK"
chmod 700 "$WORK"
info "Unpacking metadata to $WORK"
tar -xzf "$ARCHIVE" -C "$WORK" meta db config
M="$WORK/meta"
info "Backup of: $(head -1 "$M/host.txt" 2>/dev/null || echo unknown)"
grep -E '"(created|type)"' "$M/manifest.json" 2>/dev/null | sed 's/^ */   /' || true

SAME_OS=1
if [[ -f "$M/os-release" ]]; then
  # shellcheck source=/dev/null
  old_os="$(. "$M/os-release"; echo "${ID:-} ${VERSION_ID:-}")"
  # shellcheck source=/dev/null
  new_os="$(. /etc/os-release; echo "${ID:-} ${VERSION_ID:-}")"
  if [[ "$old_os" != "$new_os" ]]; then
    SAME_OS=0
    echo "!! The backup is from $old_os, this server is $new_os."
    echo "   Package sources will not be copied, and some package names may differ."
    if (( ! DRY )) && ! ask "Continue anyway?"; then
      echo "Stopped. (With --yes a different OS always stops; run without --yes to choose.)"
      exit 1
    fi
  else
    info "Same OS as the backup: $new_os"
  fi
fi

if (( ! DRY )); then
  echo
  echo "This will overwrite files, settings and databases on $(hostname) with the backup."
  if (( ! YES )); then
    read -r -p "Type 'restore' to continue: " confirm < /dev/tty
    [[ "$confirm" == restore ]] || { echo "Stopped."; exit 1; }
  fi
fi

# ---------------------------------------------------------------------------
if want packages; then
CURRENT=packages
say "Step 1: Packages"
# ---------------------------------------------------------------------------
if (( SAME_OS )); then
  info "Copying package sources (third-party repos and their keys)"
  for member in etc/apt/sources.list etc/apt/sources.list.d etc/apt/keyrings etc/apt/trusted.gpg.d etc/apt/trusted.gpg; do
    run tar -xpf "$WORK/config/etc.tar" -C / "$member" 2>/dev/null || true
  done
  [[ -f "$WORK/config/usr-share-keyrings.tar" ]] && run tar -xpf "$WORK/config/usr-share-keyrings.tar" -C / || true
else
  MANUAL+=("Add third-party package sources by hand: see etc/apt in $WORK/config/etc.tar")
fi
run apt-get update || MANUAL+=("apt-get update had errors (a third-party repo?): check /etc/apt/sources.list.d")
# Manual packages, plus the packages that gave the tools the sites use (git, for
# example, often comes only as a dependency), plus what nvm and Composer need.
mapfile -t PKGS < <({ grep -v '^\s*$' "$M/apt-manual.txt" 2>/dev/null
                      awk -F'\t' '$3 != "" && $3 != "-" {print $3}' "$M/tools.txt" 2>/dev/null
                      printf '%s\n' curl ca-certificates git; } | sort -u || true)
info "${#PKGS[@]} packages to install"
if (( ${#PKGS[@]} )); then
  if (( DRY )); then
    info "[dry-run] apt-get install -y ${PKGS[*]:0:15} ..."
  elif ! DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${PKGS[@]}"; then
    info "Bulk install failed, trying one by one"
    FAILED=()
    for p in "${PKGS[@]}"; do
      DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$p" >/dev/null 2>&1 || FAILED+=("$p")
    done
    (( ${#FAILED[@]} )) && MANUAL+=("Packages that did not install: ${FAILED[*]}")
  fi
fi
if [[ -s "$M/npm-global.txt" ]] && command -v npm >/dev/null; then
  info "Global npm packages: $(tr '\n' ' ' < "$M/npm-global.txt")"
  mapfile -t NPMS < "$M/npm-global.txt"
  run npm install -g "${NPMS[@]}" || MANUAL+=("npm install -g $(tr '\n' ' ' < "$M/npm-global.txt")")
fi
DONE+=(packages)
fi

# ---------------------------------------------------------------------------
if want users; then
CURRENT=users
say "Step 2: Users"
# ---------------------------------------------------------------------------
while IFS=: read -r name _ uid gid gecos home shell; do
  [[ -n "$name" ]] || continue
  if id "$name" >/dev/null 2>&1; then
    info "$name exists"
  else
    # Primary group by name. Keep the old id when it is free here; if another
    # group already has it, take a new id (tar restores owners by name).
    gname="$(awk -F: -v g="$gid" '$3 == g {print $1; exit}' "$M/groups.txt")"
    gname="${gname:-$name}"
    if ! getent group "$gname" >/dev/null; then
      if getent group "$gid" >/dev/null; then run groupadd "$gname"; else run groupadd -g "$gid" "$gname"; fi
    fi
    # Same for the uid: a fresh cloud server often has its own user on 1000.
    uid_opt=(-u "$uid")
    if getent passwd "$uid" >/dev/null; then
      uid_opt=()
      MANUAL+=("User $name got a new uid (uid $uid belongs to $(getent passwd "$uid" | cut -d: -f1) here). Files are restored by name, so they are fine")
    fi
    info "Creating user $name"
    run useradd -M "${uid_opt[@]}" -g "$gname" -d "$home" -s "$shell" -c "$gecos" "$name"
    hash="$(awk -F: -v u="$name" '$1 == u {print $2}' "$M/users.shadow" 2>/dev/null)"
    if [[ -n "$hash" ]]; then
      if (( DRY )); then info "[dry-run] set the old password of $name"; else usermod -p "$hash" "$name"; fi
    fi
  fi
  # Same extra groups as before (sudo, www-data, adm, ...), when they exist here.
  # Missing groups (like server-monitor) are created, with the old id when it is free.
  while IFS=: read -r g _ ggid members; do
    [[ ",$members," == *",$name,"* ]] || continue
    if ! getent group "$g" >/dev/null; then
      if getent group "$ggid" >/dev/null; then run groupadd "$g"; else run groupadd -g "$ggid" "$g"; fi
    fi
    id -nG "$name" 2>/dev/null | tr ' ' '\n' | grep -qx "$g" || run usermod -aG "$g" "$name"
  done < "$M/groups.txt"
done < "$M/users.passwd"
DONE+=(users)
fi

# ---------------------------------------------------------------------------
if want files; then
CURRENT=files
say "Step 3: Files"
# ---------------------------------------------------------------------------
info "Folders in the backup:"
python3 -c 'import json,sys; [print("     /" + p.lstrip("/")) for p in json.load(open(sys.argv[1]))["paths"]]' "$M/manifest.json"
info "Unpacking (this takes a while for big sites)"
run tar -xzpf "$ARCHIVE" -C / --strip-components=1 --wildcards 'files/*'
DONE+=(files)
fi

# ---------------------------------------------------------------------------
if want config; then
CURRENT=config
say "Step 4: Settings in /etc"
# ---------------------------------------------------------------------------
SNAP="/var/backups/pre-restore-etc-$TS.tar.gz"
info "Saving the current /etc to $SNAP first"
run mkdir -p /var/backups
run tar -czf "$SNAP" -C / etc
for member in etc/nginx etc/apache2 etc/php etc/mysql etc/letsencrypt etc/redis etc/supervisor \
              etc/cron.d etc/cron.daily etc/cron.hourly etc/cron.weekly etc/cron.monthly etc/crontab \
              etc/logrotate.d etc/systemd/system etc/sudoers.d etc/environment etc/server-monitor \
              etc/php-fpm.d etc/httpd; do
  if tar -tf "$WORK/config/etc.tar" "$member" >/dev/null 2>&1; then
    info "Restoring /$member"
    run tar -xpf "$WORK/config/etc.tar" -C / "$member"
  fi
done
# Certificates the web server points to outside its own folder (like
# /etc/ssl/...): without them `nginx -t` fails in the services step.
mapfile -t CERTS < <(tar -xOf "$WORK/config/etc.tar" --wildcards 'etc/nginx/*' 'etc/apache2/*' 2>/dev/null \
  | grep -hoP '^\s*(ssl_certificate(_key)?|ssl_trusted_certificate|SSLCertificate(Key|Chain)?File)\s+\K[^;\s]+' \
  | tr -d "\"'" | grep '^/etc/' | sort -u || true)
for cert in "${CERTS[@]}"; do
  member="${cert#/}"
  case "$member" in etc/nginx/*|etc/apache2/*|etc/letsencrypt/*) continue ;; esac
  if tar -tf "$WORK/config/etc.tar" "$member" >/dev/null 2>&1; then
    info "Restoring certificate $cert"
    run tar -xpf "$WORK/config/etc.tar" -C / "$member"
  else
    MANUAL+=("Certificate $cert is used by the web server but is not in the backup")
  fi
done
if tar -tf "$WORK/config/etc.tar" etc/cloudflared >/dev/null 2>&1; then
  echo "   Cloudflare Tunnel settings found. If the OLD server is still running, both"
  echo "   servers would get live traffic. Stop cloudflared on the old server first."
  if ask "Restore /etc/cloudflared and start the tunnel here?"; then
    run tar -xpf "$WORK/config/etc.tar" -C / etc/cloudflared
    CLOUDFLARED=1
  else
    MANUAL+=("Cloudflare Tunnel: tar -xpf $WORK/config/etc.tar -C / etc/cloudflared && systemctl enable --now cloudflared")
  fi
fi
if [[ -s "$M/firewall-ufw.txt" ]] && command -v ufw >/dev/null; then
  if ask "Restore the old firewall rules (ufw)? Make sure your own IP is allowed"; then
    run tar -xpf "$WORK/config/etc.tar" -C / etc/ufw
    run ufw reload || true
  else
    MANUAL+=("Firewall: old rules are in $M/firewall-ufw.txt")
  fi
fi
MANUAL+=("Not restored on purpose (check by hand): /etc/fstab, /etc/netplan, /etc/hostname, /etc/hosts, SSH host keys. View one with: tar -xOf $WORK/config/etc.tar etc/fstab")
DONE+=(config)
fi

# ---------------------------------------------------------------------------
if want tools; then
CURRENT=tools
say "Step 5: Node.js (nvm), Composer and other tools"
# ---------------------------------------------------------------------------
NVM_FALLBACK_VERSION="v0.40.3"
NVM_LINES=()
if [[ -s "$M/nvm.txt" ]]; then
  mapfile -t NVM_LINES < "$M/nvm.txt"
else
  # Older backups have no nvm.txt: use the nvm folders the files step put back.
  # Their npm and global packages are missing (node_modules was skipped).
  for h in /root /home/*; do
    [[ -d "$h/.nvm/versions/node" ]] || continue
    u="$(stat -c %U "$h")"
    a="$(head -1 "$h/.nvm/alias/default" 2>/dev/null || true)"
    g=-
    [[ -d "$h/.pm2" ]] && g=pm2
    for vdir in "$h"/.nvm/versions/node/v*; do
      [[ -d "$vdir" ]] && NVM_LINES+=("$u"$'\t'"$h"$'\t'-$'\t'"${a:--}"$'\t'"${vdir##*/}"$'\t'"$g")
    done
  done
  (( ${#NVM_LINES[@]} )) && MANUAL+=("This backup is older than the nvm fix, so only pm2 was installed as a global npm package. Compare with 'npm ls -g' on the old server")
fi
if (( ${#NVM_LINES[@]} )) && ! command -v curl >/dev/null; then
  MANUAL+=("curl is missing, so nvm cannot be installed: apt-get install curl, then --only tools,services")
  NVM_LINES=()
fi
declare -A NVM_STATE=()
for line in "${NVM_LINES[@]}"; do
  IFS=$'\t' read -r u h nvm_ver alias_default ver globals <<< "$line"
  [[ -n "$ver" ]] || continue
  if ! id "$u" >/dev/null 2>&1; then
    MANUAL+=("Node $ver for $u: the user does not exist here")
    continue
  fi
  if [[ -z "${NVM_STATE[$u]:-}" ]]; then
    NVM_STATE[$u]=ok
    if [[ ! -s "$h/.nvm/nvm.sh" ]]; then
      [[ "$nvm_ver" == v* ]] || nvm_ver="$(python3 -c 'import json,sys; print("v" + json.load(open(sys.argv[1]))["version"])' "$h/.nvm/package.json" 2>/dev/null || echo "$NVM_FALLBACK_VERSION")"
      info "Installing nvm $nvm_ver for $u"
      # shellcheck disable=SC2016
      if ! run as_user "$u" "$h" 'mkdir -p "$NVM_DIR" && curl -fsSL "https://raw.githubusercontent.com/nvm-sh/nvm/$1/install.sh" | bash >/dev/null' "$nvm_ver"; then
        MANUAL+=("nvm for $u did not install: https://github.com/nvm-sh/nvm#installing-and-updating, then --only tools,services")
        NVM_STATE[$u]=failed
      fi
    fi
  fi
  [[ "${NVM_STATE[$u]}" == ok ]] || continue
  vdir="$h/.nvm/versions/node/$ver"
  if [[ -d "$vdir" && ! -f "$vdir/lib/node_modules/npm/package.json" ]]; then
    info "Node $ver of $u has no npm (from an older backup): installing it again"
    run rm -rf -- "$vdir"
  fi
  info "Node $ver for $u"
  # shellcheck disable=SC2016
  if ! run as_nvm "$u" "$h" 'nvm install "$1" >/dev/null' "$ver"; then
    MANUAL+=("Node $ver for $u did not install: nvm install $ver")
    continue
  fi
  if [[ "$globals" != - ]]; then
    info "  global npm packages: $globals"
    read -ra gl <<< "$globals"
    # shellcheck disable=SC2016
    run as_nvm "$u" "$h" 'nvm use --silent "$1" && shift && npm install -g --no-fund --no-audit "$@" >/dev/null' "$ver" "${gl[@]}" \
      || MANUAL+=("Global npm packages for $u (Node $ver): npm install -g $globals")
  fi
  if [[ "$alias_default" != - ]]; then
    # shellcheck disable=SC2016
    run as_nvm "$u" "$h" 'nvm alias default "$1" >/dev/null' "$alias_default" \
      || MANUAL+=("nvm default for $u: nvm alias default $alias_default")
  fi
done

# Composer: from tools.txt, or (older backups) from versions.txt.
composer_path=""
if [[ -s "$M/tools.txt" ]]; then
  composer_path="$(awk -F'\t' '$1 == "composer" {print $2; exit}' "$M/tools.txt")"
elif grep -q '^## composer' "$M/versions.txt" 2>/dev/null; then
  composer_path=/usr/local/bin/composer
fi
if [[ -n "$composer_path" ]] && ! command -v composer >/dev/null && [[ ! -x "$composer_path" ]]; then
  if ! command -v php >/dev/null; then
    MANUAL+=("Composer needs PHP: install php-cli, then run again with --only tools")
  elif (( DRY )); then
    info "[dry-run] install Composer to $composer_path"
  else
    info "Installing Composer to $composer_path"
    install_composer "$composer_path" || MANUAL+=("Composer did not install: https://getcomposer.org/download/")
  fi
fi

# Every other tool the old server had: still missing here?
if [[ -s "$M/tools.txt" ]]; then
  while IFS=$'\t' read -r t p pkg; do
    case "$t" in node|npm|pm2|yarn|pnpm|composer) continue ;; esac
    if command -v "$t" >/dev/null || [[ -x "$p" ]]; then continue; fi
    if [[ "$pkg" != - ]]; then
      MANUAL+=("$t is missing: apt-get install $pkg")
    else
      MANUAL+=("$t was at $p on the old server and did not come from a package: install it by hand")
    fi
  done < "$M/tools.txt"
fi
DONE+=(tools)
fi

# ---------------------------------------------------------------------------
if want db; then
CURRENT=db
say "Step 6: Databases"
# ---------------------------------------------------------------------------
shopt -s nullglob
MYSQL_DUMPS=("$WORK"/db/mysql-*.sql.gz)
if (( ${#MYSQL_DUMPS[@]} )); then
  for svc in mysql mariadb; do
    systemctl list-unit-files "$svc.service" >/dev/null 2>&1 && run systemctl start "$svc" 2>/dev/null && break
  done
  if (( ! DRY )) && ! mysql -N -B -e 'SELECT 1' >/dev/null 2>&1; then
    echo "!! root cannot log in to MySQL here. Install mysql-server or mariadb-server and retry with --only db,services"
    false
  fi
  # Users and grants first, so views, triggers and routines find their DEFINER.
  if [[ -s "$WORK/db/mysql-users.sql" ]]; then
    info "Restoring database users and grants"
    if (( DRY )); then info "[dry-run] mysql --force < mysql-users.sql"; else
      mysql --force < "$WORK/db/mysql-users.sql" || MANUAL+=("Some MySQL users failed: check $WORK/db/mysql-users.sql")
      mysql -e 'FLUSH PRIVILEGES'
    fi
  fi
  for dump in "${MYSQL_DUMPS[@]}"; do
    info "Importing $(basename "$dump" .sql.gz | sed 's/^mysql-//')"
    if (( DRY )); then info "[dry-run] zcat $dump | mysql"; else zcat "$dump" | mysql; fi
  done
fi
if [[ -f "$WORK/db/postgres-all.sql.gz" ]]; then
  info "Importing PostgreSQL"
  run systemctl start postgresql || true
  if (( DRY )); then info "[dry-run] zcat postgres-all.sql.gz | psql"; else
    zcat "$WORK/db/postgres-all.sql.gz" | runuser -u postgres -- psql -X -q postgres >/dev/null \
      || MANUAL+=("PostgreSQL import had errors (often just 'role already exists')")
  fi
fi
shopt -u nullglob
DONE+=(db)
fi

# ---------------------------------------------------------------------------
if want services; then
CURRENT=services
say "Step 7: Services"
# ---------------------------------------------------------------------------
run systemctl daemon-reload
while read -r unit; do
  [[ -n "$unit" ]] || continue
  [[ "$unit" == cloudflared* && -z "${CLOUDFLARED:-}" ]] && continue
  if systemctl cat "$unit" >/dev/null 2>&1 && ! systemctl is-enabled --quiet "$unit" 2>/dev/null; then
    info "Enabling $unit"
    run systemctl enable "$unit" || MANUAL+=("Could not enable $unit")
  fi
done < "$M/enabled-units.txt"

if command -v nginx >/dev/null; then
  if (( DRY )) || nginx -t; then
    run systemctl restart nginx
  else
    MANUAL+=("nginx -t failed: fix the config, then systemctl restart nginx")
  fi
fi
for unit in $(systemctl list-unit-files --no-legend 'php*-fpm.service' 'mysql.service' 'mariadb.service' \
                'apache2.service' 'redis-server.service' 'postgresql.service' 'server-monitor.service' \
                'server-backup.timer' 2>/dev/null | awk '{print $1}'); do
  [[ "$unit" == apache2.service ]] && systemctl is-active --quiet nginx && continue
  info "Starting $unit"
  run systemctl restart "$unit" || MANUAL+=("Could not start $unit: journalctl -u $unit")
done
[[ -n "${CLOUDFLARED:-}" ]] && run systemctl restart cloudflared

# PM2 apps, per user
for dump in /root/.pm2/dump.pm2 /home/*/.pm2/dump.pm2; do
  [[ -f "$dump" ]] || continue
  owner="$(stat -c %U "$dump")"
  [[ "$owner" != UNKNOWN ]] || { MANUAL+=("PM2 dump $dump: its owner does not exist here"); continue; }
  # Node from nvm lives in the user's home; a login shell does not load it.
  home="$(getent passwd "$owner" | cut -d: -f6)"
  node_bin=""
  if [[ -s "$home/.nvm/nvm.sh" ]]; then
    node_bin="$(as_nvm "$owner" "$home" 'nvm which default' 2>/dev/null || true)"
    node_bin="${node_bin%/node}"
  fi
  [[ -d "$node_bin" ]] || node_bin="$(ls -d "$home"/.nvm/versions/node/*/bin 2>/dev/null | sort -V | tail -1 || true)"
  upath="${node_bin:+$node_bin:}/usr/local/bin:/usr/bin:/bin"
  if runuser -u "$owner" -- env PATH="$upath" bash -c 'command -v pm2' >/dev/null 2>&1; then
    info "Starting PM2 apps of $owner"
    run runuser -u "$owner" -- env HOME="$home" PATH="$upath" pm2 resurrect \
      || MANUAL+=("PM2 for $owner: pm2 resurrect")
    MANUAL+=("PM2 apps of $owner may need their Node app built first (see below), then: pm2 restart all")
    MANUAL+=("PM2 auto start at boot for $owner: run 'pm2 startup' as $owner and follow its hint")
  else
    MANUAL+=("PM2 is not installed: npm install -g pm2, then pm2 resurrect as $owner")
  fi
done
DONE+=(services)
fi

trap - ERR
# ---------------------------------------------------------------------------
say "Finished: ${DONE[*]}"
# ---------------------------------------------------------------------------
# Node apps need their dependencies again (node_modules and .next are not in backups).
if [[ -f "$M/manifest.json" ]]; then
  while read -r root; do
    [[ -d "$root" ]] || continue
    while read -r pkg; do
      dir="$(dirname "$pkg")"
      [[ -d "$dir/node_modules" ]] || MANUAL+=("Node app $dir: cd $dir && npm ci && npm run build")
    done < <(find "$root" -maxdepth 4 -name package.json -not -path '*/node_modules/*' -not -path '*/.*' 2>/dev/null)
  done < <(python3 -c 'import json,sys; print("\n".join(json.load(open(sys.argv[1]))["paths"]))' "$M/manifest.json")
fi

if (( ${#MANUAL[@]} )); then
  echo
  echo "Still to do by hand:"
  for m in "${MANUAL[@]}"; do echo "  - $m"; done
fi
cat <<'EOF'

After a hack, before going live:
  - Make sure this backup is from BEFORE the hack (check meta/manifest.json "created").
  - Change every password: database users, site admin users, SMTP, API keys, SSH keys.
  - Update the OS and apps: apt-get upgrade, CMS and plugin updates.
  - Point DNS or the Cloudflare Tunnel to this server only when the site works.
EOF
(( DRY )) && echo && echo "Dry run: nothing was changed."
exit 0
