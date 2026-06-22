// Command client adalah penguji kecil yang menembak endpoint /hello dengan TIGA
// protokol berbeda secara berurutan, lalu mencetak protokol hasil negosiasi
// beserta body JSON dari server. Tujuannya membuktikan bahwa satu endpoint yang
// sama melayani HTTP/1.1, HTTP/2, dan HTTP/3.
//
// Pemakaian:
//
//	go run ./client                                  # default https://localhost:8443/hello
//	go run ./client -url https://13.250.x.x:8443/hello
package main

import (
	"crypto/tls"
	"flag"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/quic-go/quic-go/http3"
	"golang.org/x/net/http2"
)

func main() {
	url := flag.String("url", "https://localhost:8443/hello", "URL endpoint /hello yang dituju")
	flag.Parse()

	fmt.Printf("Target : %s\n", *url)
	fmt.Printf("Catatan: memakai self-signed cert => InsecureSkipVerify: true\n\n")

	// Karena sertifikat self-signed, SEMUA klien mengabaikan validasi TLS.
	// JANGAN pakai pola ini di produksi.
	insecureTLS := func() *tls.Config { return &tls.Config{InsecureSkipVerify: true} }

	// --- (a) Paksa HTTP/1.1 -----------------------------------------------------
	// Trik: TLSNextProto di-set ke map kosong (non-nil) untuk mematikan auto-upgrade
	// ke HTTP/2, sehingga ALPN hanya menawarkan "http/1.1".
	http11Transport := &http.Transport{
		TLSClientConfig:   insecureTLS(),
		ForceAttemptHTTP2: false,
		TLSNextProto:      map[string]func(authority string, c *tls.Conn) http.RoundTripper{},
	}
	doRequest("(a) HTTP/1.1 (TCP, dipaksa)", *url, &http.Client{
		Transport: http11Transport,
		Timeout:   10 * time.Second,
	})

	// --- (b) HTTP/2 -------------------------------------------------------------
	// Memakai http2.Transport dari golang.org/x/net agar dijamin berbicara h2 saja
	// (ALPN "h2") di atas TCP+TLS.
	http2Transport := &http2.Transport{
		TLSClientConfig: insecureTLS(),
	}
	doRequest("(b) HTTP/2 (TCP, ALPN h2)", *url, &http.Client{
		Transport: http2Transport,
		Timeout:   10 * time.Second,
	})

	// --- (c) HTTP/3 -------------------------------------------------------------
	// http3.Transport dari quic-go berbicara HTTP/3 di atas QUIC (UDP). Wajib di-Close
	// untuk menutup koneksi QUIC yang menganggur.
	http3Transport := &http3.Transport{
		TLSClientConfig: insecureTLS(),
	}
	defer http3Transport.Close()
	doRequest("(c) HTTP/3 (UDP/QUIC)", *url, &http.Client{
		Transport: http3Transport,
		Timeout:   10 * time.Second,
	})
}

// doRequest melakukan GET sekali ke url memakai client yang diberikan, lalu mencetak
// protokol hasil negosiasi (resp.Proto) dan body responsnya.
func doRequest(label, url string, client *http.Client) {
	fmt.Printf("==================== %s ====================\n", label)

	resp, err := client.Get(url)
	if err != nil {
		fmt.Printf("  ❌ ERROR: %v\n\n", err)
		return
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(resp.Body)
	if err != nil {
		fmt.Printf("  ❌ gagal membaca body: %v\n\n", err)
		return
	}

	fmt.Printf("  Protokol dinegosiasikan : %s\n", resp.Proto)
	fmt.Printf("  Status                  : %s\n", resp.Status)
	fmt.Printf("  Alt-Svc (dari server)   : %s\n", headerOrDash(resp.Header, "Alt-Svc"))
	fmt.Printf("  Body JSON:\n%s\n\n", indentLines(string(body), "    "))
}

func headerOrDash(h http.Header, key string) string {
	if v := h.Get(key); v != "" {
		return v
	}
	return "-"
}

// indentLines memberi prefix indentasi pada setiap baris teks (untuk merapikan body).
func indentLines(s, prefix string) string {
	s = strings.TrimRight(s, "\n")
	return prefix + strings.ReplaceAll(s, "\n", "\n"+prefix)
}
