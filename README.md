# golang-http-evolution

Satu endpoint (`/hello`), **tiga protokol HTTP** sekaligus — untuk belajar &
membandingkan langsung **HTTP/1.1**, **HTTP/2**, dan **HTTP/3** dalam satu proyek Go.

Server menjawab dengan JSON yang menyebutkan **versi protokol yang dipakai klien**
(dibaca dari `req.Proto` di sisi server), sehingga kamu bisa membuktikan sendiri
protokol mana yang sedang berjalan.

```
                          ┌────────────────────────── Port 8443 ──────────────────────────┐
                          │                                                                │
  Klien ── TCP+TLS ──────▶│  http.ListenAndServeTLS   → HTTP/1.1  (fallback)               │
                          │                           → HTTP/2    (ALPN "h2", default)     │
                          │                                                                │
  Klien ── UDP+QUIC ─────▶│  http3.ListenAndServeQUIC → HTTP/3    (ALPN "h3")              │
                          │                                                                │
                          └────────────────────────────────────────────────────────────────┘
        Port sama (8443), TRANSPORT berbeda: TCP untuk h1/h2, UDP untuk h3 → tidak bentrok.
```

---

## 1. Perbedaan Arsitektur: HTTP/1.1 vs HTTP/2 vs HTTP/3

| Aspek | **HTTP/1.1** (1997) | **HTTP/2** (2015) | **HTTP/3** (2022) |
|---|---|---|---|
| **Transport** | TCP | TCP | **QUIC di atas UDP** |
| **Format pesan** | Teks (plain text) | Biner (frame) | Biner (frame) |
| **Multiplexing** | ❌ Tidak. 1 koneksi = 1 request/response pada satu waktu. Browser buka 6+ koneksi paralel. | ✅ Banyak *stream* dalam **satu** koneksi TCP. | ✅ Banyak *stream* dalam satu koneksi QUIC. |
| **Head-of-Line (HoL) blocking** | Parah, di level **request** (request lambat menahan antrian). | Hilang di level HTTP, **tapi masih ada di level TCP**: 1 paket TCP hilang menahan SEMUA stream. | **Hilang total**: tiap stream independen di QUIC; paket hilang hanya memengaruhi stream-nya sendiri. |
| **Header** | Tidak dikompres, berulang tiap request. | Dikompres dengan **HPACK**. | Dikompres dengan **QPACK**. |
| **Enkripsi** | Opsional (http / https). | Praktis wajib TLS (ALPN "h2"). | **Wajib** — TLS 1.3 menyatu di dalam QUIC. |
| **Setup koneksi** | TCP handshake (1 RTT) + TLS handshake (1–2 RTT). | TCP + TLS handshake. | **Handshake transport QUIC menyatu dengan TLS 1.3 → 1 RTT** (tanpa TCP), dan **0-RTT** untuk koneksi ulang. |
| **Migrasi koneksi** | ❌ Ganti jaringan (WiFi→seluler) = putus. | ❌ Sama. | ✅ **Connection ID** → koneksi bertahan saat IP berubah. |
| **Server Push** | ❌ | ✅ (kini ditinggalkan) | ❌ (sengaja dihapus) |

**Inti evolusinya:**

1. **HTTP/1.1 → HTTP/2**: pindah dari teks ke biner + multiplexing dalam satu koneksi
   TCP, sehingga tak perlu lagi banyak koneksi paralel. Tapi karena masih di atas TCP,
   muncul **TCP Head-of-Line blocking** — satu paket hilang membekukan semua stream.
2. **HTTP/2 → HTTP/3**: masalah TCP HoL hanya bisa dibereskan dengan **mengganti
   transport**. HTTP/3 memakai **QUIC** (di atas UDP), yang punya stream independen,
   handshake lebih cepat (TLS 1.3 menyatu), dan **connection migration**. Inilah kenapa
   HTTP/3 butuh **UDP**, bukan TCP.

> Karena HTTP/3 hidup di UDP, di proyek ini ia bisa berbagi nomor port (8443) dengan
> listener TCP tanpa bentrok — keduanya soket yang berbeda.

---

## 2. Struktur Proyek

```
golang-http-evolution/
├── main.go             # Server: /hello via HTTP/1.1+HTTP/2 (TCP) & HTTP/3 (UDP)
├── client/
│   └── main.go         # Klien penguji: 3 request berurutan (h1.1, h2, h3)
├── generate_cert.sh    # Membuat self-signed TLS cert (server.crt + server.key)
├── setup_aws.sh        # User Data script untuk deploy di EC2 Amazon Linux 2023
├── go.mod / go.sum
└── README.md
```

Endpoint `/hello` membalas JSON seperti ini (contoh saat diakses via HTTP/2):

```json
{
  "message": "Halo! 👋 Request kamu berhasil diterima.",
  "protocol": "HTTP/2.0",
  "transport": "TCP",
  "method": "GET",
  "host": "localhost:8443",
  "remote_addr": "[::1]:53124",
  "tls_version": "TLS 1.3",
  "alpn": "h2",
  "server_time": "2026-06-22T08:13:56+07:00"
}
```

---

## 3. Menjalankan di Lokal

### Prasyarat
- **Go 1.26+** (`go version`)
- **OpenSSL** (`openssl version`) — untuk membuat sertifikat

### Langkah

**1) Buat sertifikat TLS self-signed** (sekali saja):

```bash
bash generate_cert.sh
# menghasilkan server.crt & server.key, valid untuk localhost, 127.0.0.1, ::1
```

**2) Jalankan server** (HTTP/1.1 + HTTP/2 + HTTP/3 sekaligus):

```bash
go run .
# atau: go build -o server . && ./server
```

Log yang muncul:
```
[TCP/8443] HTTP/1.1 & HTTP/2 (TLS) siap di https://localhost:8443/hello
[UDP/8443] HTTP/3 (QUIC)        siap di https://localhost:8443/hello
```

**3) Di terminal lain, jalankan klien penguji:**

```bash
go run ./client
```

Klien akan menembak `/hello` tiga kali berurutan — dipaksa HTTP/1.1, lalu HTTP/2,
lalu HTTP/3 — dan mencetak **protokol hasil negosiasi** + body JSON untuk tiap kasus.
Karena sertifikat self-signed, klien sengaja memakai `InsecureSkipVerify: true`.

### Mengganti port / target

```bash
go run . -addr :9443                                 # server di port lain
go run ./client -url https://localhost:9443/hello    # arahkan klien ke sana
```

> **Catatan Windows (Laravel Herd / Hyper-V):** sebagian port HTTPS (mis. 8443) bisa
> **direservasi** oleh sistem sehingga `bind` gagal dengan *"access permissions"*.
> Itu batasan host, **bukan** bug kode. Pakai port lain saat lokal, contoh `-addr :9443`.
> Di Linux/EC2 port 8443 normal.

### Uji cepat dengan `curl`

```bash
curl -k --http1.1 https://localhost:8443/hello     # paksa HTTP/1.1
curl -k --http2    https://localhost:8443/hello     # HTTP/2
curl -k --http3    https://localhost:8443/hello     # HTTP/3 (perlu curl yg di-build dgn HTTP/3)
```
`-k` = abaikan verifikasi sertifikat (self-signed).

---

## 4. Deploy ke AWS EC2 Free Tier (Amazon Linux 2023)

`setup_aws.sh` adalah **User Data script**: ia menginstal Go, mengambil kode,
membuat sertifikat untuk IP publik EC2, lalu menjalankan server sebagai **service
systemd** (otomatis restart & hidup lagi setelah reboot).

### Langkah
1. **Edit `setup_aws.sh`** → isi `GIT_REPO_URL` dengan URL repo kode ini.
   (Alternatif: kosongkan, lalu `scp` kode ke `/opt/http-evolution` secara manual.)
2. Luncurkan instance **t2.micro / t3.micro**, AMI **Amazon Linux 2023**.
3. Di **Advanced details → User data**, tempel seluruh isi `setup_aws.sh`.
4. **Atur Security Group** (lihat di bawah — WAJIB!).
5. Setelah boot, cek: `sudo systemctl status http-evolution` dan
   `sudo journalctl -u http-evolution -f`.
6. Uji dari laptop: `curl -k --http2 https://<IP-PUBLIK>:8443/hello`
   atau `go run ./client -url https://<IP-PUBLIK>:8443/hello`.

### ⚠️ AWS Security Group — INI YANG PALING SERING TERLUPA

HTTP/3 berjalan di **UDP**. Kalau Security Group hanya membuka TCP, maka HTTP/1.1 &
HTTP/2 jalan tapi **HTTP/3 akan diam/timeout**. Tambahkan **dua** Inbound Rules:

| Type        | Protocol | Port range | Source      | Untuk                         |
|-------------|----------|------------|-------------|-------------------------------|
| Custom TCP  | **TCP**  | **8443**   | 0.0.0.0/0   | **HTTP/1.1 & HTTP/2**         |
| Custom UDP  | **UDP**  | **8443**   | 0.0.0.0/0   | **HTTP/3 (QUIC)**             |

> 🔑 **Ingat: buka Port 8443 TCP _dan_ Port 8443 UDP.** Keduanya. Kalau UDP 8443 tidak
> dibuka, HTTP/3 tidak akan bisa diakses dari internet.
>
> (`0.0.0.0/0` = terbuka untuk semua, cocok untuk belajar. Untuk lingkungan nyata,
> batasi `Source` ke IP kamu saja.)

Via AWS CLI (opsional):
```bash
aws ec2 authorize-security-group-ingress --group-id sg-xxxx \
  --ip-permissions \
  'IpProtocol=tcp,FromPort=8443,ToPort=8443,IpRanges=[{CidrIp=0.0.0.0/0}]' \
  'IpProtocol=udp,FromPort=8443,ToPort=8443,IpRanges=[{CidrIp=0.0.0.0/0}]'
```

---

## 5. Catatan Teknis

- **Satu handler, tiga protokol.** Handler `/hello` yang sama dipakai oleh server TCP
  (`http.ListenAndServeTLS`) dan server UDP (`http3.ListenAndServeQUIC`), keduanya
  dijalankan **concurrent** lewat goroutine.
- **HTTP/2 otomatis.** `http.ListenAndServeTLS` menyalakan HTTP/2 sendiri lewat ALPN
  "h2" saat TLS aktif; klien yang tak mendukung h2 otomatis turun ke HTTP/1.1.
- **Header `Alt-Svc`.** Respons HTTP/1.1 & HTTP/2 menyertakan `Alt-Svc: h3=":8443"`,
  cara standar memberi tahu browser bahwa layanan yang sama tersedia via HTTP/3.
- **Self-signed cert.** Karena cert tidak dipercaya CA publik, klien & `curl` memakai
  mode abaikan verifikasi (`InsecureSkipVerify` / `-k`). **Jangan** dipakai di produksi —
  di produksi gunakan sertifikat sah (mis. dari Let's Encrypt / ACM).
- **Dependensi HTTP/3:** [`github.com/quic-go/quic-go`](https://github.com/quic-go/quic-go).
