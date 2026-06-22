#!/usr/bin/env bash
#
# generate_cert.sh — membuat self-signed TLS certificate (server.crt + server.key)
#
# TLS WAJIB untuk HTTP/2 (ALPN "h2") dan HTTP/3 (QUIC berjalan di atas TLS 1.3).
# HTTP/1.1 di proyek ini juga kita sajikan via TLS supaya satu port (8443) melayani
# ketiga protokol.
#
# Pemakaian:
#   ./generate_cert.sh                       # SAN default: localhost, 127.0.0.1, ::1
#   ./generate_cert.sh 13.250.x.x            # tambahkan IP publik EC2
#   ./generate_cert.sh ec2-13-250.aws.com 13.250.x.x   # boleh campur DNS & IP
#
# Setiap argumen otomatis dideteksi: jika berbentuk IPv4/IPv6 -> ditambahkan sebagai
# "IP", selainnya sebagai "DNS". Cocok dijalankan lokal (termasuk Git Bash di Windows)
# maupun di EC2 Amazon Linux.
#
# Catatan: kita memakai file konfigurasi OpenSSL (bukan flag -subj/-addext) supaya
# portabel — di Git Bash Windows, argumen yang diawali "/" akan dirusak oleh MSYS.

set -euo pipefail

CRT_FILE="server.crt"
KEY_FILE="server.key"
CONF_FILE="$(mktemp 2>/dev/null || echo ./openssl_cert.cnf)"
DAYS=365

cleanup() { rm -f "${CONF_FILE}"; }
trap cleanup EXIT

# --- Susun bagian [alt_names] secara dinamis -------------------------------------
# SAN inilah yang membuat sertifikat valid untuk hostname/IP tertentu. Browser & QUIC
# memverifikasi SAN, bukan lagi field CN yang sudah usang.
ALT_NAMES=$'DNS.1 = localhost\nIP.1 = 127.0.0.1\nIP.2 = ::1'
dns_idx=1   # DNS.1 sudah dipakai localhost
ip_idx=2    # IP.1, IP.2 sudah dipakai loopback

for entry in "$@"; do
  [ -z "$entry" ] && continue
  if [[ "$entry" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || [[ "$entry" == *:*:* ]]; then
    ip_idx=$((ip_idx + 1))
    ALT_NAMES+=$'\n'"IP.${ip_idx} = ${entry}"
  else
    dns_idx=$((dns_idx + 1))
    ALT_NAMES+=$'\n'"DNS.${dns_idx} = ${entry}"
  fi
done

# --- Tulis file konfigurasi OpenSSL ----------------------------------------------
cat > "${CONF_FILE}" <<EOF
[req]
distinguished_name = dn
x509_extensions    = v3_ext
prompt             = no

[dn]
C  = ID
O  = Golang HTTP Evolution
CN = localhost

[v3_ext]
basicConstraints     = critical, CA:FALSE
keyUsage             = critical, digitalSignature, keyEncipherment
extendedKeyUsage     = serverAuth
subjectAltName       = @alt_names

[alt_names]
${ALT_NAMES}
EOF

echo ">> Membuat self-signed certificate"
echo "   Berlaku : ${DAYS} hari"
echo "   Output  : ${CRT_FILE}, ${KEY_FILE}"
echo "   SAN:"
echo "${ALT_NAMES}" | sed 's/^/     /'

# --- Generate key + cert ---------------------------------------------------------
# -nodes  : key tanpa password (server bisa start tanpa interaksi)
# RSA 2048: kompatibel luas; cukup untuk pembelajaran.
openssl req -x509 \
  -newkey rsa:2048 \
  -keyout "${KEY_FILE}" \
  -out "${CRT_FILE}" \
  -days "${DAYS}" \
  -nodes \
  -config "${CONF_FILE}"

echo ""
echo ">> Selesai. Ringkasan sertifikat:"
openssl x509 -in "${CRT_FILE}" -noout -subject -issuer -dates -ext subjectAltName
