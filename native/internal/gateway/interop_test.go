package gateway

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"testing"
)

// Production handler and web assets with a loopback-only transport for the Swift integration fixture.
func TestBrowserInterop(t *testing.T) {
	if os.Getenv("FOLDREACH_GATEWAY_TEST_PORT") == "" {
		t.Skip("web/tests/interop.mjs only")
	}
	port, err := strconv.ParseUint(os.Getenv("FOLDREACH_GATEWAY_TEST_PORT"), 10, 16)
	if err != nil || port == 0 {
		t.Fatal("invalid fixture port")
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	origin := "http://" + listener.Addr().String()
	h, err := New(origin, "10.4.1.2", "desk.example.org", os.DirFS(os.Getenv("FOLDREACH_GATEWAY_TEST_SITE")))
	if err != nil {
		t.Fatal(err)
	}
	pool := x509.NewCertPool()
	if file := os.Getenv("FOLDREACH_TEST_CERT"); file != "" {
		der, err := os.ReadFile(file)
		if err != nil {
			t.Fatal(err)
		}
		cert, err := x509.ParseCertificate(der)
		if err != nil {
			t.Fatal(err)
		}
		pool.AddCert(cert)
	}
	h.dial = func(ctx context.Context, dest target) (net.Conn, error) {
		if dest.mesh {
			d := tls.Dialer{Config: &tls.Config{RootCAs: pool, ServerName: "localhost", MinVersion: tls.VersionTLS13}}
			return d.DialContext(ctx, "tcp4", "127.0.0.1:46173")
		}
		return (&net.Dialer{}).DialContext(ctx, "tcp4", fmt.Sprintf("127.0.0.1:%d", port))
	}
	server := &http.Server{Handler: h}
	defer server.Close()
	go server.Serve(listener)
	fmt.Println("FIXTURE", origin)
	_, _ = io.Copy(io.Discard, os.Stdin)
}
