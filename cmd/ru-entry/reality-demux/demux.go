package main

// The REALITY check below follows github.com/xtls/reality v0.0.0-20250516070713-4df2ec9a5b47 (tls.go, Server),
// the version Xray-core v25.5.16 on our endpoints is built with:
//   shared  = X25519(server private key, client X25519 key share)
//   authKey = HKDF-SHA256(secret = shared, salt = ClientHello.random[:20], info = "REALITY"), 32 bytes
//   AES-256-GCM open: nonce = random[20:32], ciphertext = session_id (32 bytes),
//                     additional data = the ClientHello handshake message with the session_id zeroed
//   plaintext[8:16] = shortId, compared as [8]byte against the configured shortIds (hex, zero padded); a shortId
//   missing from our list does not stop the match (see match), the brigade's xray decides.
// Key share: the first standalone X25519 (0x001d, 32 bytes) share, as the 2025-05 server takes it; when there
// is none, the X25519 half of X25519MLKEM768 (0x11ec, last 32 of 1216 bytes), as newer servers fall back to.
// Version and time in plaintext[0:8] are left to the brigade's own xray, which checks them again anyway.

import (
	"bufio"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdh"
	"crypto/hkdf"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
)

const (
	maxHello       = 16 << 10
	groupX25519    = 0x001d
	groupMLKEM     = 0x11ec
	mlkemHybridLen = 1184 + 32
	extServerName  = 0x0000
	extSupportVers = 0x002b
	extKeyShare    = 0x0033
)

type brigade struct {
	name     string
	key      *ecdh.PrivateKey
	shortIds map[[8]byte]bool
	target   string
	domains  []string
}

type config struct {
	brigades []*brigade
	byDomain map[string]*brigade // plain TLS (link page) and HTTP (certificates) go by the brigade's own domain
}

// loadConfig reads "name private_key_base64url shortid1,shortid2 target_host:port [domain1,domain2]" lines.
// A shortId list of "-" means only the empty shortId; an empty item in the list ("ab12,") also allows it.
// The optional domains are the brigade's own names: a connection without a REALITY match whose SNI (or HTTP
// Host) is one of them goes to the brigade too, so its link page and certificate renewal keep working.
func loadConfig(path string) (*config, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	cfg := &config{byDomain: map[string]*brigade{}}
	names := map[string]bool{}
	sc := bufio.NewScanner(f)
	n := 0
	for sc.Scan() {
		n++
		line := strings.TrimSpace(sc.Text())
		if i := strings.IndexByte(line, '#'); i >= 0 {
			line = strings.TrimSpace(line[:i])
		}
		if line == "" {
			continue
		}
		f := strings.Fields(line)
		if len(f) != 4 && len(f) != 5 {
			return nil, fmt.Errorf("line %d: want 4 or 5 fields (name key shortids target [domains]), got %d", n, len(f))
		}
		b, err := parseBrigade(f[0], f[1], f[2], f[3])
		if err != nil {
			return nil, fmt.Errorf("line %d (%s): %v", n, f[0], err)
		}
		if names[b.name] {
			return nil, fmt.Errorf("line %d: duplicate name %s", n, b.name)
		}
		names[b.name] = true
		if len(f) == 5 {
			for _, d := range strings.Split(f[4], ",") {
				d = strings.ToLower(strings.TrimSuffix(d, "."))
				if d == "" {
					continue
				}
				if o := cfg.byDomain[d]; o != nil {
					return nil, fmt.Errorf("line %d: domain %s already belongs to %s", n, d, o.name)
				}
				cfg.byDomain[d] = b
				b.domains = append(b.domains, d)
			}
		}
		cfg.brigades = append(cfg.brigades, b)
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	if len(cfg.brigades) == 0 {
		return nil, errors.New("no brigades in config")
	}
	return cfg, nil
}

func parseBrigade(name, key, sids, target string) (*brigade, error) {
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(key, "="))
	if err != nil {
		if raw, err = base64.StdEncoding.DecodeString(key); err != nil {
			return nil, fmt.Errorf("private key: not base64: %v", err)
		}
	}
	priv, err := ecdh.X25519().NewPrivateKey(raw)
	if err != nil {
		return nil, fmt.Errorf("private key: %v", err)
	}
	b := &brigade{name: name, key: priv, shortIds: map[[8]byte]bool{}, target: target}
	items := strings.Split(sids, ",")
	if sids == "-" {
		items = []string{""}
	}
	for _, s := range items {
		if len(s) > 16 || len(s)%2 != 0 {
			return nil, fmt.Errorf("shortId %q: want 0-16 hex digits, even length", s)
		}
		v, err := hex.DecodeString(s)
		if err != nil {
			return nil, fmt.Errorf("shortId %q: %v", s, err)
		}
		var id [8]byte
		copy(id[:], v)
		b.shortIds[id] = true
	}
	if _, _, err := net.SplitHostPort(target); err != nil {
		return nil, fmt.Errorf("target %q: %v", target, err)
	}
	return b, nil
}

// readClientHello reads TLS records from r until one whole handshake message is buffered.
// It returns every byte read (to forward unchanged) and, if it was a ClientHello, the handshake message.
func readClientHello(r io.Reader) (raw, hello []byte, err error) {
	var hs []byte
	hdr := make([]byte, 5)
	for {
		if _, err = io.ReadFull(r, hdr); err != nil {
			return raw, nil, err
		}
		raw = append(raw, hdr...)
		if hdr[0] != 22 {
			return raw, nil, errors.New("not a handshake record")
		}
		n := int(binary.BigEndian.Uint16(hdr[3:5]))
		if n == 0 || len(raw)+n > maxHello {
			return raw, nil, errors.New("record length out of range")
		}
		start := len(raw)
		raw = append(raw, make([]byte, n)...)
		if k, err := io.ReadFull(r, raw[start:]); err != nil {
			return raw[:start+k], nil, err
		}
		hs = append(hs, raw[start:]...)
		if len(hs) >= 4 {
			if hs[0] != 1 {
				return raw, nil, errors.New("first handshake message is not a ClientHello")
			}
			want := 4 + (int(hs[1])<<16 | int(hs[2])<<8 | int(hs[3]))
			if want > maxHello {
				return raw, nil, errors.New("ClientHello too long")
			}
			if len(hs) >= want {
				return raw, hs[:want], nil
			}
		}
	}
}

type helloInfo struct {
	random    []byte
	sessionId []byte
	sidOffset int
	x25519    []byte
	sni       string
	tls13     bool
}

// parseHello walks a ClientHello handshake message (starting with the type byte).
func parseHello(m []byte) (*helloInfo, error) {
	h := &helloInfo{}
	p := 4
	need := func(n int) error {
		if p+n > len(m) {
			return errors.New("truncated ClientHello")
		}
		return nil
	}
	if err := need(2 + 32 + 1); err != nil {
		return nil, err
	}
	p += 2
	h.random = m[p : p+32]
	p += 32
	sl := int(m[p])
	p++
	if err := need(sl); err != nil {
		return nil, err
	}
	h.sidOffset = p
	h.sessionId = m[p : p+sl]
	p += sl
	if err := need(2); err != nil {
		return nil, err
	}
	p += 2 + int(binary.BigEndian.Uint16(m[p:]))
	if err := need(1); err != nil {
		return nil, err
	}
	p += 1 + int(m[p])
	if p == len(m) {
		return h, nil
	}
	if err := need(2); err != nil {
		return nil, err
	}
	end := p + 2 + int(binary.BigEndian.Uint16(m[p:]))
	p += 2
	if end > len(m) {
		return nil, errors.New("truncated extensions")
	}
	var hybrid []byte
	for p+4 <= end {
		typ := binary.BigEndian.Uint16(m[p:])
		l := int(binary.BigEndian.Uint16(m[p+2:]))
		p += 4
		if p+l > end {
			return nil, errors.New("truncated extension")
		}
		e := m[p : p+l]
		p += l
		switch typ {
		case extServerName:
			// list length(2), name type(1) = 0, name length(2), name
			if len(e) >= 5 && e[2] == 0 {
				nl := int(binary.BigEndian.Uint16(e[3:]))
				if 5+nl <= len(e) {
					h.sni = string(e[5 : 5+nl])
				}
			}
		case extSupportVers:
			if len(e) >= 1 {
				vl := int(e[0])
				for i := 1; i+1 < len(e) && i < 1+vl; i += 2 {
					if e[i] == 0x03 && e[i+1] == 0x04 {
						h.tls13 = true
					}
				}
			}
		case extKeyShare:
			if len(e) < 2 {
				break
			}
			q, ke := 2, 2+int(binary.BigEndian.Uint16(e))
			if ke > len(e) {
				ke = len(e)
			}
			for q+4 <= ke {
				g := binary.BigEndian.Uint16(e[q:])
				kl := int(binary.BigEndian.Uint16(e[q+2:]))
				q += 4
				if q+kl > ke {
					break
				}
				k := e[q : q+kl]
				q += kl
				if g == groupX25519 && kl == 32 && h.x25519 == nil {
					h.x25519 = k
				}
				if g == groupMLKEM && kl == mlkemHybridLen && hybrid == nil {
					hybrid = k[kl-32:]
				}
			}
		}
	}
	if h.x25519 == nil {
		h.x25519 = hybrid
	}
	return h, nil
}

// match returns the brigade whose REALITY key opens the session id, trying index first (if >= 0).
// A brigade whose shortIds also hold the client's shortId wins. When the key opens but the shortId is not in our
// copy of the list (keyOnly), the brigade is still chosen: its key alone identifies it, our list goes stale the
// moment the keydesk adds a user (bot /restore = new brigadier shortId, 14.12 VGSP-3750), and the brigade's own
// xray checks the shortId again anyway.
func match(cfg *config, m []byte, h *helloInfo, first int) (b *brigade, idx int, keyOnly bool) {
	if !h.tls13 || len(h.sessionId) != 32 || h.x25519 == nil {
		return nil, -1, false
	}
	pub, err := ecdh.X25519().NewPublicKey(h.x25519)
	if err != nil {
		return nil, -1, false
	}
	ad := make([]byte, len(m))
	copy(ad, m)
	clear(ad[h.sidOffset : h.sidOffset+32])
	// try reports whether brigade i's key opens the session id, and whether the shortId is in its list
	try := func(i int) (opened, sidKnown bool) {
		b := cfg.brigades[i]
		shared, err := b.key.ECDH(pub)
		if err != nil {
			return false, false
		}
		authKey, err := hkdf.Key(sha256.New, shared, h.random[:20], "REALITY", 32)
		if err != nil {
			return false, false
		}
		block, _ := aes.NewCipher(authKey)
		aead, _ := cipher.NewGCM(block)
		plain, err := aead.Open(nil, h.random[20:], h.sessionId, ad)
		if err != nil {
			return false, false
		}
		var sid [8]byte
		copy(sid[:], plain[8:16])
		return true, b.shortIds[sid]
	}
	keyIdx := -1
	if first >= 0 && first < len(cfg.brigades) {
		if opened, known := try(first); known {
			return cfg.brigades[first], first, false
		} else if opened {
			keyIdx = first
		}
	}
	for i := range cfg.brigades {
		if i == first {
			continue
		}
		if opened, known := try(i); known {
			return cfg.brigades[i], i, false
		} else if opened && keyIdx < 0 {
			keyIdx = i
		}
	}
	if keyIdx >= 0 {
		return cfg.brigades[keyIdx], keyIdx, true
	}
	return nil, -1, false
}
