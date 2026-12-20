// Foldreach's browser entry point. The embedded web assets are supplied by scripts/build-gateway.sh.
package main

import (
	"crypto/tls"
	"embed"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"time"

	"foldreach.local/native/internal/gateway"
)

//go:embed site
var bundled embed.FS

func main() {
	address := flag.String("listen", "127.0.0.1:8787", "HTTP listen address, loopback unless TLS is configured")
	origin := flag.String("origin", "http://127.0.0.1:8787", "Exact trusted origin as seen by the browser")
	lan := flag.String("lan", "", "Comma-separated IPv4 addresses of allowed LAN hosts on 46172")
	mesh := flag.String("mesh", "", "Comma-separated DNS names of allowed TLS coordinators on 46173")
	cert := flag.String("cert", "", "TLS certificate chain for HTTPS")
	key := flag.String("key", "", "TLS private key for HTTPS")
	verification := flag.String("verification", "", "Optional public WeChat business domain verification .txt file")
	flag.Parse()
	if flag.NArg() != 0 || *lan == "" && *mesh == "" {
		flag.Usage()
		os.Exit(2)
	}
	host, _, err := net.SplitHostPort(*address)
	ip, parseErr := netip.ParseAddr(host)
	local := parseErr == nil && ip.IsLoopback()
	if err != nil || (*cert == "") != (*key == "") || (*cert == "" && !local) ||
		(*cert != "" && !strings.HasPrefix(*origin, "https://")) {
		log.Fatal("Use a loopback IP or configure an HTTPS origin, certificate and key.")
	}
	assets, _ := fs.Sub(bundled, "site")
	if _, err := fs.Stat(assets, "index.html"); err != nil {
		log.Fatal("Run scripts/build-gateway.sh to include the browser client.")
	}
	handler, err := gateway.New(*origin, *lan, *mesh, assets)
	if err != nil {
		log.Fatal("Invalid origin, LAN address or coordinator name.")
	}
	if *verification != "" {
		file, err := os.Open(*verification)
		if err != nil {
			log.Fatal("Could not open the public verification file.")
		}
		data, err := io.ReadAll(io.LimitReader(file, 512))
		file.Close()
		if err != nil || handler.SetVerification(filepath.Base(*verification), data) != nil {
			log.Fatal("Expected a plain text WeChat domain verification token.")
		}
	}
	server := &http.Server{
		Addr: *address, Handler: handler, ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout: 12 * time.Second, WriteTimeout: 15 * time.Second, IdleTimeout: 35 * time.Second,
		MaxHeaderBytes: 16384, TLSConfig: &tls.Config{MinVersion: tls.VersionTLS12},
		ErrorLog: log.New(io.Discard, "", 0),
	}
	fmt.Println("Foldreach browser gateway ·", *origin)
	if *cert != "" {
		err = server.ListenAndServeTLS(*cert, *key)
	} else {
		err = server.ListenAndServe()
	}
	if !errors.Is(err, http.ErrServerClosed) {
		log.Fatal("Could not serve the gateway. Check address and TLS files.")
	}
}
