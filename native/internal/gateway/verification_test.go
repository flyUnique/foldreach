package gateway

import (
	"net/http/httptest"
	"strings"
	"testing"
	"testing/fstest"
)

func TestBusinessDomainVerification(t *testing.T) {
	h, err := New("https://desk.example.org", "10.2.1.1", "", fstest.MapFS{})
	if err != nil {
		t.Fatal(err)
	}
	const token = "sample-public-domain-proof"
	for _, name := range []string{"index.html", "NOTICE.txt", "a/b.txt", "../private.txt", "client.js", ".txt", "MP_verify_\\x.txt"} {
		if h.SetVerification(name, []byte(token)) == nil {
			t.Fatal("untrusted path accepted")
		}
	}
	for _, value := range []string{"", "<script>123456</script>", strings.Repeat("a", 4096), "pair-code\nnext", "-----BEGIN PRIVATE KEY-----"} {
		if h.SetVerification("MP_verify_a0B123zW.txt", []byte(value)) == nil {
			t.Fatal("untrusted content accepted")
		}
	}
	const filename = "MP_verify_a0B123zW.txt"
	if err := h.SetVerification(filename, []byte(token+"\n")); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{filename, "anotherFile.txt", "private.txt"} {
		response := httptest.NewRecorder()
		h.ServeHTTP(response, httptest.NewRequest("GET", "https://desk.example.org/"+name, nil))
		if name == filename {
			if response.Code != 200 || response.Body.String() != token+"\n" || !strings.HasPrefix(response.Header().Get("Content-Type"), "text/plain") {
				t.Fatal("challenge did not match")
			}
		} else if response.Code == 200 {
			t.Fatal("extra file exposed")
		}
	}
}
