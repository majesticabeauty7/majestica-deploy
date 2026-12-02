#!/usr/bin/env bash
# Majestica Beauty staff app (admin.majesticabeauty.com) - one-time installer for the shared Hostinger VPS.
# Usage (root):  bash install.sh            first install / safe re-run (idempotent)
#                majestica-staff-install ssl   retry the HTTPS certificate (also retried automatically every 15 min)
# Isolated: own Linux user, own PostgreSQL role + database, own port, own systemd unit, own nginx site.
# Never touches apps.buntys.in, app.majesticadigital.com, their databases, units or nginx files, ufw or swap.
set -Eeuo pipefail
umask 022
BUNDLE_URL="${BUNDLE_URL:-https://raw.githubusercontent.com/majesticabeauty7/majestica-deploy/main/majestica-staff-app.tar.gz.enc}"
BUNDLE_SHA256="${BUNDLE_SHA256:-7324b3800fad03f5715174a423c608e27e7976f994ba51ecc98e23856617bdcd}"
MODE="${1:-install}"
DOMAIN="admin.majesticabeauty.com"
EXPECTED_IP="${EXPECTED_IP:-195.35.7.138}"
LE_EMAIL="${LE_EMAIL:-majesticabeauty7@gmail.com}"
OWNER_EMAIL="${OWNER_EMAIL:-manish8393@gmail.com}"
OWNER_NAME="${OWNER_NAME:-Manish Valand}"
APP_USER="mjstaff"
APP_HOME="/home/mjstaff"
APP_DIR="/opt/majestica-staff"
APP_PORT="${APP_PORT:-3210}"
DB_NAME="majestica_staff"; DB_USER="mjstaff"
UNIT="majestica-staff"
UNIT_FILE="/etc/systemd/system/${UNIT}.service"
NGINX_SITE="/etc/nginx/sites-available/majestica-staff.conf"
NGINX_ENABLED="/etc/nginx/sites-enabled/majestica-staff.conf"
SECRETS_FILE="/root/majestica-staff-secrets.txt"
OWNER_FILE="/root/majestica-staff-first-login.txt"
PASS_FILE="${BUNDLE_PASS_FILE:-/root/.majestica-bundle-pass}"
LOG_FILE="/var/log/majestica-staff-install.log"
BACKUP_DIR="/var/backups/majestica-staff"

say()  { printf '\n==> %s\n' "$*"; }
info() { printf '    OK %s\n' "$*"; }
warn() { printf '    !! %s\n' "$*"; }
die()  { printf '\n    FAILED: %s\n    Nothing of apps.buntys.in or other sites was changed. Full log: %s\n' "$*" "$LOG_FILE"; exit 1; }
trap 'die "unexpected error on line $LINENO"' ERR
envget() { [[ -f "$2" ]] || return 0; sed -n "s/^$1=//p" "$2" | head -n1 | sed -e 's/^"//' -e 's/"$//'; }
rand_hex() { openssl rand -hex "$1"; }
as_app() { ( cd "$APP_DIR" && runuser -u "$APP_USER" -- env HOME="$APP_HOME" NEXT_TELEMETRY_DISABLED=1 NODE_OPTIONS=--max-old-space-size=2048 PATH="$PATH" bash -c "set -a; . ./.env; set +a; $1" ); }
apt_get() { DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get -y -qq -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef "$@"; }

[[ $EUID -eq 0 ]] || { echo "run as root"; exit 1; }
mkdir -p "$(dirname "$LOG_FILE")"; touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
trap '' HUP   # keep going even if the web terminal disconnects; everything is in the log
exec > >(tee -a --output-error=warn "$LOG_FILE") 2>&1
say "Majestica staff app installer: mode=$MODE  $(date '+%F %T %Z')"

# ------------------------------------------------------------------ guards: never collide with other apps
[[ "$APP_PORT" =~ ^[0-9]+$ && "$APP_PORT" != 3000 && "$APP_PORT" != 3100 ]] || die "APP_PORT must not be 3000 (Majestica Digital) or 3100 (Buntys)"
for f in /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf; do
  [[ -e "$f" ]] || continue
  [[ "$(readlink -f "$f")" == "$(readlink -f "$NGINX_SITE" 2>/dev/null || echo none)" ]] && continue
  if grep -Eqs "server_name[^;]*\b${DOMAIN//./\\.}\b" "$f"; then die "another nginx file already serves ${DOMAIN}: $f (left untouched)"; fi
done

write_ssl_timer() {
  cat >/etc/systemd/system/${UNIT}-ssl.service <<EOF
[Unit]
Description=Majestica staff app - retry HTTPS certificate for ${DOMAIN}
After=network-online.target nginx.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/majestica-staff-install ssl --auto
EOF
  cat >/etc/systemd/system/${UNIT}-ssl.timer <<EOF
[Unit]
Description=Retry HTTPS certificate for ${DOMAIN} every 15 minutes until it works
[Timer]
OnBootSec=3min
OnUnitActiveSec=15min
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
}

do_ssl() {
  [[ -f "$NGINX_SITE" ]] || die "nginx site missing - run the install first"
  if grep -q 'managed by Certbot' "$NGINX_SITE" && [[ -d "/etc/letsencrypt/live/${DOMAIN}" ]]; then
    info "certificate already installed for ${DOMAIN}"
  else
    local resolved pub
    resolved="$(getent ahostsv4 "$DOMAIN" | awk '{print $1; exit}' || true)"
    pub="$(curl -4fsS --max-time 8 https://api.ipify.org 2>/dev/null || echo "$EXPECTED_IP")"
    info "${DOMAIN} resolves to: ${resolved:-<nothing yet>}  | this server: ${pub}"
    if [[ -z "$resolved" || ( "$resolved" != "$pub" && "$resolved" != "$EXPECTED_IP" ) ]]; then
      warn "DNS for ${DOMAIN} does not point here yet. HTTPS will be retried automatically every 15 minutes (or run: majestica-staff-install ssl)."
      return 0
    fi
    nginx -t >/dev/null 2>&1 || { warn "nginx -t fails (not caused by this app?) - not requesting a certificate now"; return 0; }
    cp -a "$NGINX_SITE" "${NGINX_SITE}.pre-ssl"
    if ! certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos -m "$LE_EMAIL" --redirect; then
      cp -a "${NGINX_SITE}.pre-ssl" "$NGINX_SITE"; nginx -t >/dev/null 2>&1 && systemctl reload nginx
      warn "certbot could not get a certificate yet (DNS may still be propagating). Will retry automatically."
      return 0
    fi
    info "certificate installed"
  fi
  # secure cookies once HTTPS works
  if [[ "$(envget COOKIE_SECURE "$APP_DIR/.env")" != "true" ]]; then
    sed -i 's/^COOKIE_SECURE=.*/COOKIE_SECURE=true/' "$APP_DIR/.env"
    systemctl restart "$UNIT"
    info "app switched to secure (HTTPS-only) login cookies"
  fi
  systemctl disable --now ${UNIT}-ssl.timer >/dev/null 2>&1 || true
  sleep 3
  info "https://${DOMAIN}/login -> HTTP $(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "https://${DOMAIN}/login" || true)"
}

if [[ "$MODE" == "ssl" ]]; then do_ssl "${2:-}"; trap - ERR; exit 0; fi
[[ "$MODE" == "install" ]] || die "unknown mode '$MODE' (use: install | ssl)"
SELF="$(readlink -f "$0")"; [[ "$SELF" == /usr/local/sbin/majestica-staff-install ]] || install -m 700 "$SELF" /usr/local/sbin/majestica-staff-install

# bundle passphrase: the same file earlier Majestica/Buntys installs left on this server (or typed, hidden)
BUNDLE_PASS=""
if [[ -s "$PASS_FILE" ]]; then info "bundle passphrase file found: ${PASS_FILE}"
elif { : </dev/tty; } 2>/dev/null; then printf 'Bundle passphrase (typing is hidden): ' >/dev/tty; IFS= read -rs BUNDLE_PASS </dev/tty; printf '\n' >/dev/tty; [[ -n "$BUNDLE_PASS" ]] || die "empty passphrase"
else die "bundle passphrase file ${PASS_FILE} not found and no terminal to ask on"; fi

# ------------------------------------------------------------------ 1. packages (install only what is missing; no upgrade)
say "1/9  Checking required packages (nothing is upgraded or removed)"
need=()
for p in nginx postgresql certbot python3-certbot-nginx rsync curl openssl; do dpkg -s "$p" >/dev/null 2>&1 || need+=("$p"); done
if ((${#need[@]})); then apt_get update; apt_get install "${need[@]}"; info "installed: ${need[*]}"; else info "nginx, postgresql, certbot already present"; fi
if ! command -v node >/dev/null 2>&1 || (( $(node -p 'process.versions.node.split(".")[0]') < 20 )); then
  install -d -m 755 /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --batch --yes --dearmor -o /etc/apt/keyrings/nodesource.gpg
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_20.x nodistro main" >/etc/apt/sources.list.d/nodesource.list
  apt_get update; apt_get install nodejs
fi
NODE_BIN="$(command -v node)"; info "node $(node -v) at ${NODE_BIN}"

# port must be free or already ours
if ss -ltnH "( sport = :${APP_PORT} )" | grep -q . && ! systemctl is-active --quiet "$UNIT"; then die "port ${APP_PORT} is already used by another program. Re-run with APP_PORT=<free port> bash $0"; fi

# ------------------------------------------------------------------ 2. app user
say "2/9  Linux user '${APP_USER}' and folder ${APP_DIR}"
id -u "$APP_USER" >/dev/null 2>&1 || useradd --system --create-home --home-dir "$APP_HOME" --shell /usr/sbin/nologin "$APP_USER"
install -d -o "$APP_USER" -g "$APP_USER" -m 750 "$APP_DIR"
info "user ready"

# ------------------------------------------------------------------ 3. secrets (generated once, reused on re-run)
ENVF="$APP_DIR/.env"
DB_PASS="$(envget DATABASE_URL "$ENVF" | sed -n "s#^postgresql://${DB_USER}:\([^@]*\)@.*#\1#p")"
SESSION_SECRET="$(envget SESSION_SECRET "$ENVF")"; SETTINGS_KEY="$(envget SETTINGS_KEY "$ENVF")"; CRON_SECRET="$(envget CRON_SECRET "$ENVF")"
COOKIE_SECURE="$(envget COOKIE_SECURE "$ENVF")"; COOKIE_SECURE="${COOKIE_SECURE:-false}"
[[ -n "$SETTINGS_KEY" ]] || SETTINGS_KEY="$(envget SETTINGS_KEY "$SECRETS_FILE")"
if [[ -z "$SETTINGS_KEY" && -f "$APP_DIR/.settings-key-issued" ]]; then die "SETTINGS_KEY missing but was issued before; restore it from ${SECRETS_FILE} (a new key would make saved integration keys unreadable)"; fi
[[ -n "$DB_PASS" ]] || DB_PASS="$(rand_hex 24)"
[[ -n "$SESSION_SECRET" ]] || SESSION_SECRET="$(rand_hex 32)"
[[ -n "$SETTINGS_KEY" ]] || SETTINGS_KEY="$(rand_hex 32)"
[[ -n "$CRON_SECRET" ]] || CRON_SECRET="$(rand_hex 24)"
BACKUP_PASS="$(envget BACKUP_PASS "$SECRETS_FILE")"; [[ -n "$BACKUP_PASS" ]] || BACKUP_PASS="$(rand_hex 32)"

write_env() {
  local tmp; tmp="$(mktemp "$APP_DIR/.env.XXXXXX")"
  cat >"$tmp" <<EOF
NODE_ENV=production
APP_MODE=production
PORT=${APP_PORT}
HOSTNAME=127.0.0.1
DATABASE_URL="postgresql://${DB_USER}:${DB_PASS}@127.0.0.1:5432/${DB_NAME}?schema=public"
SESSION_SECRET=${SESSION_SECRET}
SETTINGS_KEY=${SETTINGS_KEY}
CRON_SECRET=${CRON_SECRET}
PUBLIC_BASE_URL=https://${DOMAIN}
TRACK_ALLOWED_ORIGINS=https://majesticabeauty.com,https://www.majesticabeauty.com
COOKIE_SECURE=${COOKIE_SECURE}
NEXT_TELEMETRY_DISABLED=1
EOF
  if [[ -f "$ENVF" ]]; then   # keep keys added later by hand
    local managed=" NODE_ENV APP_MODE PORT HOSTNAME DATABASE_URL SESSION_SECRET SETTINGS_KEY CRON_SECRET PUBLIC_BASE_URL TRACK_ALLOWED_ORIGINS COOKIE_SECURE NEXT_TELEMETRY_DISABLED " line key
    while IFS= read -r line; do [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || continue; key="${line%%=*}"; [[ "$managed" == *" $key "* ]] || printf '%s\n' "$line" >>"$tmp"; done <"$ENVF"
  fi
  chown "$APP_USER:$APP_USER" "$tmp"; chmod 600 "$tmp"; mv -f "$tmp" "$ENVF"
  [[ -f "$APP_DIR/.settings-key-issued" ]] || { date '+%F %T' >"$APP_DIR/.settings-key-issued"; chmod 600 "$APP_DIR/.settings-key-issued"; }
  ( umask 077; cat >"$SECRETS_FILE" <<EOF
# Majestica staff app (admin.majesticabeauty.com) - generated $(date '+%F %T %Z'). Root only. Keep an offline copy.
DB_NAME=${DB_NAME}
DB_USER=${DB_USER}
DB_PASSWORD=${DB_PASS}
# SETTINGS_KEY encrypts the integration keys saved in the app's Settings page. Never change it.
SETTINGS_KEY=${SETTINGS_KEY}
# BACKUP_PASS decrypts nightly backups in ${BACKUP_DIR}:
#   openssl enc -d -aes-256-cbc -pbkdf2 -pass file:/root/.majestica-staff-backup-pass -in FILE.sql.gz.enc | gunzip > restore.sql
BACKUP_PASS=${BACKUP_PASS}
EOF
  ); chmod 600 "$SECRETS_FILE"
  ( umask 077; printf '%s' "$BACKUP_PASS" >/root/.majestica-staff-backup-pass ); chmod 600 /root/.majestica-staff-backup-pass
}
write_env; info ".env written (chmod 600); secrets in ${SECRETS_FILE} (root only, not shown)"

# ------------------------------------------------------------------ 4. PostgreSQL: own role + own database only
say "3/9  PostgreSQL database '${DB_NAME}' (own user '${DB_USER}')"
systemctl enable --now postgresql >/dev/null 2>&1 || true
for _ in $(seq 1 30); do pg_isready -q && break; sleep 1; done
pg_isready -q || die "PostgreSQL is not accepting connections"
psql_pg() { runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 "$@"; }
if [[ "$(psql_pg -tAc "SELECT 1 FROM pg_roles WHERE rolname='${DB_USER}'")" == "1" ]]; then
  psql_pg -v pw="$DB_PASS" >/dev/null <<<"ALTER ROLE ${DB_USER} WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD :'pw';"
else
  psql_pg -v pw="$DB_PASS" >/dev/null <<<"CREATE ROLE ${DB_USER} WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD :'pw';"
fi
[[ "$(psql_pg -tAc "SELECT 1 FROM pg_database WHERE datname='${DB_NAME}'")" == "1" ]] || psql_pg -c "CREATE DATABASE ${DB_NAME} OWNER ${DB_USER} ENCODING 'UTF8' TEMPLATE template0" >/dev/null
psql_pg -c "REVOKE ALL ON DATABASE ${DB_NAME} FROM PUBLIC;" -c "GRANT CONNECT, TEMP ON DATABASE ${DB_NAME} TO ${DB_USER};" >/dev/null
info "database ready (other databases untouched)"

# ------------------------------------------------------------------ 5. bundle: download, verify, decrypt, unpack
say "4/9  App code (encrypted bundle)"
app_changed=0
work="$(mktemp -d /var/tmp/mjstaff.XXXXXX)"; trap 'rm -rf "$work"' EXIT
if curl -fL --retry 4 --retry-delay 3 --connect-timeout 20 --max-time 600 -sS -o "$work/b.enc" "$BUNDLE_URL"; then
  [[ "$(sha256sum "$work/b.enc" | cut -d' ' -f1)" == "$BUNDLE_SHA256" ]] || die "bundle checksum mismatch - download corrupted or replaced"
  info "bundle downloaded, checksum OK"
  if [[ -n "$BUNDLE_PASS" ]]; then export BUNDLE_PASS; openssl enc -d -aes-256-cbc -pbkdf2 -pass env:BUNDLE_PASS -in "$work/b.enc" -out "$work/b.tgz" 2>/dev/null || die "decryption failed (wrong passphrase?)"; unset BUNDLE_PASS
  else openssl enc -d -aes-256-cbc -pbkdf2 -pass file:"$PASS_FILE" -in "$work/b.enc" -out "$work/b.tgz" 2>/dev/null || die "decryption failed (wrong passphrase file?)"; fi
  mkdir "$work/s"; tar -xzf "$work/b.tgz" -C "$work/s"
  [[ -f "$work/s/package.json" ]] && grep -q '"name": "majestica-staff-app"' "$work/s/package.json" || die "bundle is not the Majestica staff app"
  rsync -a --delete --exclude=/.env --exclude=/node_modules --exclude=/.next --exclude=/.settings-key-issued "$work/s"/ "$APP_DIR"/
  chown -R "$APP_USER:$APP_USER" "$APP_DIR"; chmod 750 "$APP_DIR"
  app_changed=1; info "code unpacked to ${APP_DIR}"
elif [[ -f "$APP_DIR/package.json" ]]; then
  warn "bundle link not reachable (it is temporary) - keeping the app already in ${APP_DIR}"
  [[ -d "$APP_DIR/.next" ]] || app_changed=1
else
  die "could not download the bundle (the temporary link may have expired - ask for a fresh command)"
fi

# ------------------------------------------------------------------ 6. dependencies, schema, first owner, build
if [[ $app_changed -eq 1 ]]; then
  say "5/9  Installing dependencies, creating tables, building (3-6 minutes)"
  as_app "npm ci --include=dev --no-audit --no-fund --loglevel=error"
  as_app "npx prisma db push --skip-generate"
  info "database tables ready (no sample data)"
  rm -f "$APP_DIR/.owner-first-login"
  as_app "umask 077; OWNER_EMAIL='$OWNER_EMAIL' OWNER_NAME='$OWNER_NAME' OWNER_PASS_FILE='$APP_DIR/.owner-first-login' npx tsx prisma/init-prod.ts" || die "first-run init failed"
  if [[ -f "$APP_DIR/.owner-first-login" ]]; then
    ( umask 077; cat "$APP_DIR/.owner-first-login" >"$OWNER_FILE" ); chown root:root "$OWNER_FILE"; chmod 600 "$OWNER_FILE"; rm -f "$APP_DIR/.owner-first-login"
    info "owner login created -> ${OWNER_FILE} (root only)"
  fi
  rm -rf "$APP_DIR/.next"
  as_app "npm run build" >/dev/null || { as_app "npm run build" | tail -40; die "build failed"; }
  info "build done"
fi

# ------------------------------------------------------------------ 7. systemd service + nightly backup
say "6/9  Service '${UNIT}' on 127.0.0.1:${APP_PORT}"
cat >"$UNIT_FILE" <<EOF
[Unit]
Description=Majestica Beauty staff app (admin.majesticabeauty.com)
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${APP_DIR}
EnvironmentFile=${APP_DIR}/.env
ExecStart=${NODE_BIN} ${APP_DIR}/node_modules/next/dist/bin/next start -p ${APP_PORT} -H 127.0.0.1
Restart=always
RestartSec=3
MemoryMax=900M
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true

[Install]
WantedBy=multi-user.target
EOF
install -d -m 700 "$BACKUP_DIR"
cat >/usr/local/sbin/majestica-staff-backup <<EOF
#!/usr/bin/env bash
set -euo pipefail; umask 077
out="${BACKUP_DIR}/${DB_NAME}-\$(date +%F-%H%M).sql.gz.enc"
runuser -u postgres -- pg_dump --no-owner --no-privileges "${DB_NAME}" | gzip -9 | openssl enc -aes-256-cbc -pbkdf2 -salt -pass file:/root/.majestica-staff-backup-pass -out "\$out.part"
mv -f "\$out.part" "\$out"
find "${BACKUP_DIR}" -maxdepth 1 -name '${DB_NAME}-*.sql.gz.enc' -mtime +13 -delete
EOF
chmod 700 /usr/local/sbin/majestica-staff-backup
cat >/etc/systemd/system/${UNIT}-backup.service <<EOF
[Unit]
Description=Majestica staff app encrypted database backup
After=postgresql.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/majestica-staff-backup
EOF
cat >/etc/systemd/system/${UNIT}-backup.timer <<EOF
[Unit]
Description=Nightly Majestica staff app backup (03:10)
[Timer]
OnCalendar=*-*-* 03:10:00
Persistent=true
RandomizedDelaySec=10m
[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now ${UNIT}-backup.timer >/dev/null 2>&1 || warn "could not enable the backup timer"
systemctl enable "$UNIT" >/dev/null 2>&1
systemctl restart "$UNIT"
for _ in $(seq 1 60); do curl -fsS -o /dev/null --max-time 3 "http://127.0.0.1:${APP_PORT}/login" 2>/dev/null && break; sleep 1; done
curl -fsS -o /dev/null --max-time 5 "http://127.0.0.1:${APP_PORT}/login" || { journalctl -u "$UNIT" -n 30 --no-pager || true; die "app did not start on 127.0.0.1:${APP_PORT}"; }
info "app is answering on 127.0.0.1:${APP_PORT}"

# ------------------------------------------------------------------ 8. nginx: only our own site file
say "7/9  nginx site for ${DOMAIN} (other sites not touched)"
nginx -t >/dev/null 2>&1 || die "nginx config was already invalid before this installer (nginx -t). Not changing nginx."
if [[ -f "$NGINX_SITE" ]] && grep -q 'managed by Certbot' "$NGINX_SITE"; then
  info "site file already has HTTPS (certbot) - left as is"
else
  cat >"$NGINX_SITE" <<EOF
# Managed by majestica-staff-install - only ${DOMAIN}
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN};
    client_max_body_size 5m;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Permissions-Policy "camera=(self), microphone=(), geolocation=()" always;
    location / {
        proxy_pass http://127.0.0.1:${APP_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Connection "";
        proxy_read_timeout 60s;
    }
}
EOF
fi
ln -sf "$NGINX_SITE" "$NGINX_ENABLED"
if ! nginx -t >/dev/null 2>&1; then rm -f "$NGINX_ENABLED"; nginx -t >/dev/null 2>&1 || true; die "nginx rejected the new site; it was removed again and nginx was not reloaded"; fi
systemctl reload nginx
info "nginx -> app: HTTP $(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H "Host: ${DOMAIN}" http://127.0.0.1/login || true)"

# ------------------------------------------------------------------ 9. HTTPS (now, or retried automatically)
say "8/9  HTTPS certificate"
write_ssl_timer
do_ssl
if ! grep -q 'managed by Certbot' "$NGINX_SITE"; then systemctl enable --now ${UNIT}-ssl.timer >/dev/null 2>&1 && info "automatic HTTPS retry every 15 min is on"; fi

say "9/9  Check that the other apps still answer"
for u in buntys-app majestica nginx postgresql; do systemctl list-unit-files "$u.service" >/dev/null 2>&1 && systemctl cat "$u" >/dev/null 2>&1 && info "$u: $(systemctl is-active "$u" 2>/dev/null || true)" || true; done

trap - ERR
say "DONE"
cat <<EOF

  App        : https://${DOMAIN}/login   (service ${UNIT}, user ${APP_USER}, 127.0.0.1:${APP_PORT})
  First login: cat ${OWNER_FILE}     <- email + password for the owner (root-only file; delete it after you change the password)
  Secrets    : ${SECRETS_FILE}  (root only; DB password, SETTINGS_KEY, BACKUP_PASS)
  Messages   : customer WhatsApp/SMS/email are ONLY LOGGED, nothing is sent
  Backups    : nightly 03:10 -> ${BACKUP_DIR} (encrypted, 14 days)
  Logs       : journalctl -u ${UNIT} -f     ${LOG_FILE}
  Re-run     : majestica-staff-install   |  HTTPS retry: majestica-staff-install ssl
EOF
