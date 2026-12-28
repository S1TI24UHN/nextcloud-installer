# Nextcloud Installer (Podman + Nginx + BIND9)

Installer Nextcloud untuk VM Ubuntu di lab GNS3. **Satu script menjalankan semuanya
di VM, termasuk HTTPS** (mkcert dibuat di VM). Host cuma perlu impor root CA-nya.

```
                host (Fedora)                    VM Ubuntu 192.168.100.75
        ┌────────────────────────────┐      ┌──────────────────────────────────────┐
        │ 02-import-ca.sh (opsional) │      │ Nginx host :80 → :443 (mkcert)       │
        │  ambil rootCA.pem ◀────────┼──────┤   └─ reverse proxy 127.0.0.1:8080    │
        │  impor ke trust store host │      │ Podman compose:                      │
        └────────────────────────────┘      │   web (nginx:alpine) :8080 → :80     │
                                            │   app (nextcloud:fpm) :9000          │
                                            │   db  (mariadb:10.11)                │
                                            │   redis                              │
                                            │ BIND9 :53  gns3.lab → 192.168.100.75 │
                                            │ UFW :22/53/80/443                    │
                                            └──────────────────────────────────────┘
```

| File | Dijalankan di | Fungsi |
|---|---|---|
| `nc-installer` | VM/host (folder yang sama dengan `01-setup-server.sh`) | Pembungkus: menu interaktif, `install`, `status`, `nextcloud ...` |
| `01-setup-server.sh` | **di dalam VM Ubuntu** | Podman, BIND9, Nginx HTTP, stack Nextcloud, UFW, **HTTPS via mkcert**, CLI `nextcloud` |
| `02-import-ca.sh` | **di host** (opsional) | Ambil `rootCA.pem` dari VM → impor ke trust store host |
| `nextcloud` | sumber helper (disematkan ke `01-setup-server.sh`) | CLI manajemen user, group, trusted domain — terpasang di VM sebagai `/usr/local/bin/nextcloud` |

---

## 1. Prasyarat

Di **host**:

- SSH key yang bisa login ke VM sebagai `ubuntu` (uji: `ssh ubuntu@192.168.100.75`)
- `ssh`, `scp`, `curl` (untuk SSH ke VM dan verifikasi)
- Untuk mengimpor CA ke trust store sistem: `sudo` (atau jalankan perintahnya manual)
- Kalau VM belum ada di `/etc/hosts`, tambahkan:
  ```
  192.168.100.75  cloud.gns3.lab
  ```
  (`02-import-ca.sh` menambahkan ini otomatis bila belum ada)

Di **VM**:

- Ubuntu 24.04, user `ubuntu` punya sudo
- Akses internet (apt + pull image dari docker.io)
- Port 80/443/53 bebas dipakai

---

## 2. Menjalankan installer server (`01-setup-server.sh`)

### Cara cepat (dari host)

```bash
cd NextCloud/

# 1) kirim script installer + nc-installer ke VM (helper `nextcloud` sudah disematkan)
scp 01-setup-server.sh nc-installer ubuntu@192.168.100.75:/tmp/

# 2a) jalankan lewat nc-installer (tanpa argumen = menu, atau langsung install)
ssh ubuntu@192.168.100.75 'bash /tmp/nc-installer install'
ssh ubuntu@192.168.100.75 'bash /tmp/nc-installer'          # menu interaktif

# 2b) atau jalankan langsung 01-setup-server.sh
ssh ubuntu@192.168.100.75 'bash /tmp/01-setup-server.sh'
```

Setelah script selesai, helper CLI langsung tersedia di VM: login ke VM lalu
jalankan `nextcloud help` (terpasang di `/usr/local/bin/nextcloud`).

### Alternatif: jalankan dari dalam VM

```bash
scp 01-setup-server.sh ubuntu@192.168.100.75:/tmp/
ssh ubuntu@192.168.100.75
cd /tmp
bash 01-setup-server.sh
```

### Yang dilakukan script (11 langkah)

| Langkah | Aksi |
|---|---|
| `[1/11]` | `apt install podman podman-compose bind9 bind9utils nginx ufw curl libnss3-tools fail2ban` + unduh `mkcert` |
| `[2/11]` | BIND9: zone `gns3.lab` (apex + `ns1` + `cloud` → IP VM), restart `named`, arahkan `systemd-resolved` untuk `~gns3.lab` ke `127.0.0.1`, lalu verifikasi resolusi `gns3.lab`/`cloud.gns3.lab` |
| `[3/11]` | Buat `~/nextcloud-podman/{nginx.conf,compose.yaml}` (db, redis, app, web, cron) |
| `[4/11]` | `podman-compose up -d` |
| `[5/11]` | Tunggu `db` menerima koneksi + `/var/www/html/occ` muncul |
| `[6/11]` | `occ maintenance:install` (idempoten) + set `trusted_domains` |
| `[7/11]` | **Hardening**: password policy 12+, 2FA admin (TOTP), share link wajib password + expiry 7 hari, audit log, brute-force, APCu/Redis, cron background jobs, `chmod 640 config.php` |
| `[8/11]` | Vhost Nginx host HTTP (`:80` → `127.0.0.1:8080`) + UFW |
| `[9/11]` | **HTTPS**: `mkcert -install` di VM → cert `cloud.gns3.lab` + `*.gns3.lab` + IP → vhost 443 + redirect 80→443 + header keamanan → `occ` `overwriteprotocol=https`, `overwrite.cli.url=https://<domain>` |
| `[10/11]` | **Fail2Ban** (jail Nextcloud + sshd) + script `/usr/local/bin/nextcloud-backup` + cron backup harian 02:00 + uji backup pertama |
| `[11/11]` | Pasang helper CLI `nextcloud` (disematkan di dalam script) ke `/usr/local/bin/nextcloud`, lalu cetak info root CA untuk diimpor ke host |

Ketentuan keamanan yang diterapkan script:

- Password policy Nextcloud: minimal 12 karakter + wajib huruf besar/kecil, angka, simbol + cek password bocor (HaveIBeenPwned).
- 2FA TOTP wajib untuk grup `admin` (login admin pertama kali akan meminta setup authenticator).
- Public link sharing: wajib password dan kedaluwarsa otomatis 7 hari.
- `admin_audit` aktif (log aktivitas kritis), brute-force protection aktif, log level 2.
- Fail2Ban memantau `data/nextcloud.log` (5x login gagal dalam 5 menit → ban 1 jam).
- Hardening `config.php` (640, milik `www-data`), memcache APCu + Redis, header keamanan (HSTS, nosniff, X-Frame-Options, Referrer-Policy).
- Backup harian 3-2-1 lokal ke `~/nextcloud-backups/` (DB dump, `config/`, `data/`, `apps/`, daftar app) dengan maintenance mode otomatis; **salin ke lokasi off-site secara manual** untuk melengkapi 3-2-1.

Script **aman dijalankan ulang** (idempoten): kalau Nextcloud sudah terpasang,
langkah install dilewati; rule UFW yang sudah ada tidak diduplikasi; vhost + cert
digenerate ulang.

### Override konfigurasi lewat environment

```bash
# IP VM dideteksi otomatis; override bila perlu
VM_IP=192.168.100.75 bash 01-setup-server.sh
```

Variabel lain bisa diubah dengan mengedit bagian `VARIABEL KONFIGURASI` di awal
script (lihat tabel [Konfigurasi default](#6-konfigurasi-default)).

### Cek berhasil

```bash
ssh ubuntu@192.168.100.75 '
  podman ps                                          # 5 container Up
  systemctl is-active nginx named ufw                # active semua
  podman exec -u www-data nextcloud-podman_app_1 php occ status | grep installed
  curl -s -o /dev/null -w "%{http_code} -> %{redirect_url}\n" -H "Host: cloud.gns3.lab" http://127.0.0.1/
  curl -s -o /dev/null -w "%{http_code}\n" --cacert ~/.local/share/mkcert/rootCA.pem \
    --resolve cloud.gns3.lab:443:127.0.0.1 https://cloud.gns3.lab/login
'
```

Hasil: `installed: true`, `301 -> https://cloud.gns3.lab/`, dan `200`.
Buka `https://cloud.gns3.lab` — login `admin` / `AdminKuat2026!`.

---

## 3. Impor root CA ke host (`02-import-ca.sh`, opsional)

Sertifikat HTTPS dibuat oleh **root CA mkcert yang hidup di VM**. Supaya browser
dan `curl` di host memercayainya, root CA itu perlu diimpor sekali ke host:

```bash
cd NextCloud/
./02-import-ca.sh
```

`VM_IP` dideteksi otomatis dari DNS (`cloud.gns3.lab` / `gns3.lab`), lalu alias SSH
yang cocok di `~/.ssh/config` ikut dipakai otomatis. Override manual bila perlu:

```bash
VM_IP=192.168.100.188 SSH_HOST=ubuntu ./02-import-ca.sh
SSH_KEY=~/.ssh/lab_gns3 VM_IP=192.168.100.188 ./02-import-ca.sh
```

| Langkah | Aksi |
|---|---|
| `[1/4]` | Cari `rootCA.pem` di VM (`~/.local/share/mkcert/`, `/root/...`) → `scp` ke `~/nextcloud-rootCA.pem` |
| `[2/4]` | Pasang ke trust store sistem host (`trust anchor` di Fedora, `update-ca-certificates` di Debian) — kalau `sudo` butuh password, perintah manualnya dicetak |
| `[3/4]` | Pasang ke NSS DB browser (`certutil`) bila ada |
| `[4/4]` | Tambah `/etc/hosts` bila `cloud.gns3.lab` belum resolve, lalu `curl -I https://cloud.gns3.lab` |

Kalau tidak mau pakai skrip, cukup satu langkah manual dari host:

```bash
scp ubuntu@192.168.100.75:/home/ubuntu/.local/share/mkcert/rootCA.pem ~/nextcloud-rootCA.pem
sudo trust anchor --store ~/nextcloud-rootCA.pem        # Fedora
# atau: sudo cp ~/nextcloud-rootCA.pem /usr/local/share/ca-certificates/nextcloud-rootCA.crt && sudo update-ca-certificates
```

> Browser berbasis NSS (Firefox/Chrome) juga bisa: impor file
> `~/nextcloud-rootCA.pem` lewat Settings → Certificates, atau jalankan
> `mkcert -install` di host lalu impor CA VM ini.
> Tanpa impor CA, HTTPS tetap jalan tapi browser menampilkan peringatan sertifikat.

---

## 4. Memakai CLI `nextcloud` (di dalam VM)

Helper ini dipasang otomatis ke `/usr/local/bin/nextcloud` oleh
`01-setup-server.sh`. Semua perintahnya berjalan di VM dan memanggil
`podman exec … app php occ`.

```bash
ssh ubuntu@192.168.100.75
nextcloud help
```

### Ringkasan perintah

| Perintah | Interaktif | Flag |
|---|---|---|
| `nextcloud add user` | dialog: username → nama → email → password (2×) → grup → kuota → konfirmasi | `--user --name --email --password --group --quota` |
| `nextcloud add group` | dialog nama grup → konfirmasi | `--group <nama>` |
| `nextcloud add domain` | dialog domain → konfirmasi | `--domain/--url <domain>`, `--set-url[=url]` |
| `nextcloud list users` | — | alias `list u` |
| `nextcloud list groups` | — | menampilkan grup + anggotanya (`admin — admin`) |
| `nextcloud list domains` | — | alias `list domains` |
| `nextcloud del user` | konfirmasi (default **no**) | `<username>` |
| `nextcloud del group` | konfirmasi (default **no**) | `<nama>` |
| `nextcloud del domain` | konfirmasi (default **no**) | `<domain>` |
| `nextcloud group adduser` | pilih user, grup (menu whiptail) | `nextcloud group adduser <user> <grup>` |
| `nextcloud group removeuser` | dialog user, grup | `nextcloud group removeuser <user> <grup>` |
| `nextcloud status` | — | `occ status` + trusted_domains |
| `nextcloud help` | — | help global; `-h` di tiap subcommand untuk help detail |

### Contoh: tambah user (interaktif)

```console
$ nextcloud add user
 Username (huruf kecil/angka/dot/strip): budi
 Nama lengkap: Budi Santoso
 Email (opsional, kosongkan bila tidak): budi@gns3.lab
 Password (min 8 karakter): ********
 Ulangi password: ********
 Kuota storage (contoh 5G / 500M / unlimited): 5G
 [konfirmasi ringkasan] Lanjut? [yes]: y

 >> Membuat user 'budi'...
 The account "budi" was created successfully
 Display name set to "Budi Santoso"
 >> Kuota diset ke 5G
 SELESAI: user 'budi' dibuat.
```

Validasi yang berlaku: username `[a-z0-9._-]+`, password min 8 karakter,
password harus sama saat diulang, user duplikat ditolak.

### Contoh: tambah user non-interaktif (untuk scripting)

```bash
nextcloud add user --user andi --name "Andi" --email andi@gns3.lab \
  --password 'Rahasia123' --group admin --quota 2G
```

Password dikirim lewat env (`OC_PASS` + `--password-from-env`), jadi tidak
muncul di daftar proses.

### Contoh: grup

```bash
nextcloud add group devops                 # buat grup
nextcloud group adduser andi devops        # masukkan andi ke devops
nextcloud list groups                      # "devops — andi"
nextcloud group removeuser andi devops     # keluarkan andi
nextcloud del group devops                 # hapus grup (konfirmasi)
```

### Contoh: trusted domain

```bash
nextcloud add domain drive.gns3.lab        # tambah trusted domain
nextcloud list domains
nextcloud del domain drive.gns3.lab
```

`add domain` otomatis membuang skema dan path: menulis
`https://drive.gns3.lab/apps` tetap tersimpan sebagai `drive.gns3.lab`.

### `add domain --set-url`

Ada tiga kunci konfigurasi yang sering dikira sama — bedanya:

| Kunci | Gunanya | Diatur oleh |
|---|---|---|
| `trusted_domains` | daftar host yang **boleh mengakses** Nextcloud (mencegah error "Access through untrusted domain") | `nextcloud add domain` |
| `overwrite.cli.url` | **base URL** untuk generate link absolut (email notifikasi, link share, well-known) | `add domain --set-url` atau langkah `[8/9]` di `01-setup-server.sh` |
| `overwriteprotocol` | skema yang dipakai di link (`http` / `https`) | `add domain --set-url` atau langkah `[8/9]` di `01-setup-server.sh` |

```bash
nextcloud add domain cloud.gns3.lab --set-url
# → trusted_domains ditambah, lalu
#   overwrite.cli.url   = https://cloud.gns3.lab
#   overwriteprotocol   = https

nextcloud add domain cloud.gns3.lab --set-url=https://cloud.gns3.lab   # URL eksplisit
```

Catatan:

- `--set-url` tanpa nilai → default `https://<domain>`; di mode TTY URL default
  ditawarkan dan bisa diedit.
- `--set-url=<url>` wajib diawali `http://` atau `https://`. Validasi jalan
  **sebelum** domain ditulis, jadi kalau URL salah tidak ada perubahan tersimpan.
- Kalau domain sudah ada di `trusted_domains`, perintah berhenti dengan error
  (tidak menambah duplikat, tidak mengubah URL).

### Perilaku dialog

- Ada TTY → pakai `whiptail` (kotak dialog bergaris).
- Tidak ada TTY (mis. lewat `ssh host 'cmd'`) → fallback prompt teks biasa;
  semua jawaban bisa dikirim lewat stdin (`printf "budi\n..." | nextcloud add user`).
- Konfirmasi destruktif (`del`) default **no**.

---

## 5. Troubleshooting

| Gejala | Penyebab / perbaikan |
|---|---|
| `ERROR: container nextcloud-podman_app_1 tidak ada` | stack belum jalan → `cd ~/nextcloud-podman && podman-compose up -d` |
| `ERROR: compose.yaml tidak ada di ...` | jalankan CLI dari user yang punya `~/nextcloud-podman`, atau set `NEXTCLOUD_DIR=/path` |
| `occ` fatal `lib/versioncheck.php: No such file` | volume Nextcloud belum diisi entrypoint; script sudah menunggu `occ` ada — tunggu beberapa detik lalu ulang |
| `Access through untrusted domain` di browser | host yang dipakai belum ada → `nextcloud add domain <host>` |
| Link di email/share masih `http://localhost` | `overwrite.cli.url` belum di-set → `nextcloud add domain <domain> --set-url` |
| `apt` gagal: `Could not get lock /var/lib/dpkg/lock-frontend` | ada `unattended-upgrade` jalan → tunggu: `while sudo fuser /var/lib/dpkg/lock-frontend; do sleep 5; done` |
| DNS `cloud.gns3.lab` tidak resolve dari host | tambah `/etc/hosts`, atau arahkan resolver ke `192.168.100.75` |
| `curl https://...` gagal: `unable to get local issuer certificate` | root CA VM belum diimpor ke host → jalankan `02-import-ca.sh`, atau `curl --cacert ~/nextcloud-rootCA.pem ...` |
| VM GNS3 tiba-tiba tidak bisa di-ssh | cek disk host (`df -h /home`): QEMU bisa `paused (io-error)` kalau disk penuh |

Perintah diagnosa singkat di VM:

```bash
podman ps -a                       # status container
podman logs nextcloud-podman_app_1 # log app
sudo tail -f /var/log/nginx/error.log
podman exec -u www-data nextcloud-podman_app_1 php occ status
podman exec -u www-data nextcloud-podman_app_1 php occ config:system:get trusted_domains
```

---

## 6. Konfigurasi default

| Variabel | Nilai | Catatan |
|---|---|---|
| `DOMAIN` | `cloud.gns3.lab` | host yang dipakai vhost + cert |
| `ZONE` | `gns3.lab` | zone BIND9 (`ns1`, `cloud`) |
| `VM_IP` | dideteksi otomatis | override: `VM_IP=... bash 01-setup-server.sh` |
| `PROJECT_DIR` | `~/nextcloud-podman` | lokasi `compose.yaml` + `nginx.conf` |
| `DB_NAME` / `DB_USER` | `nextcloud` / `ncuser` | database MariaDB |
| `DB_PASS` / `DB_ROOT_PASS` | lihat script | bisa dioverride lewat env; ganti sebelum dipakai di luar lab |
| `NC_ADMIN` / `NC_ADMIN_PASS` | `admin` / `AdminKuat2026!` | bisa dioverride lewat env |
| Backup | `~/nextcloud-backups/` | cron harian 02:00 (`/etc/cron.d/nextcloud-backup`), retensi 14 hari |
| `VM_USER` | `ubuntu` | dipakai `02-import-ca.sh` |

Helper `nextcloud` membaca env berikut:

| Env | Default | Fungsi |
|---|---|---|
| `NEXTCLOUD_DIR` | `~/nextcloud-podman` | lokasi `compose.yaml` |
| `NEXTCLOUD_APP_CONTAINER` | `nextcloud-podman_app_1` | nama container app |
| `NEXTCLOUD_DOMAIN` | `cloud.gns3.lab` | domain yang ditampilkan di pesan selesai |

> Ganti semua password default sebelum dipakai di luar lingkungan lab.
