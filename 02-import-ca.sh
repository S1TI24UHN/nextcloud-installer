#!/usr/bin/env bash
# =============================================================================
# 02-import-ca.sh
# Dijalankan DI HOST (opsional). Root CA mkcert dibuat di VM oleh
# 01-setup-server.sh; skrip ini mengambil rootCA.pem dari VM lalu memasangnya
# ke trust store host supaya browser/curl di host memercayai https://cloud.gns3.lab.
#
# Pemakaian:
#   ./02-import-ca.sh
#   VM_IP=192.168.100.75 VM_USER=ubuntu SSH_KEY=~/.ssh/lab_gns3 ./02-import-ca.sh
# =============================================================================
set -euo pipefail

VM_USER="${VM_USER:-ubuntu}"
VM_IP="${VM_IP:-192.168.100.75}"
DOMAIN="${DOMAIN:-cloud.gns3.lab}"
CA_LOCAL="${CA_LOCAL:-$HOME/nextcloud-rootCA.pem}"

SSH_OPTS=(-o StrictHostKeyChecking=accept-new)
if [[ -n "${SSH_KEY:-}" ]]; then
  SSH_OPTS+=(-i "$SSH_KEY")
fi
REMOTE="$VM_USER@$VM_IP"

echo "[1/4] Mengambil rootCA.pem dari VM ($REMOTE)..."
# Cari rootCA.pem di beberapa kandidat lokasi (tergantung user yang jalankan script server)
CA_REMOTE="$(ssh "${SSH_OPTS[@]}" "$REMOTE" '
  for p in "$HOME/.local/share/mkcert/rootCA.pem" \
           "/home/$USER/.local/share/mkcert/rootCA.pem" \
           "/root/.local/share/mkcert/rootCA.pem"; do
    if sudo test -f "$p"; then echo "$p"; exit 0; fi
  done
  exit 1
' 2>/dev/null)" || {
  echo "ERROR: rootCA.pem tidak ditemukan di VM." >&2
  echo "  Pastikan 01-setup-server.sh sudah dijalankan (langkah HTTPS)." >&2
  exit 1
}
echo "  ketemu: $CA_REMOTE"
scp "${SSH_OPTS[@]}" "$REMOTE:$CA_REMOTE" "$CA_LOCAL" >/dev/null
echo "  disimpan: $CA_LOCAL"

echo "[2/4] Memasang ke trust store host..."
if command -v dnf &>/dev/null; then
  # Fedora/RHEL: trust anchor (p11-kit)
  if sudo -n true 2>/dev/null; then
    sudo trust anchor --store "$CA_LOCAL" 2>/dev/null \
      || { sudo cp "$CA_LOCAL" /etc/pki/ca-trust/source/anchors/nextcloud-rootCA.pem && sudo update-ca-trust; }
    echo "  CA dipasang ke trust store sistem."
  else
    echo "  (sudo butuh password; jalankan manual bila perlu:)"
    echo "    sudo trust anchor --store $CA_LOCAL"
  fi
elif command -v update-ca-certificates &>/dev/null; then
  if sudo -n true 2>/dev/null; then
    sudo cp "$CA_LOCAL" /usr/local/share/ca-certificates/nextcloud-rootCA.crt
    sudo update-ca-certificates
    echo "  CA dipasang ke trust store sistem."
  else
    echo "  (sudo butuh password; jalankan manual bila perlu:)"
    echo "    sudo cp $CA_LOCAL /usr/local/share/ca-certificates/nextcloud-rootCA.crt && sudo update-ca-certificates"
  fi
else
  echo "  PERINGATAN: tidak tahu cara memasang CA di distro ini; impor manual $CA_LOCAL" >&2
fi

echo "[3/4] Memasang ke NSS DB (Firefox/Chrome) bila certutil tersedia..."
if command -v certutil &>/dev/null; then
  for db in "$HOME/.pki/nssdb" "$HOME/snap/firefox/common/.mozilla/firefox"/*/; do
    [[ -d "$db" ]] || continue
    certutil -A -n "nextcloud-mkcert" -t "C,," -i "$CA_LOCAL" -d "sql:$db" 2>/dev/null \
      && echo "  dipasang ke $db" || true
  done
else
  echo "  certutil tidak ada (lewati). Untuk browser: impor manual $CA_LOCAL"
  echo "  atau jalankan: mkcert -install  (lalu impor ulang CA VM ini)"
fi

echo "[4/4] Verifikasi..."
# Pastikan nama domain resolve ke VM dari host
if ! getent hosts "$DOMAIN" >/dev/null 2>&1; then
  echo "  $DOMAIN belum teresolusi di host."
  if [[ -w /etc/hosts ]] || sudo -n true 2>/dev/null; then
    if ! grep -qE "[[:space:]]$DOMAIN([[:space:]]|$)" /etc/hosts; then
      echo "$VM_IP  $DOMAIN" | sudo tee -a /etc/hosts >/dev/null 2>&1 \
        || echo "$VM_IP  $DOMAIN" >> /etc/hosts
      echo "  ditambahkan ke /etc/hosts: $VM_IP  $DOMAIN"
    fi
  else
    echo "  tambahkan manual: echo '$VM_IP  $DOMAIN' | sudo tee -a /etc/hosts"
  fi
fi

if curl -fsS -I --max-time 10 "https://$DOMAIN" >/dev/null 2>&1; then
  echo "OK: https://$DOMAIN terpercaya dari host."
elif curl -fsS -I --max-time 10 --resolve "$DOMAIN:443:$VM_IP" "https://$DOMAIN" >/dev/null 2>&1; then
  echo "OK: https://$DOMAIN terpercaya (via --resolve); nama belum resolve dari host."
else
  echo "PERINGATAN: curl https://$DOMAIN gagal."
  echo "  - cek nginx VM: ssh $REMOTE 'sudo nginx -t && systemctl status nginx --no-pager | head -3'"
  echo "  - CA mungkin belum terbaca: buka ulang terminal/browser"
fi

echo "SELESAI."
