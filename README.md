# Nextcloud Installer (Podman + Nginx + BIND9)

Installer Nextcloud di VM Ubuntu (lab GNS3) memakai Podman Compose, Nginx reverse
proxy, dan BIND9 untuk DNS lokal. HTTPS diaktifkan dari host lewat `mkcert`.

## Isi

| File | Dijalankan di | Fungsi |
|---|---|---|
| `01-setup-server.sh` | VM Ubuntu (server) | Podman, BIND9 (`gns3.lab`), Nginx, stack Nextcloud, UFW, helper `nextcloud` |
| `02-setup-host-ssl.sh` | host (Fedora) | `mkcert` → kirim cert ke VM → vhost HTTPS 443 → `occ` https |
| `nextcloud` | VM (terpasang di `/usr/local/bin/nextcloud`) | CLI tambah/hapus user & trusted domain |

## Prasyarat

- VM Ubuntu 24.04 (lab GNS3) dengan akses SSH user `ubuntu`
- Host punya SSH key ke VM (`ssh ubuntu@<VM_IP>`)

## Langkah

```bash
# 1. Di VM: jalankan script server
scp 01-setup-server.sh nextcloud ubuntu@192.168.100.75:/tmp/
ssh ubuntu@192.168.100.75
bash /tmp/01-setup-server.sh

# 2. Dari host: aktifkan HTTPS
VM_IP=192.168.100.75 ./02-setup-host-ssl.sh
```

Setelah selesai:

- URL: `http://cloud.gns3.lab` (atau `https://cloud.gns3.lab` setelah langkah 2)
- Admin: `admin` / `AdminKuat2026!` (ubah di bagian konfigurasi script)

## CLI `nextcloud`

```bash
nextcloud add user            # dialog interaktif: username, nama, email, password, grup, kuota
nextcloud add group           # dialog tambah grup
nextcloud add domain          # dialog tambah trusted domain/URL
nextcloud list users
nextcloud list groups         # daftar grup + anggota
nextcloud list domains
nextcloud del user <username>
nextcloud del group <nama>
nextcloud del domain <domain>
nextcloud group adduser <user> <grup>
nextcloud group removeuser <user> <grup>
nextcloud status
nextcloud help
```

Non-interaktif lewat flag:

```bash
nextcloud add user --user andi --name "Andi" --email andi@gns3.lab \
  --password 'Rahasia123' --group admin --quota 2G
nextcloud add group devops
nextcloud group adduser andi devops
nextcloud add domain https://drive.gns3.lab
nextcloud add domain cloud.gns3.lab --set-url              # + overwrite.cli.url & overwriteprotocol
nextcloud add domain cloud.gns3.lab --set-url=https://cloud.gns3.lab
```

### `add domain --set-url`

`trusted_domains` dan `overwrite.cli.url` beda hal:

| Kunci | Gunanya |
|---|---|
| `trusted_domains` | daftar host yang boleh mengakses Nextcloud (cegah "untrusted domain") |
| `overwrite.cli.url` | base URL untuk generate link absolut (email, share, well-known) |
| `overwriteprotocol` | skema yang dipakai di link (`http`/`https`) |

`--set-url` mengisi `overwrite.cli.url = https://<domain>` **dan** `overwriteprotocol = https`
sekaligus. Tanpa nilai → default `https://<domain>`; dengan nilai → URL harus diawali
`http://` atau `https://` (divalidasi sebelum ada perubahan ditulis).

## Konfigurasi default

| Variabel | Nilai |
|---|---|
| `DOMAIN` | `cloud.gns3.lab` |
| `ZONE` | `gns3.lab` |
| `VM_IP` | dideteksi otomatis (override via env) |
| `PROJECT_DIR` | `~/nextcloud-podman` |
| `DB_NAME` / `DB_USER` | `nextcloud` / `ncuser` |
| `NC_ADMIN` | `admin` |

> Ganti password default sebelum dipakai di luar lab.
