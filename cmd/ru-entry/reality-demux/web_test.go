package main

// The brigade's own domain: a browser opening the link page (plain TLS, SNI = brigade domain, no REALITY) and
// Let's Encrypt fetching the HTTP-01 token (plain HTTP, Host = brigade domain) must reach that brigade.

import (
	"bytes"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	utls "github.com/refraction-networking/utls"
)

// plainHello is an ordinary browser ClientHello for sni (random session id, no REALITY).
func plainHello(t *testing.T, sni string) []byte {
	t.Helper()
	c1, c2 := net.Pipe()
	defer c1.Close()
	defer c2.Close()
	u := utls.UClient(c1, &utls.Config{ServerName: sni, InsecureSkipVerify: true}, utls.HelloChrome_Auto)
	if err := u.BuildHandshakeState(); err != nil {
		t.Fatal(err)
	}
	return append([]byte(nil), u.HandshakeState.Hello.Raw...)
}

// webRig: brigades alpha (domain alpha.example) and beta (domains beta.example, www.beta.example) on 127.0.0.1,
// the TLS listener and the HTTP-by-Host listener of one server.
func webRig(t *testing.T) (r *rig, httpAddr string) {
	t.Helper()
	r = &rig{out: make(chan got, 16), keys: map[string]*ecdh.PrivateKey{}}
	var conf strings.Builder
	for _, x := range []struct{ name, domains string }{{"alpha", "alpha.example"}, {"beta", "beta.example,WWW.beta.example."}} {
		k, _ := ecdh.X25519().GenerateKey(rand.Reader)
		r.keys[x.name] = k
		conf.WriteString(x.name + " " + base64.RawURLEncoding.EncodeToString(k.Bytes()) + " ab " + sink(t, x.name, r.out) + " " + x.domains + "\n")
	}
	p := filepath.Join(t.TempDir(), "brigades.conf")
	if err := os.WriteFile(p, []byte(conf.String()), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err := loadConfig(p)
	if err != nil {
		t.Fatal(err)
	}
	r.stats = &counters{matched: map[string]uint64{}}
	s := &server{fallback: sink(t, "fallback", r.out), helloWait: 2 * time.Second, dialTimeout: 2 * time.Second,
		stats: r.stats, sniLast: map[string]int{}}
	s.cfg.Store(cfg)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go s.serve(ln)
	r.addr = ln.Addr().String()
	hl, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { hl.Close() })
	go s.serveWith(hl, s.handleHTTP)
	return r, hl.Addr().String()
}

func TestLinkPageBySNI(t *testing.T) {
	r, _ := webRig(t)
	for sni, want := range map[string]string{"alpha.example": "alpha", "www.beta.example": "beta", "BETA.example": "beta", "other.example": "fallback"} {
		data := records(plainHello(t, strings.ToLower(sni)), 16384)
		if g := r.send(t, data, 0); g.name != want || !bytes.Equal(g.data, data) {
			t.Fatalf("SNI %s: routed to %s (want %s), same bytes %v", sni, g.name, want, bytes.Equal(g.data, data))
		}
	}
	// REALITY still wins: a REALITY hello of beta, whatever its SNI, goes to beta
	if g := r.send(t, records(realityHello(t, utls.HelloChrome_Auto, r.keys["beta"].PublicKey(), "ab"), 16384), 0); g.name != "beta" {
		t.Fatalf("REALITY hello routed to %s", g.name)
	}
	line := r.stats.line()
	if !strings.Contains(line, "alpha/web=1") || !strings.Contains(line, "beta/web=2") || !strings.Contains(line, "beta=1") || !strings.Contains(line, "fallback=1") {
		t.Fatalf("counters: %s", line)
	}
}

func TestHTTPByHost(t *testing.T) {
	// forwarding goes to port 80 of the brigade's host, which a test cannot bind without root: checked here are
	// the refusal of unknown hosts and the Host parsing; the forward itself is checked live on server07.
	r, httpAddr := webRig(t)
	ask := func(req string) []byte {
		c, err := net.Dial("tcp", httpAddr)
		if err != nil {
			t.Fatal(err)
		}
		defer c.Close()
		c.Write([]byte(req))
		c.(*net.TCPConn).CloseWrite()
		c.SetReadDeadline(time.Now().Add(3 * time.Second))
		b, _ := io.ReadAll(c)
		return b
	}
	// unknown host: closed without forwarding, counted as fallback
	if b := ask("GET / HTTP/1.1\r\nHost: nobody.example\r\n\r\n"); len(b) != 0 {
		t.Fatalf("unknown host answered %q", b)
	}
	if !strings.Contains(r.stats.line(), "fallback=1") {
		t.Fatal("unknown host not counted")
	}
	// host parsing
	for raw, want := range map[string]string{
		"GET /.well-known/acme-challenge/x HTTP/1.1\r\nHost: Alpha.Example:80\r\nUser-Agent: le\r\n\r\n": "alpha.example",
		"GET / HTTP/1.1\r\nhost:www.beta.example.\r\n\r\n":                                               "www.beta.example",
		"GET / HTTP/1.0\r\n\r\n": "",
	} {
		if _, h := readHTTPHead(strings.NewReader(raw)); h != want {
			t.Fatalf("host of %q = %q, want %q", raw, h, want)
		}
	}
}

func TestDuplicateDomainRefused(t *testing.T) {
	k1, _ := ecdh.X25519().GenerateKey(rand.Reader)
	k2, _ := ecdh.X25519().GenerateKey(rand.Reader)
	conf := "a " + base64.RawURLEncoding.EncodeToString(k1.Bytes()) + " ab 127.0.0.1:1 x.example\n" +
		"b " + base64.RawURLEncoding.EncodeToString(k2.Bytes()) + " ab 127.0.0.1:2 X.example\n"
	p := filepath.Join(t.TempDir(), "c")
	os.WriteFile(p, []byte(conf), 0o600)
	if _, err := loadConfig(p); err == nil || !strings.Contains(err.Error(), "already belongs") {
		t.Fatalf("duplicate domain: %v", err)
	}
}
