// Package gateway serves the controller and translates binary websocket messages to
// length-prefixed signaling frames. It has no keys for any device or desktop session.
package gateway

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/coder/websocket"
)

const frameLimit = 256 * 1024

var (
	invalid  = errors.New("invalid route or frame")
	dnsLabel = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`)
	deviceID = regexp.MustCompile(`^[A-F0-9]{10}$`)
	roomID   = regexp.MustCompile(`^[a-f0-9]{64}$`)
)

type target struct {
	address string
	mesh    bool
}
type Handler struct {
	host             string
	origin           string
	routes           map[string]target
	dial             func(context.Context, target) (net.Conn, error)
	files            fs.FS
	slots            chan struct{}
	verificationName string
	verificationData []byte
}

// SetVerification installs exactly one public, plain-text business domain challenge before serving.
// The caller supplies a basename and its contents. No directory is exposed to HTTP clients.
func (h *Handler) SetVerification(name string, body []byte) error {
	if !regexp.MustCompile(`^[A-Za-z0-9_-]{8,96}\.txt$`).MatchString(name) ||
		!regexp.MustCompile(`^[A-Za-z0-9_-]{8,256}(\r?\n)?$`).Match(body) {
		return invalid
	}
	h.verificationName = name
	h.verificationData = bytes.Clone(body)
	return nil
}

func validLAN(name string) bool {
	address, err := netip.ParseAddr(name)
	if err != nil || !address.Is4() {
		return false
	}
	b := address.As4()
	return address.IsPrivate() || b[0] == 100 && b[1] >= 64 && b[1] <= 127
}
func validServer(name string) bool {
	if len(name) > 253 {
		return false
	}
	parts := strings.Split(name, ".")
	for _, part := range parts {
		if !dnsLabel.MatchString(part) {
			return false
		}
	}
	return len(parts) >= 2 && parts[len(parts)-1][0] >= 'a'
}
func parseOrigin(origin string) (*url.URL, error) {
	u, err := url.Parse(origin)
	if err != nil || u.Hostname() == "" || u.User != nil || origin != u.Scheme+"://"+u.Host {
		return nil, invalid
	}
	if u.Scheme != "https" {
		ip, err := netip.ParseAddr(u.Hostname())
		if u.Scheme != "http" || (u.Hostname() != "localhost" && (err != nil || !ip.IsLoopback())) {
			return nil, invalid
		}
	}
	return u, nil
}

// New accepts exact lists only. No URL, port or destination comes from a websocket payload.
func New(origin, lan, mesh string, files fs.FS) (*Handler, error) {
	parsed, err := parseOrigin(origin)
	if err != nil {
		return nil, err
	}
	h := &Handler{
		host: parsed.Host, origin: origin, files: files, slots: make(chan struct{}, 32),
		routes: make(map[string]target), dial: dial,
	}
	for _, list := range []struct {
		kind, values string
		valid        func(string) bool
	}{
		{"lan", lan, validLAN}, {"mesh", mesh, validServer},
	} {
		if list.values == "" {
			continue
		}
		for _, item := range strings.Split(list.values, ",") {
			address := strings.ToLower(strings.TrimSpace(item))
			if !list.valid(address) {
				return nil, invalid
			}
			h.routes["/signal/"+list.kind+"/"+address] = target{address, list.kind == "mesh"}
		}
	}
	return h, nil
}

func dial(ctx context.Context, dest target) (net.Conn, error) {
	d := &net.Dialer{Timeout: 8 * time.Second}
	if !dest.mesh {
		return d.DialContext(ctx, "tcp4", net.JoinHostPort(dest.address, "46172"))
	}
	secured := &tls.Dialer{NetDialer: d, Config: &tls.Config{MinVersion: tls.VersionTLS13, ServerName: dest.address}}
	return secured.DialContext(ctx, "tcp", net.JoinHostPort(dest.address, "46173"))
}

var content = map[string]string{
	"index.html": "text/html; charset=utf-8", "app.css": "text/css; charset=utf-8",
	"app.js": "text/javascript; charset=utf-8", "NOTICE.txt": "text/plain; charset=utf-8", "icon.png": "image/png",
	"LICENSE": "text/plain; charset=utf-8", "NOTICE": "text/plain; charset=utf-8",
}

func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	headers := w.Header()
	headers.Set("X-Frame-Options", "DENY")
	headers.Set("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; media-src 'self' blob:; connect-src 'self'; frame-ancestors 'none'; form-action 'none'; object-src 'none'; base-uri 'none'")
	headers.Set("Permissions-Policy", "camera=(self), microphone=(), geolocation=(), display-capture=()")
	headers.Set("Referrer-Policy", "no-referrer")
	headers.Set("X-Content-Type-Options", "nosniff")
	headers.Set("Cache-Control", "no-store")
	if r.Host != h.host || r.URL.RawPath != "" || r.Method != "GET" && r.Method != "HEAD" {
		w.WriteHeader(http.StatusForbidden)
		return
	}
	if strings.HasPrefix(r.URL.Path, "/signal/") {
		route, ok := h.routes[strings.ToLower(r.URL.Path)]
		if !ok || r.URL.RawQuery != "" || r.Method != "GET" || r.Header.Get("Origin") != h.origin || len(r.Header.Values("Origin")) != 1 {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		select {
		case h.slots <- struct{}{}:
			defer func() { <-h.slots }()
		default:
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		h.serveSocket(w, r, route)
		return
	}
	name := strings.TrimPrefix(r.URL.Path, "/")
	if name == "" {
		name = "index.html"
	}
	if name == h.verificationName && r.URL.RawQuery == "" {
		headers.Set("Content-Type", "text/plain; charset=utf-8")
		http.ServeContent(w, r, name, time.Time{}, bytes.NewReader(h.verificationData))
		return
	}
	mime, ok := content[name]
	if !ok {
		http.NotFound(w, r)
		return
	}
	data, err := fs.ReadFile(h.files, name)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	headers.Set("Content-Type", mime)
	http.ServeContent(w, r, name, time.Time{}, bytes.NewReader(data))
}

// Only browser-side join and presence are permitted. Decode and re-encode before forwarding.
func firstFrame(mesh bool, data []byte) ([]byte, error) {
	if !mesh {
		if len(data) != 64 {
			return nil, invalid
		}
		return data, nil
	}
	if len(data) > 1024 {
		return nil, invalid
	}
	d := json.NewDecoder(bytes.NewReader(data))
	if start, err := d.Token(); err != nil || start != json.Delim('{') {
		return nil, invalid
	}
	fields := map[string]string{}
	for d.More() {
		token, err := d.Token()
		key, ok := token.(string)
		if !ok || err != nil || key != "room" && key != "role" && key != "pair" && key != "protocol" {
			return nil, invalid
		}
		if _, exists := fields[key]; exists {
			return nil, invalid
		}
		var value string
		if err = d.Decode(&value); err != nil {
			return nil, invalid
		}
		fields[key] = value
	}
	if end, err := d.Token(); err != nil || end != json.Delim('}') {
		return nil, invalid
	}
	if _, err := d.Token(); err != io.EOF {
		return nil, invalid
	}
	role := fields["role"]
	if role == "joinID" {
		if len(fields) != 3 || fields["protocol"] != "foldreach/1" || !deviceID.MatchString(fields["room"]) {
			return nil, invalid
		}
		return json.Marshal(fields)
	}
	if role != "join" && role != "presence" || !roomID.MatchString(fields["room"]) {
		return nil, invalid
	}
	if version, ok := fields["protocol"]; ok && version != "foldreach/1" {
		return nil, invalid
	}
	if pair, ok := fields["pair"]; ok && (role != "join" || !roomID.MatchString(pair)) {
		return nil, invalid
	}
	return json.Marshal(fields)
}

func send(c net.Conn, payload []byte) error {
	var head [4]byte
	binary.BigEndian.PutUint32(head[:], uint32(len(payload)))
	chunks := net.Buffers{head[:], payload}
	_, err := chunks.WriteTo(c)
	return err
}
func (h *Handler) serveSocket(w http.ResponseWriter, r *http.Request, route target) {
	ws, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	defer ws.CloseNow()
	ws.SetReadLimit(1024)
	setup, finish := context.WithTimeout(r.Context(), 12*time.Second)
	defer finish()
	typ, data, err := ws.Read(setup)
	if err != nil || typ != websocket.MessageBinary {
		return
	}
	first, err := firstFrame(route.mesh, data)
	if err != nil {
		return
	}
	peer, err := h.dial(setup, route)
	if err != nil {
		return
	}
	defer peer.Close()
	finish()
	ctx, cancel := context.WithTimeout(r.Context(), 160*time.Second)
	defer cancel()
	deadline, _ := ctx.Deadline()
	if peer.SetDeadline(deadline) != nil || send(peer, first) != nil {
		return
	}
	ws.SetReadLimit(frameLimit)
	closed := make(chan struct{})
	go func() {
		defer close(closed)
		defer cancel()
		defer peer.Close()
		total := len(first)
		for i := 1; i < 8; i++ {
			kind, frame, err := ws.Read(ctx)
			total += len(frame)
			if err != nil || kind != websocket.MessageBinary || len(frame) == 0 || total > 2*frameLimit {
				return
			}
			if route.mesh && i == 1 && (len(frame) != 64 || bytes.Contains(first, []byte(`"presence"`))) {
				return
			}
			if send(peer, frame) != nil {
				return
			}
		}
	}()
	defer func() { cancel(); peer.Close(); ws.CloseNow(); <-closed }()
	total := 0
	for i := 0; i < 8; i++ {
		var head [4]byte
		if _, err = io.ReadFull(peer, head[:]); err != nil {
			return
		}
		size := int(binary.BigEndian.Uint32(head[:]))
		total += size
		if size < 1 || size > frameLimit || total > 2*frameLimit {
			return
		}
		payload := make([]byte, size)
		if _, err = io.ReadFull(peer, payload); err != nil {
			return
		}
		if ws.Write(ctx, websocket.MessageBinary, payload) != nil {
			return
		}
	}
}
