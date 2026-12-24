# Nextcloud Installer (Podman + Nginx + BIND9)

Installer Nextcloud untuk VM Ubuntu di lab GNS3. Semua service jalan di dalam VM:

```
                host (Fedora)                    VM Ubuntu 192.168.100.75
        ┌────────────────────────────┐      ┌──────────────────────────────────────┐
        │ 02-setup-host-ssl.sh       │      │ Nginx host :80 → :443                │
        │  mkcert → scp → ssh ───────┼─────▶│   └─ reverse proxy 127.0.0.1:8080    │
        └────────────────────────────┘      │ Podman compose:                      │
                                            │   web (nginx:alpine) :8080 → :80     │
                                            │   app (nextcloud:fpm) :9000          │
                                            │   db  (mariadb:10.11)                │
                                            │   redis                              │
                                            │ BIND9 :53  gns3.lab → 192.168.100.75 │
                                            │ UFW :22/53/80/443                    │
                                            └──────────────────────────────────────┘
```

| File | Dijalankan di | Fungsi |
|---|---|---|
| `01-setup-server.sh` | **di dalam VM Ubuntu** | Podman, BIND9, Nginx, stack Nextcloud, UFW, pasang CLI `nextcloud` |
| `02-setup-host-ssl.sh` | **di host** (Fedora) | `mkcert` → kirim cert ke VM → vhost HTTPS 443 → set `occ` ke https |
| `nextcloud` | di VM (`/usr/local/bin/nextcloud`) | CLI manajemen user, group, trusted domain |

---

## 1. Prasyarat

Di **host**:

- SSH key yang bisa login ke VM sebagai `ubuntu` (uji: `ssh ubuntu@192.168.100.75`)
- Untuk `02-setup-host-ssl.sh`: `mkcert` (di-install otomatis), `scp`, `ssh`, `curl`
- Kalau VM belum ada di `/etc/hosts`, tambahkan:
  ```
  192.168.100.75  cloud.gns3.lab
  ```
  (paling mudah: arahkan resolver host ke BIND9 VM, atau pakai entri hosts di atas)

Di **VM**:

- Ubuntu 24.04, user `ubuntu` punya sudo
- Akses internet (apt + pull image dari docker.io)
- Port 80/443/53 bebas dipakai

---

## 2. Menjalankan installer server (`01-setup-server.sh`)

### Cara cepat (dari host)

```bash
cd NextCloud/

# 1) kirim script + helper ke VM
scp 01-setup-server.sh nextcloud ubuntu@192.168.100.75:/tmp/

# 2) jalankan di VM (lewat ssh)
ssh ubuntu@192.168.100.75 'bash /tmp/01-setup-server.sh'
```

> Kalau `nextcloud` (helper) lupa dikirim, script tetap jalan tapi helper tidak
> terpasang. Kirim manual:
> `scp nextcloud ubuntu@192.168.100.75:/tmp/ && ssh ubuntu@192.168.100.75 'sudo install -m 755 /tmp/nextcloud /usr/local/bin/nextcloud'`

### Alternatif: jalankan dari dalam VM

```bash
scp 01-setup-server.sh nextcloud ubuntu@192.168.100.75:/tmp/
ssh ubuntu@192.168.100.75
cd /tmp
bash 01-setup-server.sh          # helper ditemukan di /tmp/nextcloud
```

### Yang dilakukan script (8 langkah)

| Langkah | Aksi |
|---|---|
| `[1/8]` | `apt install podman podman-compose bind9 bind9utils nginx ufw curl` |
| `[2/8]` | BIND9: zone `gns3.lab` (`ns1.gns3.lab`, `cloud.gns3.lab` → IP VM) + restart `named` |
| `[3/8]` | Buat `~/nextcloud-podman/{nginx.conf,compose.yaml}` |
| `[4/8]` | `podman-compose up -d` (db, redis, app, web) |
| `[5/8]` | Tunggu `db` menerima koneksi + `/var/www/html/occ` muncul |
| `[6/8]` | `occ maintenance:install` (idempoten) + set `trusted_domains` |
| `[7/8]` | Vhost Nginx host (`:80` → `127.0.0.1:8080`) + UFW |
| `[8/8]` | Pasang helper CLI ke `/usr/local/bin/nextcloud` |

Script **aman dijalankan ulang** (idempoten): kalau Nextcloud sudah terpasang,
langkah install dilewati; rule UFW yang sudah ada tidak diduplikasi.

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
  podman ps                                          # 4 container Up
  systemctl is-active nginx named ufw                # active semua
  podman exec -u www-data nextcloud-podman_app_1 php occ status | grep installed
  curl -s -o /dev/null -w "%{http_code}\n" -H "Host: cloud.gns3.lab" http://127.0.0.1/login
'
```

Hasil: `installed: true` dan `200`. Buka `http://cloud.gns3.lab` — login pakai
`admin` / `AdminKuat2026!`.

---

## 3. Mengaktifkan HTTPS (`02-setup-host-ssl.sh`)

Jalankan **dari host** (bukan dari VM):

```bash
cd NextCloud/
VM_IP=192.168.100.75 ./02-setup-host-ssl.sh
# atau pakai SSH key tertentu:
SSH_KEY=~/.ssh/lab_gns3 VM_IP=192.168.100.75 ./02-setup-host-ssl.sh
```

| Langkah | Aksi |
|---|---|
| `[1/5]` | Install `mkcert` + `nss-tools` (`dnf`, atau `apt` kalau Debian/Ubuntu) |
| `[2/5]` | `mkcert -install`, generate `cloud.gns3.lab.crt/.key` untuk `cloud.gns3.lab`, `*.gns3.lab`, dan IP VM |
| `[3/5]` | Susun vhost HTTPS (`:80` → redirect ke `:443`, TLS 1.2/1.3, HSTS, proxy ke `:8080`) |
| `[4/5]` | `scp` cert + vhost + key ke VM |
| `[5/5]` | Di VM: pasang `/etc/nginx/ssl/*`, ganti vhost, `nginx -t`, restart, set `occ` `overwriteprotocol=https` + `overwrite.cli.url=https://cloud.gns3.lab` |

Setelah itu: `curl -I https://cloud.gns3.lab`.

> Uji dari host perlu nama `cloud.gns3.lab` teresolusi. Tambahkan di
> `/etc/hosts` host: `192.168.100.75  cloud.gns3.lab`.
> Untuk browser, sertifikat `mkcert` harus dipercaya di mesin yang membuka
> (jalankan `mkcert -install` di mesin itu).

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
| `overwrite.cli.url` | **base URL** untuk generate link absolut (email notifikasi, link share, well-known) | `add domain --set-url` atau `02-setup-host-ssl.sh` |
| `overwriteprotocol` | skema yang dipakai di link (`http` / `https`) | `add domain --set-url` atau `02-setup-host-ssl.sh` |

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
| `curl https://...` gagal walau nginx jalan | cert belum dipercaya → `mkcert -install` di mesin yang mengakses |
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
| `DB_PASS` / `DB_ROOT_PASS` | lihat script | ganti sebelum dipakai di luar lab |
| `NC_ADMIN` / `NC_ADMIN_PASS` | `admin` / `AdminKuat2026!` | akun admin Nextcloud |
| `VM_USER` | `ubuntu` | dipakai `02-setup-host-ssl.sh` |

Helper `nextcloud` membaca env berikut:

| Env | Default | Fungsi |
|---|---|---|
| `NEXTCLOUD_DIR` | `~/nextcloud-podman` | lokasi `compose.yaml` |
| `NEXTCLOUD_APP_CONTAINER` | `nextcloud-podman_app_1` | nama container app |
| `NEXTCLOUD_DOMAIN` | `cloud.gns3.lab` | domain yang ditampilkan di pesan selesai |

> Ganti semua password default sebelum dipakai di luar lingkungan lab.
