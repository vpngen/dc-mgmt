package main

// The ClientHellos here are built exactly like Xray-core v25.5.16 builds them (transport/internet/reality
// UClient): uTLS v1.7.3 fingerprint, session id = version(3) + reserved(1) + unix time(4) + shortId(8),
// sealed with AES-GCM under HKDF(X25519(client Ecdhe, server public), random[:20], "REALITY") with the raw
// ClientHello (session id zeroed) as additional data. Everything runs on 127.0.0.1.

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	utls "github.com/refraction-networking/utls"
	"golang.org/x/crypto/hkdf"
)

type got struct {
	name string
	data []byte
}

// sink accepts connections, reads everything the demuxer forwards, answers with its own name.
func sink(t *testing.T, name string, out chan<- got) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				b, _ := io.ReadAll(c)
				c.Write([]byte(name))
				out <- got{name, b}
			}()
		}
	}()
	return ln.Addr().String()
}

func realityHello(t *testing.T, fp utls.ClientHelloID, serverPub *ecdh.PublicKey, shortId string) []byte {
	t.Helper()
	c1, c2 := net.Pipe()
	defer c1.Close()
	defer c2.Close()
	u := utls.UClient(c1, &utls.Config{ServerName: "www.example.com", InsecureSkipVerify: true, SessionTicketsDisabled: true}, fp)
	if err := u.BuildHandshakeState(); err != nil {
		t.Fatal(err)
	}
	hello := u.HandshakeState.Hello
	hello.SessionId = make([]byte, 32)
	copy(hello.Raw[39:], hello.SessionId)
	hello.SessionId[0], hello.SessionId[1], hello.SessionId[2] = 25, 5, 16
	binary.BigEndian.PutUint32(hello.SessionId[4:], uint32(time.Now().Unix()))
	sid, _ := hex.DecodeString(shortId)
	copy(hello.SessionId[8:], sid)
	authKey, err := u.HandshakeState.State13.KeyShareKeys.Ecdhe.ECDH(serverPub)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := hkdf.New(sha256.New, authKey, hello.Random[:20], []byte("REALITY")).Read(authKey); err != nil {
		t.Fatal(err)
	}
	block, _ := aes.NewCipher(authKey)
	aead, _ := cipher.NewGCM(block)
	aead.Seal(hello.SessionId[:0], hello.Random[20:], hello.SessionId[:16], hello.Raw)
	copy(hello.Raw[39:], hello.SessionId)
	return append([]byte(nil), hello.Raw...)
}

// records wraps a handshake message into TLS records of at most size bytes each.
func records(msg []byte, size int) []byte {
	var out []byte
	for len(msg) > 0 {
		n := min(size, len(msg))
		out = append(out, 22, 3, 1, byte(n>>8), byte(n))
		out = append(out, msg[:n]...)
		msg = msg[n:]
	}
	return out
}

type rig struct {
	addr  string
	out   chan got
	keys  map[string]*ecdh.PrivateKey
	stats *counters
}

func newRig(t *testing.T, names ...string) *rig {
	t.Helper()
	r := &rig{out: make(chan got, 16), keys: map[string]*ecdh.PrivateKey{}}
	var conf strings.Builder
	conf.WriteString("# test brigades\n")
	for i, n := range names {
		k, _ := ecdh.X25519().GenerateKey(rand.Reader)
		r.keys[n] = k
		sids := "0123456789abcdef,ab"
		if i == 2 {
			sids = "-" // only the empty shortId
		}
		conf.WriteString(n + " " + base64.RawURLEncoding.EncodeToString(k.Bytes()) + " " + sids + " " + sink(t, n, r.out) + "  # target\n")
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
	return r
}

// send writes data (in chunks of chunk bytes, 0 = at once), half-closes, returns who answered and what it got.
func (r *rig) send(t *testing.T, data []byte, chunk int) got {
	t.Helper()
	c, err := net.Dial("tcp", r.addr)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if chunk <= 0 {
		chunk = len(data)
	}
	for p := 0; p < len(data); p += chunk {
		c.Write(data[p:min(p+chunk, len(data))])
		if chunk < len(data) {
			time.Sleep(time.Millisecond)
		}
	}
	c.(*net.TCPConn).CloseWrite()
	c.SetReadDeadline(time.Now().Add(5 * time.Second))
	answer, _ := io.ReadAll(c)
	select {
	case g := <-r.out:
		if g.name != string(answer) {
			t.Fatalf("answer %q from a connection that reached %q", answer, g.name)
		}
		return g
	case <-time.After(5 * time.Second):
		t.Fatal("nothing reached any target")
	}
	return got{}
}

func TestRoutesEachBrigade(t *testing.T) {
	r := newRig(t, "alpha", "beta", "gamma")
	fps := []utls.ClientHelloID{utls.HelloChrome_Auto, utls.HelloFirefox_Auto, utls.HelloIOS_Auto, utls.HelloSafari_Auto}
	sid := map[string]string{"alpha": "0123456789abcdef", "beta": "ab", "gamma": ""}
	for _, fp := range fps {
		for _, n := range []string{"alpha", "beta", "gamma"} {
			data := records(realityHello(t, fp, r.keys[n].PublicKey(), sid[n]), 16384)
			data = append(data, []byte("after the hello: application data")...)
			g := r.send(t, data, 0)
			if g.name != n {
				t.Fatalf("%s %s: routed to %s", fp.Client, n, g.name)
			}
			if !bytes.Equal(g.data, data) {
				t.Fatalf("%s %s: bytes changed on the way (%d sent, %d received)", fp.Client, n, len(data), len(g.data))
			}
		}
	}
	if l := r.stats.line(); !strings.Contains(l, "alpha=4 beta=4 gamma=4") || !strings.Contains(l, "fallback=0") {
		t.Fatalf("counters: %s", l)
	}
}

func TestSplitRecordsAndSlowWrites(t *testing.T) {
	r := newRig(t, "alpha", "beta")
	data := records(realityHello(t, utls.HelloChrome_Auto, r.keys["beta"].PublicKey(), "ab"), 100)
	if g := r.send(t, data, 7); g.name != "beta" || !bytes.Equal(g.data, data) {
		t.Fatalf("hello in %d-byte records, 7-byte writes: routed to %s, same bytes %v", 100, g.name, bytes.Equal(g.data, data))
	}
}

func TestFallbacks(t *testing.T) {
	r := newRig(t, "alpha", "beta")
	stranger, _ := ecdh.X25519().GenerateKey(rand.Reader)
	cases := map[string][]byte{
		"unknown key":      records(realityHello(t, utls.HelloChrome_Auto, stranger.PublicKey(), "ab"), 16384),
		"plain HTTP":       []byte("GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
		"truncated record": {22, 3, 1, 0, 200, 1, 0, 0},
	}
	for what, data := range cases {
		g := r.send(t, data, 0)
		if g.name != "fallback" || !bytes.Equal(g.data, data) {
			t.Fatalf("%s: routed to %s, same bytes %v", what, g.name, bytes.Equal(g.data, data))
		}
	}
}

// A shortId missing from our list (the keydesk added a user after brigades.conf was written) still reaches the
// brigade whose key opens the hello, and is counted as sid_stale; a known shortId on another brigade still wins.
func TestStaleShortIdRoutesByKey(t *testing.T) {
	r := newRig(t, "alpha", "beta")
	for what, sid := range map[string]string{"unknown shortId": "cd", "empty shortId": ""} {
		data := records(realityHello(t, utls.HelloChrome_Auto, r.keys["alpha"].PublicKey(), sid), 16384)
		if g := r.send(t, data, 0); g.name != "alpha" || !bytes.Equal(g.data, data) {
			t.Fatalf("%s: routed to %s, same bytes %v", what, g.name, bytes.Equal(g.data, data))
		}
	}
	data := records(realityHello(t, utls.HelloChrome_Auto, r.keys["beta"].PublicKey(), "ab"), 16384)
	if g := r.send(t, data, 0); g.name != "beta" {
		t.Fatalf("known shortId: routed to %s", g.name)
	}
	if l := r.stats.line(); !strings.Contains(l, "alpha=2 beta=1") || !strings.Contains(l, "sid_stale=2") || !strings.Contains(l, "fallback=0") {
		t.Fatalf("counters: %s", l)
	}
}

func TestHybridOnlyKeyShare(t *testing.T) {
	// A hello whose only key share is X25519MLKEM768: the X25519 half (last 32 bytes) is used.
	k, _ := ecdh.X25519().GenerateKey(rand.Reader)
	share := append(make([]byte, 1184), k.PublicKey().Bytes()...)
	ks := binary.BigEndian.AppendUint16(nil, groupMLKEM)
	ks = binary.BigEndian.AppendUint16(ks, uint16(len(share)))
	ks = append(ks, share...)
	ext := binary.BigEndian.AppendUint16(nil, extKeyShare)
	ext = binary.BigEndian.AppendUint16(ext, uint16(len(ks)+2))
	ext = binary.BigEndian.AppendUint16(ext, uint16(len(ks)))
	ext = append(ext, ks...)
	body := append([]byte{3, 3}, make([]byte, 32)...)
	body = append(body, 32)
	body = append(body, make([]byte, 32)...)
	body = append(body, 0, 2, 0x13, 0x01, 1, 0)
	body = binary.BigEndian.AppendUint16(body, uint16(len(ext)))
	body = append(body, ext...)
	msg := append([]byte{1, 0, byte(len(body) >> 8), byte(len(body))}, body...)
	h, err := parseHello(msg)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(h.x25519, k.PublicKey().Bytes()) {
		t.Fatal("X25519 half of the hybrid share not picked")
	}
}

func TestConfigErrors(t *testing.T) {
	k, _ := ecdh.X25519().GenerateKey(rand.Reader)
	key := base64.RawURLEncoding.EncodeToString(k.Bytes())
	bad := map[string]string{
		"three fields":  "a " + key + " ab\n",
		"bad key":       "a notakey ab 127.0.0.1:1\n",
		"odd shortId":   "a " + key + " abc 127.0.0.1:1\n",
		"long shortId":  "a " + key + " 0123456789abcdef01 127.0.0.1:1\n",
		"no port":       "a " + key + " ab 127.0.0.1\n",
		"duplicate":     "a " + key + " ab 127.0.0.1:1\na " + key + " ab 127.0.0.1:2\n",
		"only comments": "# nothing\n",
	}
	for what, text := range bad {
		p := filepath.Join(t.TempDir(), "c")
		os.WriteFile(p, []byte(text), 0o600)
		if _, err := loadConfig(p); err == nil {
			t.Fatalf("%s: accepted", what)
		}
	}
}

func BenchmarkMatch200(b *testing.B) {
	cfg := &config{}
	for i := 0; i < 200; i++ {
		k, _ := ecdh.X25519().GenerateKey(rand.Reader)
		cfg.brigades = append(cfg.brigades, &brigade{name: "b", key: k, shortIds: map[[8]byte]bool{{}: true}, target: "x:1"})
	}
	t := &testing.T{}
	msg := realityHello(t, utls.HelloChrome_Auto, cfg.brigades[199].key.PublicKey(), "")
	h, _ := parseHello(msg)
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if br, _, _ := match(cfg, msg, h, -1); br == nil {
			b.Fatal("no match")
		}
	}
}
