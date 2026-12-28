#!/usr/bin/env bash
# =============================================================================
# 02-import-ca.sh
# Dijalankan DI HOST (opsional). Root CA mkcert dibuat di VM oleh
# 01-setup-server.sh; skrip ini mengambil rootCA.pem dari VM lalu memasangnya
# ke trust store host supaya browser/curl di host memercayai https://cloud.gns3.lab.
#
# Pemakaian:
#   ./02-import-ca.sh                        # VM_IP otomatis dari DNS cloud.gns3.lab / gns3.lab
#   VM_IP=192.168.100.188 VM_USER=ubuntu SSH_KEY=~/.ssh/lab_gns3 ./02-import-ca.sh
#   SSH_HOST=ubuntu ./02-import-ca.sh        # pakai alias Host di ~/.ssh/config
# =============================================================================
set -euo pipefail

VM_USER="${VM_USER:-ubuntu}"
DOMAIN="${DOMAIN:-cloud.gns3.lab}"
CA_LOCAL="${CA_LOCAL:-$HOME/nextcloud-rootCA.pem}"

# VM_IP otomatis: pakai env VM_IP bila ada, kalau tidak resolve dari DNS
# ($DOMAIN lalu apex zona, mis. gns3.lab); fallback terakhir: alias SSH (~/.ssh/config).
if [[ -z "${VM_IP:-}" ]]; then
  ZONE_APEX="$DOMAIN"
  [[ "$DOMAIN" == *.*.* ]] && ZONE_APEX="${DOMAIN#*.}"
  for name in "$DOMAIN" "$ZONE_APEX"; do
    resolved="$(getent ahostsv4 "$name" 2>/dev/null | awk 'NR==1{print $1}')"
    if [[ -n "$resolved" ]]; then
      VM_IP="$resolved"
      echo "VM_IP terdeteksi dari DNS ($name): $VM_IP"
      break
    fi
  done
fi

SSH_OPTS=(-o StrictHostKeyChecking=accept-new)
if [[ -n "${SSH_KEY:-}" ]]; then
  SSH_OPTS+=(-i "$SSH_KEY")
fi

# Cari alias Host di ~/.ssh/config yang HostName/User-nya cocok dengan VM,
# supaya IdentityFile/IdentitiesOnly dari config ikut terpakai (tanpa password).
find_ssh_alias() {
  local cfg="${SSH_CONFIG:-$HOME/.ssh/config}"
  [[ -r "$cfg" ]] || return 0
  awk -v ip="$VM_IP" -v user="$VM_USER" '
    function flush() {
      if (alias != "" && hn == ip && (usr == "" || usr == user)) { print alias; found=1 }
    }
    {
      line=$0
      sub(/^[[:space:]]+/, "", line)
      if (line == "" || line ~ /^#/) next
      split(line, kv, /[[:space:]]+/)
      key=tolower(kv[1]); val=kv[2]
      if (key == "host") {
        if (!done) flush()
        done=0; seen_host=1
        alias=""
        for (i=2; i<=length(kv); i++) if (kv[i] !~ /[*?!]/) { alias=kv[i]; break }
        hn=""; usr=""
      } else if (seen_host && key == "hostname") {
        hn=val
      } else if (seen_host && key == "user") {
        usr=val
      }
      if (found) exit
    }
    END { if (!found && !done) flush() }
  ' "$cfg" | head -n1
}

if [[ -n "${SSH_HOST:-}" ]]; then
  REMOTE="$SSH_HOST"
  if [[ -z "${VM_IP:-}" ]]; then
    VM_IP="$(ssh -G "$SSH_HOST" 2>/dev/null | awk 'tolower($1)=="hostname"{print $2; exit}')"
    [[ -n "$VM_IP" ]] && echo "VM_IP terdeteksi dari ~/.ssh/config ($SSH_HOST): $VM_IP"
  fi
else
  if [[ -n "${VM_IP:-}" ]]; then
    SSH_ALIAS="$(find_ssh_alias || true)"
  else
    SSH_ALIAS=""
  fi
  if [[ -n "$SSH_ALIAS" ]]; then
    REMOTE="$SSH_ALIAS"
    echo "Menggunakan alias SSH dari ~/.ssh/config: $REMOTE"
  elif [[ -n "${VM_IP:-}" ]]; then
    REMOTE="$VM_USER@$VM_IP"
  else
    echo "ERROR: VM_IP tidak dapat ditentukan otomatis." >&2
    echo "  Resolve '$DOMAIN' / 'gns3.lab' gagal; set manual: VM_IP=<ip> ./02-import-ca.sh" >&2
    echo "  atau pakai alias SSH: SSH_HOST=ubuntu ./02-import-ca.sh" >&2
    exit 1
  fi
fi

if [[ -z "${VM_IP:-}" ]]; then
  echo "ERROR: VM_IP kosong. Set manual: VM_IP=<ip> ./02-import-ca.sh" >&2
  exit 1
fi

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
# sudo boleh minta password kalau ada TTY; mode non-interaktif tetap print perintah manual.
sudo_ok() { sudo -n true 2>/dev/null || [[ -t 0 ]]; }
if command -v dnf &>/dev/null; then
  # Fedora/RHEL: trust anchor (p11-kit)
  if sudo_ok; then
    sudo trust anchor --store "$CA_LOCAL" 2>/dev/null \
      || { sudo cp "$CA_LOCAL" /etc/pki/ca-trust/source/anchors/nextcloud-rootCA.pem && sudo update-ca-trust; }
    echo "  CA dipasang ke trust store sistem."
  else
    echo "  (sudo butuh password; jalankan manual bila perlu:)"
    echo "    sudo trust anchor --store $CA_LOCAL"
  fi
elif command -v update-ca-certificates &>/dev/null; then
  if sudo_ok; then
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
  # Chrome/Chromium + Firefox native, snap, dan Flatpak (org.mozilla.firefox)
  for db in "$HOME/.pki/nssdb" \
            "$HOME/.mozilla/firefox"/*/ \
            "$HOME/snap/firefox/common/.mozilla/firefox"/*/ \
            "$HOME/.var/app/org.mozilla.firefox/.mozilla/firefox"/*/ \
            "$HOME/.var/app/org.mozilla.firefox/config/mozilla/firefox"/*/; do
    db="${db%/}"
    [[ -d "$db" && -f "$db/cert9.db" ]] || continue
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
  if [[ -w /etc/hosts ]] || sudo_ok; then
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
