package gateway

import (
	"context"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"testing/fstest"
	"time"

	"github.com/coder/websocket"
)

func TestRouteRestrictions(t *testing.T) {
	for _, address := range []string{"127.0.0.1", "169.254.169.254", "192.168.1.1:22", "100.128.1.1", "8.8.8.8", "::1", "192.168.1.02"} {
		if validLAN(address) {
			t.Fatal("invalid LAN address accepted")
		}
	}
	for _, address := range []string{"10.16.1.3", "172.31.12.10", "192.168.1.1", "100.96.0.4"} {
		if !validLAN(address) {
			t.Fatal("valid LAN address rejected")
		}
	}
	for _, host := range []string{"localhost", "192.168.1.1", "a..b", "-a.example.org", "desk.invalid:8000", "user@example.org", "*.bad"} {
		if validServer(host) {
			t.Fatal("invalid server accepted")
		}
	}
	if !validServer("desk.example.net") {
		t.Fatal("valid server rejected")
	}
	for _, origin := range []string{"http://desk.example.org", "https://desk.example.org/x", "https://user@desk.example.org", "file:///tmp/a", "https://host/path?q=1"} {
		if _, err := parseOrigin(origin); err == nil {
			t.Fatal("unsafe origin accepted")
		}
	}
}

func TestDeviceIDRegistration(t *testing.T) {
	const valid = `{"protocol":"foldreach/1","role":"joinID","room":"12345ABCDE"}`
	if _, err := firstFrame(true, []byte(valid)); err != nil {
		t.Fatal(err)
	}
	for _, invalid := range []string{
		`{"role":"joinID","room":"12345ABCDE"}`,
		`{"protocol":"foldreach/1","role":"hostID","room":"12345ABCDE"}`,
		`{"protocol":"foldreach/1","role":"joinID","room":"12345ABCDE","pair":"extra"}`,
		`{"protocol":"foldreach/1","role":"joinID","room":"12345abcde"}`,
		`{"protocol":"foldreach/1","role":"joinID","room":"12345ABCDE0"}`,
		`{"protocol":"foldreach/1","role":"joinID","room":"1234"}`,
	} {
		if _, err := firstFrame(true, []byte(invalid)); err == nil {
			t.Fatal("invalid device ID registration forwarded")
		}
	}
}

func TestCoordinatorRegistration(t *testing.T) {
	room := strings.Repeat("b", 64)
	for _, input := range []string{
		`{"role":"host","room":"` + room + `"}`, `{"role":"online","room":"` + room + `"}`,
		`{"role":"presence","room":"` + room + `","token":"x"}`, `{"role":"presence","room":"` + room + `","pair":"` + room + `"}`,
		`{"role":"join","room":"invalid"}`, `{"role":"join","room":"` + room + `"}{}`,
		`{"role":"join","room":"` + room + `","role":"host"}`,
		`{"role":"join","room":"` + room + `","protocol":"foldreach/2"}`,
	} {
		if _, err := firstFrame(true, []byte(input)); err == nil {
			t.Fatal("invalid request forwarded")
		}
	}
	for _, role := range []string{"join", "presence"} {
		if _, err := firstFrame(true, []byte(`{"role":"`+role+`","room":"`+room+`"}`)); err != nil {
			t.Fatal(err)
		}
		if _, err := firstFrame(true, []byte(`{"role":"`+role+`","room":"`+room+`","protocol":"foldreach/1"}`)); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := firstFrame(false, make([]byte, 63)); err == nil {
		t.Fatal("short hello accepted")
	}
}

func TestStaticAndSignal(t *testing.T) {
	server := httptest.NewUnstartedServer(nil)
	origin := "http://" + server.Listener.Addr().String()
	assets := fstest.MapFS{"index.html": {Data: []byte("test")}, "private": {Data: []byte("secret")}}
	app, err := New(origin, "192.168.8.3", "desk.example.org", assets)
	if err != nil {
		t.Fatal(err)
	}
	remote := make(chan net.Conn, 1)
	app.dial = func(ctx context.Context, route target) (net.Conn, error) {
		if route.address != "192.168.8.3" || route.mesh {
			t.Error("wrong route")
		}
		a, b := net.Pipe()
		remote <- b
		return a, nil
	}
	server.Config.Handler = app
	server.Start()
	defer server.Close()
	for path, status := range map[string]int{"/": 200, "/?client=wechat": 200, "/private": 404, "/signal/lan/192.168.8.4": 403} {
		reply, err := http.Get(origin + path)
		if err != nil {
			t.Fatal(err)
		}
		reply.Body.Close()
		if reply.StatusCode != status || reply.Header.Get("X-Frame-Options") != "DENY" {
			t.Fatalf("status %d", reply.StatusCode)
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	url := "ws" + origin[4:] + "/signal/lan/192.168.8.3"
	for _, from := range []string{"", "https://untrusted.invalid"} {
		if _, _, err := websocket.Dial(ctx, url, &websocket.DialOptions{HTTPHeader: http.Header{"Origin": {from}}}); err == nil {
			t.Fatal("untrusted browser accepted")
		}
	}
	connect := func() *websocket.Conn {
		client, _, err := websocket.Dial(ctx, url, &websocket.DialOptions{HTTPHeader: http.Header{"Origin": {origin}}})
		if err != nil {
			t.Fatal(err)
		}
		return client
	}
	invalid := connect()
	defer invalid.CloseNow()
	_ = invalid.Write(ctx, websocket.MessageText, []byte("untrusted"))
	if _, _, err := invalid.Read(ctx); err == nil {
		t.Fatal("text forwarded")
	}
	if len(remote) != 0 {
		t.Fatal("invalid first packet dialled")
	}
	client := connect()
	defer client.CloseNow()
	hello := []byte(strings.Repeat("A", 64))
	if err := client.Write(ctx, websocket.MessageBinary, hello); err != nil {
		t.Fatal(err)
	}
	var host net.Conn
	select {
	case host = <-remote:
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	defer host.Close()
	host.SetDeadline(time.Now().Add(2 * time.Second))
	frame := make([]byte, 68)
	if _, err := io.ReadFull(host, frame); err != nil || string(frame[4:]) != string(hello) || string(frame[:4]) != "\x00\x00\x00@" {
		t.Fatal("outbound frame mismatch", err)
	}
	for _, part := range []string{"\x00\x00", "\x00\x05hel", "lo"} {
		if _, err := io.WriteString(host, part); err != nil {
			t.Fatal(err)
		}
	}
	typ, payload, err := client.Read(ctx)
	if err != nil || typ != websocket.MessageBinary || string(payload) != "hello" {
		t.Fatal("inbound frame mismatch")
	}
	_, _ = host.Write([]byte{0, 4, 0, 1})
	if _, _, err = client.Read(ctx); err == nil {
		t.Fatal("oversized payload forwarded")
	}
}
