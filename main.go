// Command golang-http-evolution menyajikan SATU endpoint (/hello) lewat TIGA
// protokol HTTP sekaligus, supaya kita bisa membandingkan langsung perilakunya:
//
//	HTTP/1.1  -> TCP + TLS  (port 8443/tcp)  ┐ keduanya dilayani oleh
//	HTTP/2    -> TCP + TLS  (port 8443/tcp)  ┘ http.ListenAndServeTLS (ALPN otomatis)
//	HTTP/3    -> UDP + QUIC (port 8443/udp)    via http3.ListenAndServeQUIC
//
// Port-nya sengaja sama (8443) untuk menegaskan poin penting: HTTP/3 hidup di
// transport yang BERBEDA (UDP), jadi tidak bentrok dengan listener TCP.
package main

import (
	"encoding/json"
	"flag"
	"log"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/quic-go/quic-go/http3"
)

// HelloResponse adalah bentuk JSON yang dikembalikan endpoint /hello.
// Field `Protocol` diisi dari req.Proto — inilah cara server tahu versi HTTP
// yang dipakai klien.
type HelloResponse struct {
	Message    string `json:"message"`
	Protocol   string `json:"protocol"`   // req.Proto, mis. "HTTP/1.1", "HTTP/2.0", "HTTP/3.0"
	Transport  string `json:"transport"`  // "TCP" atau "UDP (QUIC)"
	Method     string `json:"method"`
	Host       string `json:"host"`
	RemoteAddr string `json:"remote_addr"`
	TLSVersion string `json:"tls_version"` // versi TLS hasil negosiasi
	ALPN       string `json:"alpn"`        // protokol hasil ALPN: http/1.1, h2, atau h3
	ServerTime string `json:"server_time"`
}

func main() {
	addr := flag.String("addr", ":8443", "alamat listen (host:port) untuk TCP dan UDP")
	certFile := flag.String("cert", "server.crt", "path file sertifikat TLS")
	keyFile := flag.String("key", "server.key", "path file private key TLS")
	flag.Parse()

	mux := http.NewServeMux()
	mux.HandleFunc("/hello", helloHandler)
	mux.HandleFunc("/", rootHandler)

	// Bungkus mux dengan middleware Alt-Svc supaya browser yang datang lewat
	// HTTP/1.1 atau HTTP/2 (TCP) tahu bahwa endpoint yang sama juga tersedia
	// via HTTP/3 (UDP) di port yang sama, lalu bisa "upgrade" sendiri.
	handler := altSvcMiddleware(*addr, mux)

	// --- Server 1: HTTP/1.1 + HTTP/2 di atas TCP --------------------------------
	// http.ListenAndServeTLS otomatis menyalakan HTTP/2 lewat ALPN "h2" saat TLS
	// aktif. Klien yang tidak mendukung h2 jatuh ke HTTP/1.1 — keduanya satu listener.
	go func() {
		log.Printf("[TCP/8443] HTTP/1.1 & HTTP/2 (TLS) siap di https://localhost%s/hello", *addr)
		if err := http.ListenAndServeTLS(*addr, *certFile, *keyFile, handler); err != nil {
			log.Fatalf("[TCP] server berhenti: %v", err)
		}
	}()

	// --- Server 2: HTTP/3 di atas QUIC (UDP) ------------------------------------
	// http3.ListenAndServeQUIC membuka socket UDP dan menjalankan QUIC + TLS 1.3.
	go func() {
		log.Printf("[UDP/8443] HTTP/3 (QUIC)        siap di https://localhost%s/hello", *addr)
		if err := http3.ListenAndServeQUIC(*addr, *certFile, *keyFile, handler); err != nil {
			log.Fatalf("[UDP] server berhenti: %v", err)
		}
	}()

	log.Printf("Server berjalan. Tekan Ctrl+C untuk berhenti.")

	// Blokir goroutine utama sampai menerima sinyal interupsi, lalu keluar rapi.
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, os.Interrupt, syscall.SIGTERM)
	<-stop
	log.Printf("Sinyal diterima, server dimatikan.")
}

// helloHandler membalas dengan JSON berisi versi protokol HTTP klien (req.Proto)
// beserta detail koneksi lain yang berguna untuk pembelajaran.
func helloHandler(w http.ResponseWriter, r *http.Request) {
	transport := "TCP"
	if r.ProtoMajor == 3 {
		transport = "UDP (QUIC)"
	}

	resp := HelloResponse{
		Message:    "Halo! 👋 Request kamu berhasil diterima.",
		Protocol:   r.Proto, // <-- versi HTTP yang dipakai klien
		Transport:  transport,
		Method:     r.Method,
		Host:       r.Host,
		RemoteAddr: r.RemoteAddr,
		TLSVersion: tlsVersionName(r),
		ALPN:       alpnName(r),
		ServerTime: time.Now().Format(time.RFC3339),
	}

	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(http.StatusOK)

	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	if err := enc.Encode(resp); err != nil {
		log.Printf("gagal encode response: %v", err)
	}

	log.Printf("%-9s %s %s -> dilayani via %s", r.Proto, r.Method, r.URL.Path, transport)
}

// rootHandler memberi petunjuk singkat di path "/".
func rootHandler(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	_, _ = w.Write([]byte(
		"golang-http-evolution\n" +
			"Coba endpoint: GET /hello\n" +
			"Protokol kamu sekarang: " + r.Proto + "\n",
	))
}

// altSvcMiddleware menambahkan header Alt-Svc pada respons non-HTTP/3, mengiklankan
// bahwa layanan yang sama tersedia via HTTP/3 (h3) di port UDP yang sama.
func altSvcMiddleware(addr string, next http.Handler) http.Handler {
	// ma=2592000 -> cache iklan ini selama 30 hari (detik).
	altSvc := `h3="` + addr + `"; ma=2592000`
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor < 3 {
			w.Header().Set("Alt-Svc", altSvc)
		}
		next.ServeHTTP(w, r)
	})
}

// tlsVersionName memetakan r.TLS.Version (uint16) ke nama yang mudah dibaca.
func tlsVersionName(r *http.Request) string {
	if r.TLS == nil {
		return "none"
	}
	switch r.TLS.Version {
	case tls13:
		return "TLS 1.3"
	case tls12:
		return "TLS 1.2"
	case tls11:
		return "TLS 1.1"
	case tls10:
		return "TLS 1.0"
	default:
		return "unknown"
	}
}

// alpnName mengembalikan protokol hasil negosiasi ALPN (http/1.1, h2, atau h3).
func alpnName(r *http.Request) string {
	if r.TLS == nil || r.TLS.NegotiatedProtocol == "" {
		return "(tidak ada / HTTP/1.1 tanpa ALPN)"
	}
	return r.TLS.NegotiatedProtocol
}

// Konstanta versi TLS (nilai dari crypto/tls) — didefinisikan lokal agar handler
// tidak perlu meng-import crypto/tls hanya untuk perbandingan angka.
const (
	tls10 = 0x0301
	tls11 = 0x0302
	tls12 = 0x0303
	tls13 = 0x0304
)
