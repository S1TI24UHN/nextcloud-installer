#!/usr/bin/env bash
# =============================================================================
# 02-setup-host-ssl.sh
# Dijalankan DI HOST (Fedora), remote ke VM Ubuntu via SSH/SCP.
#   - Install mkcert + nss-tools di host
#   - Generate cert untuk cloud.gns3.lab, *.gns3.lab, dan IP VM
#   - Kirim cert + vhost HTTPS ke VM, aktifkan HTTPS di Nginx VM
#   - Set overwriteprotocol/overwrite.cli.url Nextcloud ke https
# =============================================================================
set -euo pipefail

# ========================
# VARIABEL KONFIGURASI
# ========================
VM_USER="ubuntu"
VM_IP="${VM_IP:-192.168.100.75}"
DOMAIN="cloud.gns3.lab"
ZONE="gns3.lab"
PROJECT_DIR="/home/$VM_USER/nextcloud-podman"
SSL_DIR="$HOME/gns3-ssl"

# Kunci SSH opsional: SSH_KEY=~/.ssh/id_ed25519 ./02-setup-host-ssl.sh
SSH_OPTS=(-o StrictHostKeyChecking=accept-new)
if [[ -n "${SSH_KEY:-}" ]]; then
  SSH_OPTS+=(-i "$SSH_KEY")
fi
REMOTE="$VM_USER@$VM_IP"

echo "[1/5] Memastikan mkcert & nss-tools tersedia di host..."
if command -v dnf &>/dev/null; then
  sudo dnf install -y nss-tools bind-utils
elif command -v apt &>/dev/null; then
  sudo apt update && sudo apt install -y libnss3-tools dnsutils
fi
if ! command -v mkcert &>/dev/null; then
  sudo curl -fsSL "https://dl.filippo.io/mkcert/latest?for=linux/amd64" -o /usr/local/bin/mkcert
  sudo chmod +x /usr/local/bin/mkcert
fi

echo "[2/5] Instal Root CA lokal & generate sertifikat..."
mkcert -install
mkdir -p "$SSL_DIR" && cd "$SSL_DIR"
mkcert -cert-file "$DOMAIN.crt" -key-file "$DOMAIN.key" "$DOMAIN" "*.$ZONE" "$VM_IP"

echo "[3/5] Menyusun vhost HTTPS Nginx untuk VM..."
# Dikerjakan di host supaya escaping variabel nginx ($host, $uri, ...) bersih.
cat > "$SSL_DIR/$DOMAIN.conf" <<'NGINX'
server {
    listen 80;
    server_name __DOMAIN__;
    return 301 https://$host$request_uri;
}

server {
    listen 443 ssl http2;
    server_name __DOMAIN__;

    ssl_certificate     /etc/nginx/ssl/__DOMAIN__.crt;
    ssl_certificate_key /etc/nginx/ssl/__DOMAIN__.key;

    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers on;

    client_max_body_size 512M;
    add_header Strict-Transport-Security "max-age=15552000; includeSubDomains" always;

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;

        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_buffering off;
        proxy_request_buffering off;
    }
}
NGINX
sed -i "s/__DOMAIN__/$DOMAIN/g" "$SSL_DIR/$DOMAIN.conf"

echo "[4/5] Kirim sertifikat & vhost ke VM Ubuntu ($VM_IP)..."
scp "${SSH_OPTS[@]}" \
  "$SSL_DIR/$DOMAIN.crt" \
  "$SSL_DIR/$DOMAIN.key" \
  "$SSL_DIR/$DOMAIN.conf" \
  "$REMOTE:/tmp/"

echo "[5/5] Pasang SSL di Nginx VM & aktifkan HTTPS di Nextcloud..."
ssh -t "${SSH_OPTS[@]}" "$REMOTE" \
  "VM_DOMAIN='$DOMAIN' PROJECT_DIR='$PROJECT_DIR' bash -s" <<'EOF'
set -euo pipefail

sudo mkdir -p /etc/nginx/ssl
sudo mv "/tmp/$VM_DOMAIN.crt"    "/etc/nginx/ssl/$VM_DOMAIN.crt"
sudo mv "/tmp/$VM_DOMAIN.key"    "/etc/nginx/ssl/$VM_DOMAIN.key"
sudo chown root:root "/etc/nginx/ssl/$VM_DOMAIN.crt" "/etc/nginx/ssl/$VM_DOMAIN.key"
sudo chmod 600 "/etc/nginx/ssl/$VM_DOMAIN.key"

sudo mv "/tmp/$VM_DOMAIN.conf" "/etc/nginx/sites-available/$VM_DOMAIN.conf"
sudo ln -sf "/etc/nginx/sites-available/$VM_DOMAIN.conf" "/etc/nginx/sites-enabled/"
sudo rm -f /etc/nginx/sites-enabled/default

sudo nginx -t
sudo systemctl enable --now nginx
sudo systemctl restart nginx

cd "$PROJECT_DIR"
podman-compose exec -T -u www-data app php occ config:system:set overwriteprotocol --value="https"
podman-compose exec -T -u www-data app php occ config:system:set overwrite.cli.url --value="https://$VM_DOMAIN"
EOF

echo "Verifikasi dari host..."
if curl -fsS -I --max-time 10 "https://$DOMAIN" >/dev/null 2>&1; then
  echo "OK: https://$DOMAIN merespons."
else
  echo "PERINGATAN: https://$DOMAIN belum merespons dari host."
  echo "  Pastikan resolusi nama jalan: tambahkan '192.168.100.75  $DOMAIN' di /etc/hosts"
  echo "  atau arahkan DNS host ke $VM_IP."
fi

echo "SELESAI! Uji dengan: curl -I https://$DOMAIN"
