#!/usr/bin/env bash
#
# setup_aws.sh — EC2 User Data script untuk Amazon Linux 2023 (Free Tier: t2.micro / t3.micro)
#
# Tempel ISI file ini ke kolom "User data" saat meluncurkan instance EC2
# (Advanced details -> User data). Script ini berjalan SEKALI sebagai root saat
# boot pertama. Outputnya tercatat di:  /var/log/cloud-init-output.log
#
# Yang dilakukan script ini:
#   1. Install Go (binary resmi dari go.dev, versi dipin agar cocok dgn quic-go).
#   2. Mengambil kode aplikasi (git clone — ISI GIT_REPO_URL di bawah).
#   3. Mendeteksi IP publik EC2 via IMDSv2, lalu membuat sertifikat TLS untuk IP itu.
#   4. Build server dan menjalankannya sebagai service systemd (auto-restart & survive reboot).
#
# ┌──────────────────────────────────────────────────────────────────────────┐
# │ JANGAN LUPA SECURITY GROUP! Server ini tidak akan bisa diakses dari luar   │
# │ kecuali Security Group instance membuka:                                   │
# │     • Port 8443  TCP   -> untuk HTTP/1.1 & HTTP/2                           │
# │     • Port 8443  UDP   -> untuk HTTP/3 (QUIC)                               │
# │ (lihat README.md bagian "AWS Security Group")                              │
# └──────────────────────────────────────────────────────────────────────────┘

set -euxo pipefail   # -x: semua perintah ikut tercatat di cloud-init-output.log

# ============================================================================
# KONFIGURASI — sesuaikan bagian ini
# ============================================================================
GO_VERSION="1.26.1"                       # cocokkan dengan directive di go.mod
APP_DIR="/opt/http-evolution"             # lokasi kode di server
APP_USER="ec2-user"                       # user default Amazon Linux 2023
LISTEN_ADDR=":8443"                       # TCP & UDP listen address

# PILIH SALAH SATU cara menaruh kode (lihat langkah 2):
#   (A) git clone  -> isi URL repo kamu di sini:
GIT_REPO_URL="https://github.com/fadhlulhadirizky/golang-http-evolution.git"   # <-- GANTI INI
#   (B) upload manual -> kosongkan GIT_REPO_URL ("") lalu scp kode ke $APP_DIR
#       sebelum/secara terpisah (lihat README), script akan memakai yang sudah ada.

# ============================================================================
# 1. Install Go
# ============================================================================
dnf -y update
dnf -y install tar gzip git openssl

ARCH="$(uname -m)"
case "${ARCH}" in
  x86_64)  GOARCH="amd64" ;;   # t2.micro / t3.micro
  aarch64) GOARCH="arm64" ;;   # t4g.* (kalau pakai Graviton)
  *) echo "Arsitektur tidak didukung: ${ARCH}" >&2; exit 1 ;;
esac

GO_TARBALL="go${GO_VERSION}.linux-${GOARCH}.tar.gz"
curl -fsSL "https://go.dev/dl/${GO_TARBALL}" -o "/tmp/${GO_TARBALL}"
rm -rf /usr/local/go
tar -C /usr/local -xzf "/tmp/${GO_TARBALL}"
export PATH="/usr/local/go/bin:${PATH}"
echo 'export PATH=/usr/local/go/bin:$PATH' > /etc/profile.d/go.sh
go version

# ============================================================================
# 2. Ambil kode aplikasi
# ============================================================================
if [ -n "${GIT_REPO_URL}" ] && [ "${GIT_REPO_URL}" != "https://github.com/USERNAME/golang-http-evolution.git" ]; then
  rm -rf "${APP_DIR}"
  git clone "${GIT_REPO_URL}" "${APP_DIR}"
else
  # Mode upload manual: pastikan kode SUDAH ada di ${APP_DIR}.
  # Contoh dari laptop kamu:
  #   scp -i key.pem -r ./golang-http-evolution ec2-user@<IP>:/tmp/app
  #   sudo mv /tmp/app /opt/http-evolution
  if [ ! -f "${APP_DIR}/main.go" ]; then
    echo "ERROR: GIT_REPO_URL belum diisi DAN kode belum ada di ${APP_DIR}." >&2
    echo "       Isi GIT_REPO_URL atau upload kode lebih dulu (lihat README)." >&2
    exit 1
  fi
fi

chown -R "${APP_USER}:${APP_USER}" "${APP_DIR}"
cd "${APP_DIR}"

# ============================================================================
# 3. Deteksi IP publik (IMDSv2) & buat sertifikat TLS untuk IP itu
# ============================================================================
# Amazon Linux 2023 mewajibkan IMDSv2 (berbasis token). Semua curl dibuat "fail-soft":
#   -f                 : gagal pada HTTP error & JANGAN tulis body error ke stdout
#                        (tanpa -f, body error spt "Unauthorized" bisa mencemari PUBLIC_IP)
#   --retry / --connect-timeout / --retry-connrefused : tahan banting saat IMDS belum siap
#   || true            : hiccup transient TIDAK boleh mengabortkan seluruh user-data (set -e)
TOKEN="$(curl -fsS --connect-timeout 2 --retry 3 --retry-connrefused \
          -X PUT 'http://169.254.169.254/latest/api/token' \
          -H 'X-aws-ec2-metadata-token-ttl-seconds: 21600' || true)"
PUBLIC_IP="$(curl -fsS --connect-timeout 2 --retry 3 --retry-connrefused \
          -H "X-aws-ec2-metadata-token: ${TOKEN}" \
          http://169.254.169.254/latest/meta-data/public-ipv4 || true)"

# Hanya pakai PUBLIC_IP bila benar-benar berbentuk IPv4. Bila IMDS gagal, kosongkan
# supaya cert dibuat untuk localhost saja dan deploy tetap berlanjut (bukan cert salah).
if ! [[ "${PUBLIC_IP}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "PERINGATAN: IP publik tidak terdeteksi via IMDS (nilai='${PUBLIC_IP}'). Cert hanya untuk localhost." >&2
  PUBLIC_IP=""
fi

echo "IP publik EC2 terdeteksi: ${PUBLIC_IP:-<tidak ada>}"

chmod +x ./generate_cert.sh
# Buat cert baru yang valid untuk localhost + IP publik EC2.
sudo -u "${APP_USER}" ./generate_cert.sh "${PUBLIC_IP}"

# ============================================================================
# 4. Build server & jalankan sebagai systemd service (background, auto-restart)
# ============================================================================
# Build sebagai APP_USER. -H memaksa HOME=/home/${APP_USER} agar cache modul Go
# (~/.cache/go-build & ~/go) bisa ditulis; tanpa ini HOME tetap /root -> permission denied.
sudo -u "${APP_USER}" -H bash -lc "cd '${APP_DIR}' && go build -o server ."

cat > /etc/systemd/system/http-evolution.service <<UNIT
[Unit]
Description=Golang HTTP Evolution (HTTP/1.1 + HTTP/2 + HTTP/3)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
WorkingDirectory=${APP_DIR}
ExecStart=${APP_DIR}/server -addr ${LISTEN_ADDR} -cert ${APP_DIR}/server.crt -key ${APP_DIR}/server.key
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now http-evolution.service

echo "============================================================"
echo " Selesai! Server berjalan via systemd (http-evolution)."
echo "   Cek status : sudo systemctl status http-evolution"
echo "   Cek log    : sudo journalctl -u http-evolution -f"
echo ""
echo "   Uji dari luar (ganti IP):"
echo "     curl -k --http1.1 https://${PUBLIC_IP:-<IP>}:8443/hello"
echo "     curl -k --http2   https://${PUBLIC_IP:-<IP>}:8443/hello"
echo "     curl -k --http3   https://${PUBLIC_IP:-<IP>}:8443/hello   # curl harus build dgn HTTP/3"
echo ""
echo " >>> PASTIKAN Security Group membuka Port 8443 TCP DAN 8443 UDP <<<"
echo "============================================================"
