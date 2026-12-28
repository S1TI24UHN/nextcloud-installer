#!/usr/bin/env bash
# =============================================================================
# 01-setup-server.sh
# Dijalankan DI DALAM VM UBUNTU (server Nextcloud). Satu script untuk semuanya:
#   - Install Podman, BIND9, Nginx, UFW, mkcert, Fail2Ban
#   - DNS lokal: cloud.gns3.lab -> IP VM
#   - Stack Nextcloud via podman-compose (mariadb + redis + app + web + cron)
#   - Nginx reverse proxy HTTP (port 80) -> 127.0.0.1:8080
#   - HTTPS: mkcert di VM -> cert cloud.gns3.lab + *.gns3.lab + IP VM
#            vhost 443 + redirect 80->443, header keamanan, occ https
#   - Hardening keamanan: password policy 12+, 2FA admin, kebijakan share
#     link (wajib password + expiry 7 hari), audit log, brute-force, Fail2Ban
#   - Backup 3-2-1 harian (/usr/local/bin/nextcloud-backup + cron)
#   - Firewall UFW
#   - Helper CLI 'nextcloud'
# Setelah selesai: impor root CA dari VM ke host (perintah dicetak di akhir).
# =============================================================================
set -euo pipefail

# ========================
# VARIABEL KONFIGURASI
# ========================
DOMAIN="cloud.gns3.lab"
ZONE="gns3.lab"
PROJECT_DIR="$HOME/nextcloud-podman"
SSL_DIR="/etc/nginx/ssl"
CA_DIR="$HOME/.local/share/mkcert"     # lokasi rootCA.pem hasil `mkcert -install`

# Kredensial bisa dioverride lewat env. Ganti default sebelum dipakai di luar lab.
DB_NAME="${DB_NAME:-nextcloud}"
DB_USER="${DB_USER:-ncuser}"
DB_PASS="${DB_PASS:-PasswordKuatAnda123!}"
DB_ROOT_PASS="${DB_ROOT_PASS:-RootPassKuat2026!}"
NC_ADMIN="${NC_ADMIN:-admin}"
NC_ADMIN_PASS="${NC_ADMIN_PASS:-AdminKuat2026!}"

# Pemilik container rootless Podman + lokasi file pendukung backup/cron.
RUN_USER="$(id -un)"
RUN_HOME="$HOME"

# IP VM diambil dari interface default (bukan hardcode), bisa dioverride via env.
if [[ -z "${VM_IP:-}" ]]; then
  VM_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
fi
if [[ -z "${VM_IP:-}" ]]; then
  echo "ERROR: gagal menentukan IP VM. Set manual: VM_IP=192.168.x.x ./01-setup-server.sh" >&2
  exit 1
fi
echo "Menggunakan VM_IP=$VM_IP"

echo "[1/11] Update & install dependencies (Podman, BIND9, Nginx, UFW, mkcert, Fail2Ban)..."
sudo apt update && sudo apt install -y \
  podman podman-compose bind9 bind9utils nginx ufw curl libnss3-tools fail2ban
if ! command -v mkcert &>/dev/null; then
  sudo curl -fsSL "https://dl.filippo.io/mkcert/latest?for=linux/amd64" -o /usr/local/bin/mkcert
  sudo chmod +x /usr/local/bin/mkcert
fi

echo "[2/11] Konfigurasi BIND9 DNS lokal ($ZONE -> $VM_IP)..."
sudo tee /etc/bind/named.conf.local > /dev/null <<EOF
zone "$ZONE" {
    type master;
    file "/etc/bind/db.$ZONE";
};
EOF

sudo tee "/etc/bind/db.$ZONE" > /dev/null <<EOF
\$TTL    604800
@       IN      SOA     ns1.$ZONE. admin.$ZONE. (
                              2         ; Serial
                         604800         ; Refresh
                          86400         ; Retry
                        2419200         ; Expire
                         604800 )       ; Negative Cache TTL
;
@       IN      NS      ns1.$ZONE.
@       IN      A       $VM_IP
ns1     IN      A       $VM_IP
cloud   IN      A       $VM_IP
EOF

# Paksa BIND hanya IPv4 (hindari error bind IPv6 di GNS3)
sudo sed -i 's/OPTIONS="-u bind"/OPTIONS="-u bind -4"/g' /etc/default/named
sudo named-checkconf
sudo named-checkzone "$ZONE" "/etc/bind/db.$ZONE"
sudo systemctl enable --now named
sudo systemctl restart named

# Arahkan systemd-resolved (stub 127.0.0.53) ke BIND9 lokal untuk zona $ZONE,
# supaya `nslookup cloud.$ZONE` dari VM sendiri tidak NXDOMAIN.
if command -v resolvectl >/dev/null 2>&1 && systemctl is-active --quiet systemd-resolved; then
  sudo mkdir -p /etc/systemd/resolved.conf.d
  sudo tee "/etc/systemd/resolved.conf.d/local-$ZONE.conf" >/dev/null <<EOF
[Resolve]
DNS=127.0.0.1
Domains=~$ZONE
EOF
  sudo systemctl restart systemd-resolved
  resolvectl flush-caches >/dev/null 2>&1 || true
  echo "  systemd-resolved diarahkan: *.$ZONE -> 127.0.0.1 (BIND9)"
fi

# Verifikasi resolusi DNS lokal (apex $ZONE + cloud.$ZONE)
if getent hosts "$ZONE" >/dev/null 2>&1 && getent hosts "cloud.$ZONE" >/dev/null 2>&1; then
  echo "  DNS lokal OK: $ZONE -> $(getent hosts "$ZONE" | awk '{print $1}' | head -1), cloud.$ZONE -> $(getent hosts "cloud.$ZONE" | awk '{print $1}' | head -1)"
else
  echo "  PERINGATAN: $ZONE / cloud.$ZONE belum teresolusi dari VM." >&2
  echo "  Cek: resolvectl status ; nslookup cloud.$ZONE 127.0.0.1 ; sudo named-checkzone $ZONE /etc/bind/db.$ZONE" >&2
fi

echo "[3/11] Menyiapkan direktori & file Podman Compose..."
mkdir -p "$PROJECT_DIR"
cd "$PROJECT_DIR"

# nginx.conf ini untuk container "web" (php-fpm upstream), BUKAN nginx host.
cat > nginx.conf <<'EOF'
upstream php-handler {
    server app:9000;
}

server {
    listen 80;
    root /var/www/html;
    client_max_body_size 512M;
    fastcgi_buffers 64 4K;

    index index.php index.html /index.php$request_uri;

    location = /.well-known/carddav { return 301 $scheme://$host:$server_port/remote.php/dav; }
    location = /.well-known/caldav  { return 301 $scheme://$host:$server_port/remote.php/dav; }

    location ~ ^/(?:build|tests|config|lib|3rdparty|templates|data)(?:$|/)  { return 404; }
    location ~ ^/(?:\.|autotest|occ|issue|indie|db_|console)                { return 404; }

    location / {
        try_files $uri $uri/ /index.php$request_uri;
    }

    location ~ \.php(?:$|/) {
        fastcgi_split_path_info ^(.+?\.php)(/.*)$;
        set $path_info $fastcgi_path_info;
        try_files $fastcgi_script_name =404;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
        fastcgi_param PATH_INFO $path_info;
        fastcgi_param modHeadersAvailable true;
        fastcgi_param front_controller_active true;
        fastcgi_pass php-handler;
        fastcgi_intercept_errors on;
        fastcgi_request_buffering off;
    }

    location ~ \.(?:css|js|svg|gif|png|jpg|ico|wasm|tflite|map|ogg|flac)$ {
        try_files $uri /index.php$request_uri;
        expires 6M;
        access_log off;
    }
}
EOF

cat > compose.yaml <<EOF
services:
  db:
    image: docker.io/library/mariadb:10.11
    restart: unless-stopped
    command: --transaction-isolation=READ-COMMITTED --log-bin=binlog --binlog-format=ROW
    volumes:
      - db_data:/var/lib/mysql
    environment:
      - MYSQL_ROOT_PASSWORD=$DB_ROOT_PASS
      - MYSQL_DATABASE=$DB_NAME
      - MYSQL_USER=$DB_USER
      - MYSQL_PASSWORD=$DB_PASS

  redis:
    image: docker.io/library/redis:alpine
    restart: unless-stopped

  app:
    image: docker.io/library/nextcloud:fpm
    restart: unless-stopped
    depends_on:
      - db
      - redis
    volumes:
      - nextcloud_data:/var/www/html
    environment:
      - MYSQL_HOST=db
      - MYSQL_DATABASE=$DB_NAME
      - MYSQL_USER=$DB_USER
      - MYSQL_PASSWORD=$DB_PASS
      - REDIS_HOST=redis
      - PHP_MEMORY_LIMIT=512M
      - PHP_UPLOAD_LIMIT=512M

  web:
    image: docker.io/library/nginx:alpine
    restart: unless-stopped
    ports:
      - "127.0.0.1:8080:80"
    depends_on:
      - app
    volumes:
      - nextcloud_data:/var/www/html:ro
      - ./nginx.conf:/etc/nginx/conf.d/default.conf:ro

  cron:
    image: docker.io/library/nextcloud:fpm
    restart: unless-stopped
    depends_on:
      - db
      - redis
      - app
    volumes:
      - nextcloud_data:/var/www/html
    environment:
      - MYSQL_HOST=db
      - MYSQL_DATABASE=$DB_NAME
      - MYSQL_USER=$DB_USER
      - MYSQL_PASSWORD=$DB_PASS
      - REDIS_HOST=redis
      - PHP_MEMORY_LIMIT=512M
      - PHP_UPLOAD_LIMIT=512M
    entrypoint: /cron.sh

volumes:
  db_data:
  nextcloud_data:
EOF

echo "[4/11] Menjalankan stack Podman..."
podman-compose up -d

echo "[5/11] Menunggu container db & app siap..."
# 1) Tunggu MariaDB benar-benar menerima koneksi.
for i in $(seq 1 60); do
  if podman-compose exec -T db mariadb-admin ping --silent >/dev/null 2>&1; then
    echo "  db siap setelah ${i}0 detik."
    break
  fi
  sleep 2
done

# 2) Tunggu entrypoint image nextcloud:fpm selesai mengisi /var/www/html
#    (occ belum ada sebelum ini, kalau dipanggil terlalu cepat akan fatal error).
for i in $(seq 1 90); do
  if podman-compose exec -T -u www-data app test -f /var/www/html/occ >/dev/null 2>&1; then
    echo "  app siap setelah ${i}0 detik."
    break
  fi
  sleep 2
done
podman-compose exec -T -u www-data app test -f /var/www/html/occ \
  || { echo "ERROR: /var/www/html/occ belum ada, entrypoint app gagal. Cek: podman logs nextcloud-podman_app_1" >&2; exit 1; }

echo "[6/11] Inisialisasi Nextcloud (occ)..."
nc_occ() { podman-compose exec -T -u www-data app php occ "$@"; }

# Idempoten: kalau sudah terpasang, lewati install.
if podman-compose exec -T -u www-data app php occ status 2>/dev/null | grep -q "installed: true"; then
  echo "  Nextcloud sudah terpasang, melewati maintenance:install."
else
  podman-compose exec -T -u www-data app php occ maintenance:install \
    --database "mysql" \
    --database-name "$DB_NAME" \
    --database-user "$DB_USER" \
    --database-pass "$DB_PASS" \
    --database-host "db" \
    --admin-user "$NC_ADMIN" \
    --admin-pass "$NC_ADMIN_PASS"
fi

nc_occ config:system:set trusted_domains 1 --value="$VM_IP"
nc_occ config:system:set trusted_domains 2 --value="$DOMAIN"

echo "[7/11] Hardening keamanan Nextcloud..."

# 7a) Password policy: minimal 12 karakter, kombinasi karakter, cek password bocor (HIBP)
nc_occ app:enable password_policy >/dev/null
nc_occ config:app:set password_policy minLength --value=12 >/dev/null
nc_occ config:app:set password_policy enforceNonCommonPassword --value=yes >/dev/null
nc_occ config:app:set password_policy enforceUpperLowerCase --value=yes >/dev/null
nc_occ config:app:set password_policy enforceNumericCharacters --value=yes >/dev/null
nc_occ config:app:set password_policy enforceSpecialCharacters --value=yes >/dev/null
nc_occ config:app:set password_policy enforceHaveIBeenPwned --value=yes >/dev/null

# 7b) 2FA (TOTP) diwajibkan untuk grup admin
if nc_occ app:enable twofactor_totp >/dev/null 2>&1; then
  if nc_occ twofactorauth:enforce --on --group=admin >/dev/null 2>&1 \
     || nc_occ twofactorauth:enforce --group=admin >/dev/null 2>&1; then
    echo "  2FA (TOTP) diwajibkan untuk grup admin."
  else
    echo "  PERINGATAN: gagal enforce 2FA admin; jalankan manual: occ twofactorauth:enforce --on --group=admin" >&2
  fi
else
  echo "  PERINGATAN: app twofactor_totp tidak bisa di-enable (offline?); 2FA belum diwajibkan." >&2
fi

# 7c) Kebijakan public link sharing: wajib password + kedaluwarsa otomatis 7 hari
nc_occ config:app:set core shareapi_enforce_links_password --value=yes >/dev/null
nc_occ config:app:set core shareapi_enable_link_password_by_default --value=yes >/dev/null
nc_occ config:app:set core shareapi_default_expire_date --value=yes >/dev/null
nc_occ config:app:set core shareapi_expire_after_n_days --value=7 >/dev/null
nc_occ config:app:set core shareapi_enforce_expire_date --value=yes >/dev/null
nc_occ config:app:set core link_defaultExpDays --value=7 >/dev/null

# 7d) Audit log aktivitas kritis (login/logout, gagal auth, perubahan user/share)
nc_occ app:enable admin_audit >/dev/null

# 7e) Hardening config.php: brute-force, cache APCu+Redis, log
nc_occ config:system:set auth.bruteforce.protection.enabled --value=true --type=boolean >/dev/null
nc_occ config:system:set memcache.local --value='\OC\Memcache\APCu' >/dev/null
[[ -n "$(nc_occ config:system:get memcache.distributed 2>/dev/null || true)" ]] \
  || nc_occ config:system:set memcache.distributed --value='\OC\Memcache\Redis' >/dev/null
[[ -n "$(nc_occ config:system:get memcache.locking 2>/dev/null || true)" ]] \
  || nc_occ config:system:set memcache.locking --value='\OC\Memcache\Redis' >/dev/null
if [[ -z "$(nc_occ config:system:get redis 2>/dev/null || true)" ]]; then
  nc_occ config:system:set redis host --value=redis >/dev/null
  nc_occ config:system:set redis port --value=6379 >/dev/null
fi
nc_occ config:system:set loglevel --value=2 --type=integer >/dev/null
nc_occ config:system:set log_type --value=file >/dev/null

# 7f) Background jobs lewat cron (container cron di compose)
nc_occ background:cron >/dev/null

# 7g) Izin config.php: hanya www-data, tidak bisa dibaca user lain
podman-compose exec -T -u www-data app chmod 640 /var/www/html/config/config.php
podman-compose exec -T -u www-data app chmod 750 /var/www/html/config
echo "  Hardening keamanan Nextcloud selesai."

echo "[8/11] Konfigurasi Nginx reverse proxy (HTTP port 80) & Firewall UFW..."
sudo tee "/etc/nginx/sites-available/$DOMAIN.conf" > /dev/null <<EOF
server {
    listen 80;
    server_name $DOMAIN;
    client_max_body_size 512M;

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_buffering off;
        proxy_request_buffering off;
    }
}
EOF

sudo ln -sf "/etc/nginx/sites-available/$DOMAIN.conf" "/etc/nginx/sites-enabled/"
sudo rm -f /etc/nginx/sites-enabled/default
sudo nginx -t
sudo systemctl enable --now nginx
sudo systemctl restart nginx

# UFW: profile "OpenSSH" tidak selalu ada (tergantung paket openssh-server).
# Pakai port 22/tcp langsung supaya tidak gagal di set -e.
sudo ufw allow 22/tcp
sudo ufw allow 53/tcp
sudo ufw allow 53/udp
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw --force enable

# -----------------------------------------------------------------------------
# HTTPS: mkcert di VM (root CA dibuat di VM), vhost 443, occ https
# Host tinggal impor root CA yang diterbitkan di sini (perintah dicetak di akhir).
# -----------------------------------------------------------------------------
echo "[9/11] Mengaktifkan HTTPS (mkcert di VM) untuk $DOMAIN..."
# mkcert butuh HOME yang bertulis + trust store user; jalankan sebagai user ini
# (bukan sudo) supaya rootCA.pem masuk ke trust store user dan tersimpan di $CA_DIR.
if [[ "$(id -u)" -eq 0 ]]; then
  echo "  PERINGATAN: script dijalankan sebagai root; root CA akan ada di /root/.local/share/mkcert." >&2
  echo "  Disarankan jalankan sebagai user biasa (mis. ubuntu) agar konsisten." >&2
fi
mkcert -install

sudo mkdir -p "$SSL_DIR"
sudo chmod 700 "$SSL_DIR"
# Generate cert untuk domain, wildcard zone, dan IP VM (san)
mkcert -cert-file "/tmp/$DOMAIN.crt" -key-file "/tmp/$DOMAIN.key" \
  "$DOMAIN" "*.$ZONE" "$VM_IP"
sudo install -m 644 "/tmp/$DOMAIN.crt" "$SSL_DIR/$DOMAIN.crt"
sudo install -m 600 "/tmp/$DOMAIN.key" "$SSL_DIR/$DOMAIN.key"
sudo chown root:root "$SSL_DIR/$DOMAIN.crt" "$SSL_DIR/$DOMAIN.key"
rm -f "/tmp/$DOMAIN.crt" "/tmp/$DOMAIN.key"

# Vhost HTTPS: heredoc NGX tanpa kutip => variabel shell ($DOMAIN, $SSL_DIR) diekspansi,
# sedangkan variabel nginx ditulis dengan \$ supaya jadi $host dsb.
sudo tee "/etc/nginx/sites-available/$DOMAIN.conf" > /dev/null <<NGX
server {
    listen 80;
    server_name $DOMAIN;
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl http2;
    server_name $DOMAIN;

    ssl_certificate     $SSL_DIR/$DOMAIN.crt;
    ssl_certificate_key $SSL_DIR/$DOMAIN.key;

    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers on;

    client_max_body_size 512M;
    add_header Strict-Transport-Security "max-age=15552000; includeSubDomains" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Permitted-Cross-Domain-Policies "none" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;

        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_buffering off;
        proxy_request_buffering off;
    }
}
NGX

sudo ln -sf "/etc/nginx/sites-available/$DOMAIN.conf" "/etc/nginx/sites-enabled/"
sudo rm -f /etc/nginx/sites-enabled/default
sudo nginx -t
sudo systemctl restart nginx

cd "$PROJECT_DIR"
nc_occ config:system:set overwriteprotocol --value="https"
nc_occ config:system:set overwrite.cli.url --value="https://$DOMAIN"

# -----------------------------------------------------------------------------
# Fail2Ban + Backup 3-2-1
# -----------------------------------------------------------------------------
echo "[10/11] Konfigurasi Fail2Ban & backup 3-2-1..."

# Path host file log Nextcloud (di dalam volume rootless Podman)
NC_LOG_HOST=""
NC_VOL_SRC="$(podman inspect nextcloud-podman_app_1 \
  --format '{{range .Mounts}}{{if eq .Destination "/var/www/html"}}{{.Source}}{{end}}{{end}}' 2>/dev/null || true)"
if [[ -n "$NC_VOL_SRC" && -d "$NC_VOL_SRC/data" ]]; then
  podman-compose exec -T -u www-data app touch /var/www/html/data/nextcloud.log >/dev/null 2>&1 || true
  NC_LOG_HOST="$NC_VOL_SRC/data/nextcloud.log"
fi

if [[ -n "$NC_LOG_HOST" ]]; then
  sudo tee /etc/fail2ban/filter.d/nextcloud.conf >/dev/null <<'EOF'
[Definition]
datepattern = "time":"%%Y-%%m-%%dT%%H:%%M:%%S
failregex = ^.*"remoteAddr":"<HOST>".*"message":"Login failed:.*$
ignoreregex =
EOF
  sudo tee /etc/fail2ban/jail.d/nextcloud.local >/dev/null <<EOF
[nextcloud]
enabled = true
port = http,https
filter = nextcloud
logpath = $NC_LOG_HOST
backend = auto
maxretry = 5
findtime = 300
bantime = 3600
EOF
  if sudo fail2ban-client -t >/dev/null 2>&1; then
    sudo systemctl enable --now fail2ban
    sudo systemctl restart fail2ban
    echo "  Fail2Ban aktif (jail Nextcloud + sshd default)."
  else
    echo "  PERINGATAN: konfigurasi Fail2Ban tidak valid; cek: sudo fail2ban-client -t" >&2
  fi
else
  echo "  PERINGATAN: path log Nextcloud tidak ditemukan; konfigurasi jail Fail2Ban dilewati." >&2
fi

# Script backup 3-2-1: DB + config/ + data/ + apps/ + daftar aplikasi.
# Dijalankan sebagai user pemilik container rootless (bukan root).
sudo tee /usr/local/bin/nextcloud-backup >/dev/null <<'EOF'
#!/usr/bin/env bash
# Backup Nextcloud 3-2-1 (lokal harian; salin ke off-site untuk melengkapi 3-2-1)
set -euo pipefail
umask 077

ENV_FILE="${NEXTCLOUD_BACKUP_ENV:-$HOME/.config/nextcloud-backup.env}"
if [[ -f "$ENV_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$ENV_FILE"
fi
APP_CONTAINER="${APP_CONTAINER:-nextcloud-podman_app_1}"
DB_CONTAINER="${DB_CONTAINER:-nextcloud-podman_db_1}"
DB_NAME="${DB_NAME:-nextcloud}"
DB_USER="${DB_USER:-ncuser}"
DB_PASS="${DB_PASS:-}"
BACKUP_ROOT="${BACKUP_ROOT:-$HOME/nextcloud-backups}"
RETENTION_DAYS="${RETENTION_DAYS:-14}"

STAMP="$(date +%F_%H%M%S)"
BACKUP_DIR="$BACKUP_ROOT/nextcloud_$STAMP"
mkdir -p "$BACKUP_DIR"
log() { echo "[$(date '+%F %T')] $*"; }

MAINT_ON=0
cleanup() {
  if [[ "$MAINT_ON" -eq 1 ]]; then
    podman exec -u www-data "$APP_CONTAINER" php occ maintenance:mode --off >/dev/null 2>&1 || true
    log "Maintenance mode OFF"
  fi
}
trap cleanup EXIT

log "Mengaktifkan maintenance mode..."
podman exec -u www-data "$APP_CONTAINER" php occ maintenance:mode --on >/dev/null
MAINT_ON=1

log "Backup database ($DB_NAME)..."
podman exec -e MYSQL_PWD="$DB_PASS" "$DB_CONTAINER" \
  mysqldump --single-transaction --routines --triggers -u"$DB_USER" "$DB_NAME" > "$BACKUP_DIR/db.sql"

log "Backup config/, data/, apps/..."
podman exec -u www-data "$APP_CONTAINER" \
  tar -C /var/www/html -cf - config data apps | tar -C "$BACKUP_DIR" -xf -

log "Menyimpan daftar aplikasi..."
podman exec -u www-data "$APP_CONTAINER" php occ app:list > "$BACKUP_DIR/apps-list.txt"

podman exec -u www-data "$APP_CONTAINER" php occ maintenance:mode --off >/dev/null
MAINT_ON=0
log "Maintenance mode OFF"

# Verifikasi dump SQL berisi data
if [[ ! -s "$BACKUP_DIR/db.sql" ]] || ! grep -q "CREATE TABLE" "$BACKUP_DIR/db.sql"; then
  echo "ERROR: dump database kosong/tidak valid: $BACKUP_DIR/db.sql" >&2
  exit 1
fi

# Rotasi backup lokal
find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'nextcloud_*' -mtime +"$RETENTION_DAYS" -exec rm -rf {} +

log "SELESAI. Backup: $BACKUP_DIR"
log "3-2-1: salin $BACKUP_DIR ke media/lokasi off-site (mis. rsync ke host/NAS)."
EOF
sudo chmod 755 /usr/local/bin/nextcloud-backup

# Simpan kredensial DB untuk script backup (hanya user ini, mode 600)
mkdir -p "$RUN_HOME/.config"
chmod 700 "$RUN_HOME/.config"
{
  printf 'APP_CONTAINER=%q\n' "nextcloud-podman_app_1"
  printf 'DB_CONTAINER=%q\n' "nextcloud-podman_db_1"
  printf 'DB_NAME=%q\n' "$DB_NAME"
  printf 'DB_USER=%q\n' "$DB_USER"
  printf 'DB_PASS=%q\n' "$DB_PASS"
} > "$RUN_HOME/.config/nextcloud-backup.env"
chmod 600 "$RUN_HOME/.config/nextcloud-backup.env"

# Cron harian backup (jam 02:00) sebagai user pemilik container
sudo tee /etc/cron.d/nextcloud-backup >/dev/null <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
0 2 * * * $RUN_USER /usr/local/bin/nextcloud-backup >> $RUN_HOME/nextcloud-backup.log 2>&1
EOF
sudo chmod 644 /etc/cron.d/nextcloud-backup

# Uji backup pertama (sekaligus verifikasi dump .sql & maintenance mode kembali OFF)
if /usr/local/bin/nextcloud-backup; then
  echo "  Uji backup awal OK ($RUN_HOME/nextcloud-backups)."
else
  echo "  PERINGATAN: uji backup awal gagal; cek log di atas." >&2
fi

# -----------------------------------------------------------------------------
# Helper CLI "nextcloud" (add user / add domain / list / del / status)
# -----------------------------------------------------------------------------
echo "[11/11] Memasang helper CLI 'nextcloud' di /usr/local/bin..."
# Helper disematkan di installer supaya self-contained: cukup jalankan script ini,
# lalu perintah `nextcloud` langsung tersedia (tidak perlu meng-copy file helper).
sudo tee /usr/local/bin/nextcloud >/dev/null <<'NEXTCLOUD_HELPER_EOF'
#!/usr/bin/env bash
# =============================================================================
# nextcloud — helper CLI untuk Nextcloud di VM (podman-compose stack)
#
# Pemakaian:
#   nextcloud add user [username]     Tambah user Nextcloud (dialog interaktif)
#   nextcloud add group [nama]        Tambah grup
#   nextcloud add domain [domain]     Tambah trusted domain/URL
#   nextcloud list users              Daftar user
#   nextcloud list groups             Daftar grup (+ jumlah anggota)
#   nextcloud list domains            Daftar trusted domain
#   nextcloud del user <username>     Hapus user
#   nextcloud del group <nama>        Hapus grup
#   nextcloud del domain <domain>     Hapus trusted domain
#   nextcloud group adduser <user> <grup>     Masukkan user ke grup
#   nextcloud group removeuser <user> <grup>  Keluarkan user dari grup
#   nextcloud status                  Status Nextcloud
#   nextcloud help
#
# Semua perintah bisa non-interaktif lewat flag, contoh:
#   nextcloud add user --user budi --name "Budi" --email b@x.id --password R4has! --group admin
# =============================================================================
set -euo pipefail

# -------------------------
# Konfigurasi
# -------------------------
PROJECT_DIR="${NEXTCLOUD_DIR:-$HOME/nextcloud-podman}"
APP_CONTAINER="${NEXTCLOUD_APP_CONTAINER:-nextcloud-podman_app_1}"
OCC_USER="www-data"

# -------------------------
# Util
# -------------------------
die() { echo "ERROR: $*" >&2; exit 1; }

need_stack() {
  command -v podman >/dev/null || die "podman tidak ditemukan"
  [[ -f "$PROJECT_DIR/compose.yaml" ]] || die "compose.yaml tidak ada di $PROJECT_DIR (set NEXTCLOUD_DIR=...)"
  podman container exists "$APP_CONTAINER" \
    || die "container $APP_CONTAINER tidak ada. Jalankan: cd $PROJECT_DIR && podman-compose up -d"
  podman container inspect -f '{{.State.Running}}' "$APP_CONTAINER" 2>/dev/null | grep -q true \
    || die "container $APP_CONTAINER tidak running"
}

occ() { podman exec -u "$OCC_USER" "$APP_CONTAINER" php occ "$@"; }

# Dialog: whiptail kalau tersedia & TTY interaktif, kalau tidak pakai prompt teks.
have_tui() { [[ -t 0 && -t 1 ]] && command -v whiptail >/dev/null 2>&1; }

show_help() {
  # Baris 5..21 = blok komentar "Pemakaian" di header file ini.
  awk 'NR>=5 && NR<=21 { sub(/^# ?/,""); print }' "$0"
}

# Baca satu input. Hasil ditulis ke variabel global ASK_RESULT (bukan stdout),
# supaya aman dipakai di dalam $( ) maupun whiptail TUI.
# Args: <judul> <label> [default] [--password]
ASK_RESULT=""
ask() {
  local title="$1" label="$2" default="${3:-}" opts="${4:-}"
  ASK_RESULT=""
  if have_tui; then
    if [[ "$opts" == *"--password"* ]]; then
      ASK_RESULT="$(whiptail --title "$title" --passwordbox "$label" 10 60 "$default" 3>&1 1>&2 2>&3)" || return 1
    else
      ASK_RESULT="$(whiptail --title "$title" --inputbox "$label" 10 60 "$default" 3>&1 1>&2 2>&3)" || return 1
    fi
  else
    printf '%s: ' "$label" >&2
    IFS= read -r ASK_RESULT || true
  fi
  return 0
}

# Ya/tidak. Args: <judul> <pesan> [default yes|no]
yesno() {
  local title="$1" msg="$2" def="${3:-no}"
  if have_tui; then
    local flag=""
    [[ "$def" == "yes" ]] && flag="--defaultno"  # defaultno = fokus awal di No; balikkan
    if [[ "$def" == "yes" ]]; then
      whiptail --title "$title" --yesno "$msg" 10 60 3>&1 1>&2 2>&3
    else
      whiptail --title "$title" --defaultno --yesno "$msg" 10 60 3>&1 1>&2 2>&3
    fi
  else
    local ans
    printf '%s [%s]: ' "$msg" "$def"
    read -r ans
    ans="${ans:-$def}"
    [[ "$ans" == y || "$ans" == Y || "$ans" == yes ]]
  fi
}

# Tampilkan pesan. Args: <judul> <pesan>
info() {
  local title="$1" msg="$2"
  if have_tui; then whiptail --title "$title" --msgbox "$msg" 15 70 || true
  else echo "== $title ==="; echo "$msg"; fi
}

# -------------------------
# help per subcommand
# -------------------------
help_add_user() {
  cat <<'H'
nextcloud add user — tambah user Nextcloud

Pemakaian:
  nextcloud add user                    (dialog interaktif)
  nextcloud add user <username>
  nextcloud add user --user budi --name "Budi" --email b@x.id \
                     --password 'Rahasia123' --group admin --quota 5G

Opsi:
  --user <username>    username (huruf kecil/angka/dot/strip)
  --name <nama>        display name
  --email <email>      email (opsional)
  --password <pass>    password (min 12 karakter)
  --group <grup>       grup, mis. admin (opsional)
  --quota <kuota>      5G / 500M / unlimited (default unlimited)
  -h, --help           tampilkan bantuan ini
H
}

help_add_domain() {
  cat <<'H'
nextcloud add domain — tambah trusted domain/URL

Pemakaian:
  nextcloud add domain                  (dialog interaktif)
  nextcloud add domain cloud.gns3.lab
  nextcloud add domain --domain https://cloud.gns3.lab
  nextcloud add domain cloud.gns3.lab --set-url
  nextcloud add domain cloud.gns3.lab --set-url=https://cloud.gns3.lab

Catatan: skema http(s):// dan path dibuang otomatis; yang disimpan host[:port].
Opsi:
  --domain, --url <domain>   domain / URL yang ditambahkan
  --set-url [<url>]          sekalian set overwrite.cli.url + overwriteprotocol
                             (default: https://<domain>). Tanpa nilai = https://<domain>
  -h, --help                 tampilkan bantuan ini
H
}

# -------------------------
# add user
# -------------------------
cmd_add_user() {
  local nc_user="" nc_name="" nc_email="" nc_pass="" nc_group="" nc_quota=""
  local arg_user=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --user)     nc_user="$2"; shift 2 ;;
      --name)     nc_name="$2"; shift 2 ;;
      --email)    nc_email="$2"; shift 2 ;;
      --password) nc_pass="$2"; shift 2 ;;
      --group)    nc_group="$2"; shift 2 ;;
      --quota)    nc_quota="$2"; shift 2 ;;
      -h|--help)  help_add_user; exit 0 ;;
      -*)         die "opsi tidak dikenal: $1" ;;
      *)          [[ -z "$arg_user" ]] && arg_user="$1" || die "argumen berlebih: $1"; shift ;;
    esac
  done
  nc_user="${nc_user:-$arg_user}"

  need_stack

  # Dialog interaktif kalau belum lengkap
  if [[ -z "$nc_user" ]]; then
    ask "Tambah User" "Username (huruf kecil/angka/dot/strip):" || die "dibatalkan"
    nc_user="$ASK_RESULT"
  fi
  [[ -n "$nc_user" ]] || die "username tidak boleh kosong"
  [[ "$nc_user" =~ ^[a-z0-9._-]+$ ]] || die "username invalid: $nc_user (pakai huruf kecil/angka/dot/strip)"

  # cek sudah ada
  if occ user:info "$nc_user" >/dev/null 2>&1; then
    die "user '$nc_user' sudah ada. Pakai 'nextcloud list users' untuk melihat daftar."
  fi

  if [[ -z "$nc_name" ]]; then
    ask "Tambah User" "Nama lengkap:" "$nc_user" || die "dibatalkan"
    nc_name="$ASK_RESULT"
  fi
  if [[ -z "$nc_email" ]]; then
    ask "Tambah User" "Email (opsional, kosongkan bila tidak):" || die "dibatalkan"
    nc_email="$ASK_RESULT"
  fi
  if [[ -z "$nc_pass" ]]; then
    while :; do
      ask "Tambah User" "Password (min 12 karakter):" "" --password || die "dibatalkan"
      nc_pass="$ASK_RESULT"
      ask "Tambah User" "Ulangi password:" "" --password || die "dibatalkan"
      local c="$ASK_RESULT"
      [[ "$nc_pass" == "$c" ]] && break
      info "Tambah User" "Password tidak sama. Coba lagi." 2>/dev/null || true
      nc_pass=""
    done
  fi
  [[ ${#nc_pass} -ge 12 ]] || die "password minimal 12 karakter (password policy)"

  if [[ -z "$nc_group" ]] && have_tui; then
    nc_group="$(whiptail --title "Tambah User" --menu "Grup pengguna:" 15 60 5 \
      "" "tanpa grup (user biasa)" \
      "admin" "grup admin" 3>&1 1>&2 2>&3)" || nc_group=""
  fi
  if [[ -z "$nc_quota" ]]; then
    ask "Tambah User" "Kuota storage (contoh 5G / 500M / unlimited):" "unlimited" || true
    nc_quota="${ASK_RESULT:-unlimited}"
  fi

  # konfirmasi
  local summary
  summary="Username : $nc_user
Nama       : $nc_name
Email      : ${nc_email:-<kosong>}
Grup       : ${nc_group:-<tanpa grup>}
Kuota      : ${nc_quota:-unlimited}

Lanjut buat user ini?"
  yesno "Konfirmasi" "$summary" "yes" || { echo "Dibatalkan."; exit 0; }

  echo ">> Membuat user '$nc_user'..."
  local oc_args=("user:add" --password-from-env --display-name "$nc_name")
  [[ -n "$nc_email" ]] && oc_args+=(--email "$nc_email")
  [[ -n "$nc_group" ]] && oc_args+=(--group "$nc_group")

  # Pakai password dari env supaya tidak tampil di process list / args
  if ! podman exec -i -u "$OCC_USER" -e OC_PASS="$nc_pass" "$APP_CONTAINER" \
       php occ "${oc_args[@]}" "$nc_user" 2>&1; then
    die "gagal membuat user '$nc_user'"
  fi

  # Kuota diset terpisah (occ user:add di NC >= 35 tidak punya --quota)
  if [[ -n "$nc_quota" && "$nc_quota" != "unlimited" ]]; then
    occ user:setting "$nc_user" files quota "$nc_quota" >/dev/null 2>&1 \
      && echo ">> Kuota diset ke $nc_quota" || echo "!! Gagal set kuota (lanjut)"
  fi

  echo
  echo "SELESAI: user '$nc_user' dibuat."
  echo "  Login di: https://${NEXTCLOUD_DOMAIN:-cloud.gns3.lab}"
}

# -------------------------
# add domain
# -------------------------
cmd_add_domain() {
  local nc_domain=""
  local arg_domain=""
  local set_url="no"
  local set_url_val=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --domain)  nc_domain="$2"; shift 2 ;;
      --url)     nc_domain="$2"; shift 2 ;;
      --set-url) set_url="yes"; shift ;;
      --set-url=*) set_url="yes"; set_url_val="${1#--set-url=}"; shift ;;
      -h|--help) help_add_domain; exit 0 ;;
      -*)        die "opsi tidak dikenal: $1" ;;
      *)         [[ -z "$arg_domain" ]] && arg_domain="$1" || die "argumen berlebih: $1"; shift ;;
    esac
  done
  nc_domain="${nc_domain:-$arg_domain}"

  need_stack

  if [[ -z "$nc_domain" ]]; then
    ask "Tambah Domain Terpercaya" "Domain / URL (contoh: cloud.gns3.lab atau 192.168.100.75):" || die "dibatalkan"
    nc_domain="$ASK_RESULT"
  fi
  [[ -n "$nc_domain" ]] || die "domain tidak boleh kosong"

  # --set-url tanpa nilai eksplisit: tanya (kalau interaktif) atau pakai https://<domain>
  if [[ "$set_url" == "yes" && -z "$set_url_val" ]]; then
    local suggested="https://$nc_domain"
    suggested="${suggested#*://}"; suggested="https://${suggested%%/*}"
    if have_tui; then
      ask "Set overwrite.cli.url" "URL untuk overwrite.cli.url (dipakai Nextcloud untuk generate link):" "$suggested" || set_url_val="$suggested"
      set_url_val="${ASK_RESULT:-$suggested}"
    elif [[ -t 0 ]]; then
      ask "Set overwrite.cli.url" "URL untuk overwrite.cli.url (dipakai Nextcloud untuk generate link):" "$suggested" || set_url_val="$suggested"
      set_url_val="${ASK_RESULT:-$suggested}"
    else
      set_url_val="$suggested"
    fi
  fi
  # rapikan: buang skema & path, ambil host[:port] saja
  nc_domain="${nc_domain#http://}"
  nc_domain="${nc_domain#https://}"
  nc_domain="${nc_domain%%/*}"

  # Cek sudah ada (occ config:system:get trusted_domains mengembalikan multi-line)
  if occ config:system:get trusted_domains 2>/dev/null | grep -Fxq "$nc_domain"; then
    die "domain '$nc_domain' sudah ada di trusted_domains."
  fi

  # Cari index berikutnya
  local last
  last="$(occ config:system:get trusted_domains 2>/dev/null | wc -l | tr -d ' ')"
  # trusted_domains index dimulai 0 (localhost default) -> kalau 3 entri, index baru = 3
  local idx="$last"

  local confirm_msg="Tambah trusted domain:
  $nc_domain

(pada index $idx)"
  if [[ "$set_url" == "yes" ]]; then
    local proto="${set_url_val%%://*}"
    if [[ "$proto" != "http" && "$proto" != "https" ]]; then
      die "--set-url harus full URL (http://... atau https://...), dapat: $set_url_val"
    fi
    confirm_msg="$confirm_msg

Sekaligus set:
  overwrite.cli.url = $set_url_val
  overwriteprotocol = $proto"
  fi
  confirm_msg="$confirm_msg

Lanjut?"

  yesno "Konfirmasi" "$confirm_msg" "yes" || { echo "Dibatalkan."; exit 0; }

  occ config:system:set trusted_domains "$idx" --value="$nc_domain"
  echo "SELESAI: trusted domain '$nc_domain' ditambahkan (index $idx)."

  if [[ "$set_url" == "yes" ]]; then
    local proto="${set_url_val%%://*}"
    occ config:system:set overwrite.cli.url --value="$set_url_val"
    occ config:system:set overwriteprotocol --value="$proto"
    echo "SELESAI: overwrite.cli.url = $set_url_val"
    echo "SELESAI: overwriteprotocol = $proto"
  fi

  echo "-- Daftar sekarang:"
  occ config:system:get trusted_domains
}

# -------------------------
# list / del / status
# -------------------------
cmd_list_users() {
  need_stack
  echo "== Users =="
  occ user:list 2>/dev/null || occ user:report
}

cmd_list_domains() {
  need_stack
  echo "== Trusted domains (index: value) =="
  occ config:system:get trusted_domains
}

cmd_del_user() {
  local u="${1:-}"
  need_stack
  if [[ -z "$u" ]]; then
    ask "Hapus User" "Username yang mau dihapus:" || die "dibatalkan"
    u="$ASK_RESULT"
  fi
  [[ -n "$u" ]] || die "username kosong"
  yesno "Konfirmasi" "Hapus user '$u' beserta datanya?" "no" || { echo "Dibatalkan."; exit 0; }
  occ user:delete "$u"
  echo "SELESAI: user '$u' dihapus."
}

cmd_del_domain() {
  local d="${1:-}"
  need_stack
  local current idx
  current="$(occ config:system:get trusted_domains 2>/dev/null || true)"
  if [[ -z "$d" ]]; then
    ask "Hapus Domain" "Domain terpercaya yang mau dihapus:" || die "dibatalkan"
    d="$ASK_RESULT"
  fi
  [[ -n "$d" ]] || die "domain kosong"

  idx="$(printf '%s\n' "$current" | grep -Fxn "$d" | head -1 | cut -d: -f1)"
  [[ -n "$idx" ]] || die "domain '$d' tidak ada di trusted_domains"
  idx=$((idx-1))

  yesno "Konfirmasi" "Hapus trusted domain '$d' (index $idx)?" "no" || { echo "Dibatalkan."; exit 0; }
  occ config:system:delete trusted_domains "$idx"
  echo "SELESAI: '$d' dihapus. Sisa:"
  occ config:system:get trusted_domains
}

cmd_status() {
  need_stack
  occ status
  echo "-- trusted_domains:"
  occ config:system:get trusted_domains
}

# -------------------------
# group CRUD
# -------------------------
# Daftar nama grup saja (satu per baris).
# Output occ group:list berbentuk YAML (dengan indentasi):
#   - admin:
#       - admin
#       - budi
#   - devops:
# Nama grup = baris "- <nama>:" dengan indentasi paling dangkal (2 spasi).
groups_raw() {
  occ group:list 2>/dev/null | sed -n 's/^ *- \(.*\):$/\1/p'
}

# Anggota sebuah grup (satu per baris)
group_members() {
  occ group:list 2>/dev/null | awk -v g="$1" '
    /^ *- .*:$/ { line = $0; sub(/^ *- /, "", line); sub(/:$/, "", line); cur = line; next }
    cur == g && /^ +- / { line = $0; sub(/^ +- /, "", line); print line }
  '
}

# Tampilkan grup beserta anggota
cmd_list_groups() {
  need_stack
  echo "== Groups =="
  local g
  while IFS= read -r g; do
    [[ -n "$g" ]] || continue
    local members
    members="$(group_members "$g" | tr '\n' ' ' | sed 's/ *$//')"
    printf '  - %s%s\n' "$g" "${members:+ — $members}"
  done < <(groups_raw)
}

cmd_add_group() {
  local g=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --group|-g) g="$2"; shift 2 ;;
      -h|--help)  help_add_group; exit 0 ;;
      -*)         die "opsi tidak dikenal: $1" ;;
      *)          [[ -z "$g" ]] && g="$1" || die "argumen berlebih: $1"; shift ;;
    esac
  done

  need_stack

  if [[ -z "$g" ]]; then
    ask "Tambah Grup" "Nama grup (huruf kecil/angka/strip):" || die "dibatalkan"
    g="$ASK_RESULT"
  fi
  [[ -n "$g" ]] || die "nama grup tidak boleh kosong"
  [[ "$g" =~ ^[a-zA-Z0-9._-]+$ ]] || die "nama grup invalid: $g"

  if groups_raw | grep -Fxq "$g"; then
    die "grup '$g' sudah ada. Pakai 'nextcloud list groups' untuk melihat daftar."
  fi

  yesno "Konfirmasi" "Tambah grup:
  $g
Lanjut?" "yes" || { echo "Dibatalkan."; exit 0; }

  occ group:add "$g"
  echo "SELESAI: grup '$g' dibuat."
}

cmd_del_group() {
  local g=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --group|-g) g="$2"; shift 2 ;;
      -h|--help)  help_del_group; exit 0 ;;
      -*)         die "opsi tidak dikenal: $1" ;;
      *)          [[ -z "$g" ]] && g="$1" || die "argumen berlebih: $1"; shift ;;
    esac
  done

  need_stack

  if [[ -z "$g" ]]; then
    ask "Hapus Grup" "Nama grup yang mau dihapus:" || die "dibatalkan"
    g="$ASK_RESULT"
  fi
  [[ -n "$g" ]] || die "nama grup kosong"

  groups_raw | grep -Fxq "$g" || die "grup '$g' tidak ada"

  yesno "Konfirmasi" "Hapus grup '$g'?" "no" || { echo "Dibatalkan."; exit 0; }

  occ group:delete "$g"
  echo "SELESAI: grup '$g' dihapus."
}

# Tambah user ke grup. Args: <user> <group> (boleh via --user/--group)
cmd_group_adduser() {
  local u="" g=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --user)     u="$2"; shift 2 ;;
      --group|-g) g="$2"; shift 2 ;;
      -h|--help)  help_group_adduser; exit 0 ;;
      -*)         die "opsi tidak dikenal: $1" ;;
      *)          if [[ -z "$u" ]]; then u="$1"; elif [[ -z "$g" ]]; then g="$1"; else die "argumen berlebih: $1"; fi; shift ;;
    esac
  done

  need_stack

  if [[ -z "$u" ]]; then
    ask "Tambah User ke Grup" "Username:" || die "dibatalkan"
    u="$ASK_RESULT"
  fi
  if [[ -z "$g" ]]; then
    # pilih dari daftar grup yang ada
    local opts=()
    while IFS= read -r x; do [[ -n "$x" ]] && opts+=("$x" ""); done < <(groups_raw)
    if have_tui && [[ ${#opts[@]} -gt 0 ]]; then
      g="$(whiptail --title "Tambah User ke Grup" --menu "Pilih grup untuk '$u':" 18 60 8 \
        "${opts[@]}" 3>&1 1>&2 2>&3)" || die "dibatalkan"
    else
      ask "Tambah User ke Grup" "Nama grup:" || die "dibatalkan"
      g="$ASK_RESULT"
    fi
  fi
  [[ -n "$u" && -n "$g" ]] || die "user dan grup harus diisi"

  occ user:info "$u" >/dev/null 2>&1 || die "user '$u' tidak ada"
  groups_raw | grep -Fxq "$g" || die "grup '$g' tidak ada"

  occ group:adduser "$g" "$u"
  echo "SELESAI: '$u' ditambahkan ke grup '$g'."
}

# Hapus user dari grup
cmd_group_removeuser() {
  local u="" g=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --user)     u="$2"; shift 2 ;;
      --group|-g) g="$2"; shift 2 ;;
      -h|--help)  help_group_removeuser; exit 0 ;;
      -*)         die "opsi tidak dikenal: $1" ;;
      *)          if [[ -z "$u" ]]; then u="$1"; elif [[ -z "$g" ]]; then g="$1"; else die "argumen berlebih: $1"; fi; shift ;;
    esac
  done

  need_stack

  if [[ -z "$u" ]]; then
    ask "Hapus User dari Grup" "Username:" || die "dibatalkan"
    u="$ASK_RESULT"
  fi
  if [[ -z "$g" ]]; then
    ask "Hapus User dari Grup" "Nama grup:" || die "dibatalkan"
    g="$ASK_RESULT"
  fi
  [[ -n "$u" && -n "$g" ]] || die "user dan grup harus diisi"

  groups_raw | grep -Fxq "$g" || die "grup '$g' tidak ada"

  yesno "Konfirmasi" "Keluarkan '$u' dari grup '$g'?" "no" || { echo "Dibatalkan."; exit 0; }
  occ group:removeuser "$g" "$u"
  echo "SELESAI: '$u' dikeluarkan dari grup '$g'."
}

# -------------------------
# help per subcommand (group)
# -------------------------
help_add_group() {
  cat <<'H'
nextcloud add group — buat grup baru

Pemakaian:
  nextcloud add group                (dialog interaktif)
  nextcloud add group devops
  nextcloud add group --group devops
H
}

help_del_group() {
  cat <<'H'
nextcloud del group — hapus grup

Pemakaian:
  nextcloud del group devops
  nextcloud del group --group devops
H
}

help_group_adduser() {
  cat <<'H'
nextcloud group adduser — masukkan user ke grup

Pemakaian:
  nextcloud group adduser <username> <group>
  nextcloud group adduser --user budi --group admin
  nextcloud group adduser budi        (pilih grup lewat menu)
H
}

help_group_removeuser() {
  cat <<'H'
nextcloud group removeuser — keluarkan user dari grup

Pemakaian:
  nextcloud group removeuser <username> <group>
  nextcloud group removeuser --user budi --group admin
H
}

# -------------------------
# main
# -------------------------
main() {
  local cmd="${1:-help}"; shift || true
  case "$cmd" in
    add)
      local sub="${1:-}"; shift || true
      case "$sub" in
        -h|--help|"")       show_help; exit 0 ;;
        user|users|u)       cmd_add_user "$@" ;;
        group|groups|g)     cmd_add_group "$@" ;;
        domain|domains|url) cmd_add_domain "$@" ;;
        *) die "gunakan: nextcloud add user|group|domain" ;;
      esac ;;
    list|ls)
      local sub="${1:-users}"; shift || true
      case "$sub" in
        -h|--help)          show_help; exit 0 ;;
        user|users|u)       cmd_list_users ;;
        group|groups|g)     cmd_list_groups ;;
        domain|domains|url) cmd_list_domains ;;
        *) die "gunakan: nextcloud list users|groups|domains" ;;
      esac ;;
    del|delete|rm)
      local sub="${1:-}"; shift || true
      case "$sub" in
        -h|--help|"")       show_help; exit 0 ;;
        user|users|u)       cmd_del_user "$@" ;;
        group|groups|g)     cmd_del_group "$@" ;;
        domain|domains|url) cmd_del_domain "$@" ;;
        *) die "gunakan: nextcloud del user|group|domain" ;;
      esac ;;
    group|groups|g)
      local sub="${1:-}"; shift || true
      case "$sub" in
        -h|--help|"")        show_help; exit 0 ;;
        adduser|add-user)    cmd_group_adduser "$@" ;;
        removeuser|remove-user|rmuser) cmd_group_removeuser "$@" ;;
        list|ls)             cmd_list_groups ;;
        add)                 cmd_add_group "$@" ;;
        del|delete|rm)       cmd_del_group "$@" ;;
        *) die "gunakan: nextcloud group adduser|removeuser|list|add|del" ;;
      esac ;;
    status) cmd_status ;;
    help|-h|--help) show_help ;;
    *) show_help; exit 1 ;;
  esac
}

main "$@"
NEXTCLOUD_HELPER_EOF
sudo chmod 755 /usr/local/bin/nextcloud
hash -r 2>/dev/null || true
if command -v nextcloud >/dev/null 2>&1; then
  echo "  'nextcloud' siap dipakai. Coba: nextcloud help"
else
  echo "  PERINGATAN: /usr/local/bin/nextcloud terpasang tetapi belum ada di PATH." >&2
  echo "  Jalankan: export PATH=\"\$PATH:/usr/local/bin\"" >&2
fi

# -----------------------------------------------------------------------------
# Info root CA untuk diimpor ke HOST (browser)
# -----------------------------------------------------------------------------
CA_FILE="$CA_DIR/rootCA.pem"
echo
echo "=============================================================="
echo " SELESAI! Nextcloud HTTPS aktif."
echo
echo "  URL     : https://$DOMAIN"
echo "  Admin   : $NC_ADMIN / $NC_ADMIN_PASS"
echo "  Keamanan: password policy 12+ | 2FA wajib grup admin (TOTP)"
echo "            share link wajib password + expiry 7 hari | audit log aktif"
echo "            Fail2Ban aktif | backup harian: $RUN_HOME/nextcloud-backups"
echo "  Catatan : login admin pertama kali akan meminta setup 2FA (TOTP)."
echo "            Nonaktifkan sementara bila perlu:"
echo "            podman exec -u www-data nextcloud-podman_app_1 php occ twofactorauth:enforce --off"
echo
echo "  Sertifikat dibuat oleh root CA mkcert DI VM ini."
echo "  Agar browser di HOST memercayainya, impor root CA ini ke host:"
if [[ -f "$CA_FILE" ]]; then
  echo "    $CA_FILE"
  echo
  echo "  Contoh dari host:"
  echo "    scp $(id -un)@$VM_IP:$CA_FILE ~/nextcloud-rootCA.pem"
  echo "    # Fedora: sudo trust anchor ~/nextcloud-rootCA.pem   (atau: certutil -A -n nextcloud -t CT,C,C -i ~/nextcloud-rootCA.pem -d sql:\$HOME/.pki/nssdb)"
  echo "    # Debian/Ubuntu: sudo cp ~/nextcloud-rootCA.pem /usr/local/share/ca-certificates/nextcloud-rootCA.crt && sudo update-ca-certificates"
  echo
  echo "  Untuk browser berbasis NSS (Firefox/Chrome): mkcert -install di host,"
  echo "  atau impor manual file di atas lewat setelan sertifikat browser."
else
  echo "    (rootCA.pem tidak ditemukan di $CA_FILE; cari di ~/.local/share/mkcert)"
fi
echo
echo "  Cek cepat dari VM: curl -I https://$DOMAIN"
echo "=============================================================="
