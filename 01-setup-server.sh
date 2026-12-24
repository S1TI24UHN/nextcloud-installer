#!/usr/bin/env bash
# =============================================================================
# 01-setup-server.sh
# Dijalankan DI DALAM VM UBUNTU (server Nextcloud). Satu script untuk semuanya:
#   - Install Podman, BIND9, Nginx, UFW, mkcert
#   - DNS lokal: cloud.gns3.lab -> IP VM
#   - Stack Nextcloud via podman-compose (mariadb + redis + app + web:8080)
#   - Nginx reverse proxy HTTP (port 80) -> 127.0.0.1:8080
#   - HTTPS: mkcert di VM -> cert cloud.gns3.lab + *.gns3.lab + IP VM
#            vhost 443 + redirect 80->443, occ overwriteprotocol=https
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

DB_NAME="nextcloud"
DB_USER="ncuser"
DB_PASS="PasswordKuatAnda123!"
DB_ROOT_PASS="RootPassKuat2026!"
NC_ADMIN="admin"
NC_ADMIN_PASS="AdminKuat2026!"

# IP VM diambil dari interface default (bukan hardcode), bisa dioverride via env.
if [[ -z "${VM_IP:-}" ]]; then
  VM_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
fi
if [[ -z "${VM_IP:-}" ]]; then
  echo "ERROR: gagal menentukan IP VM. Set manual: VM_IP=192.168.x.x ./01-setup-server.sh" >&2
  exit 1
fi
echo "Menggunakan VM_IP=$VM_IP"

echo "[1/9] Update & install dependencies (Podman, BIND9, Nginx, UFW, mkcert)..."
sudo apt update && sudo apt install -y \
  podman podman-compose bind9 bind9utils nginx ufw curl libnss3-tools
if ! command -v mkcert &>/dev/null; then
  sudo curl -fsSL "https://dl.filippo.io/mkcert/latest?for=linux/amd64" -o /usr/local/bin/mkcert
  sudo chmod +x /usr/local/bin/mkcert
fi

echo "[2/9] Konfigurasi BIND9 DNS lokal ($ZONE -> $VM_IP)..."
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
ns1     IN      A       $VM_IP
cloud   IN      A       $VM_IP
EOF

# Paksa BIND hanya IPv4 (hindari error bind IPv6 di GNS3)
sudo sed -i 's/OPTIONS="-u bind"/OPTIONS="-u bind -4"/g' /etc/default/named
sudo named-checkconf
sudo named-checkzone "$ZONE" "/etc/bind/db.$ZONE"
sudo systemctl enable --now named
sudo systemctl restart named

echo "[3/9] Menyiapkan direktori & file Podman Compose..."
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
      - "8080:80"
    depends_on:
      - app
    volumes:
      - nextcloud_data:/var/www/html:ro
      - ./nginx.conf:/etc/nginx/conf.d/default.conf:ro

volumes:
  db_data:
  nextcloud_data:
EOF

echo "[4/9] Menjalankan stack Podman..."
podman-compose up -d

echo "[5/9] Menunggu container db & app siap..."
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

echo "[6/9] Inisialisasi Nextcloud (occ)..."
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

podman-compose exec -T -u www-data app php occ config:system:set trusted_domains 1 --value="$VM_IP"
podman-compose exec -T -u www-data app php occ config:system:set trusted_domains 2 --value="$DOMAIN"

echo "[7/9] Konfigurasi Nginx reverse proxy (HTTP port 80) & Firewall UFW..."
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
echo "[8/9] Mengaktifkan HTTPS (mkcert di VM) untuk $DOMAIN..."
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
podman-compose exec -T -u www-data app php occ config:system:set overwriteprotocol --value="https"
podman-compose exec -T -u www-data app php occ config:system:set overwrite.cli.url --value="https://$DOMAIN"

# -----------------------------------------------------------------------------
# Helper CLI "nextcloud" (add user / add domain / list / del / status)
# -----------------------------------------------------------------------------
echo "[9/9] Memasang helper CLI 'nextcloud' di /usr/local/bin..."
HELPER_SRC="$(dirname "$0")/nextcloud"
if [[ -f "$HELPER_SRC" ]]; then
  sudo install -m 755 "$HELPER_SRC" /usr/local/bin/nextcloud
else
  echo "  PERINGATAN: file helper 'nextcloud' tidak ditemukan di sebelah script." >&2
  echo "  Copy manual: scp nextcloud ubuntu@<ip>:/tmp/ && sudo install -m 755 /tmp/nextcloud /usr/local/bin/nextcloud" >&2
fi
command -v nextcloud >/dev/null && echo "  'nextcloud help' tersedia untuk: add user, add group, add domain, list, del, status"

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
