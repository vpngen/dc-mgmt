// reality-demux -- one TCP port in front of many brigades: reads the ClientHello, finds the brigade whose
// REALITY key opens the session id and forwards the connection unchanged to that brigade's own address.
// Nothing is decrypted beyond the 32-byte session id; no client address or key is ever logged.
package main

import (
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/signal"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

type counters struct {
	mu       sync.Mutex
	matched  map[string]uint64
	fallback uint64
	badHello uint64
	dialErr  uint64
	sidStale uint64            // matched by the key alone: the client's shortId is not in our list (stale brigades.conf)
	badKind  map[string]uint64 // why bad_hello: empty_eof, empty_timeout, not_tls_XX (first byte), partial, parse
}

func (c *counters) bad(kind string) {
	c.mu.Lock()
	c.badHello++
	if c.badKind == nil {
		c.badKind = map[string]uint64{}
	}
	if len(c.badKind) < 64 || c.badKind[kind] > 0 {
		c.badKind[kind]++
	}
	c.mu.Unlock()
}

// badClass names the reason a connection carried no usable ClientHello (no addresses, no payload beyond byte 0).
func badClass(raw []byte, err error) string {
	to := false
	if ne, ok := err.(net.Error); ok && ne.Timeout() {
		to = true
	}
	switch {
	case len(raw) == 0 && to:
		return "empty_timeout"
	case len(raw) == 0:
		return "empty_eof"
	case raw[0] != 22:
		return fmt.Sprintf("not_tls_%02x", raw[0])
	case to:
		return "partial_timeout"
	default:
		return "partial_eof"
	}
}

func (c *counters) add(name string) {
	c.mu.Lock()
	c.matched[name]++
	c.mu.Unlock()
}

func (c *counters) inc(p *uint64) {
	c.mu.Lock()
	*p++
	c.mu.Unlock()
}

// line returns the counters since the last call and resets them.
func (c *counters) line() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	names := make([]string, 0, len(c.matched))
	for n := range c.matched {
		names = append(names, n)
	}
	sort.Strings(names)
	var b strings.Builder
	b.WriteString("matched:")
	for _, n := range names {
		fmt.Fprintf(&b, " %s=%d", n, c.matched[n])
	}
	fmt.Fprintf(&b, "; fallback=%d bad_hello=%d dial_errors=%d sid_stale=%d", c.fallback, c.badHello, c.dialErr, c.sidStale)
	if len(c.badKind) > 0 {
		kinds := make([]string, 0, len(c.badKind))
		for k := range c.badKind {
			kinds = append(kinds, k)
		}
		sort.Slice(kinds, func(i, j int) bool { return c.badKind[kinds[i]] > c.badKind[kinds[j]] })
		b.WriteString(" (")
		for i, k := range kinds {
			if i == 6 {
				break
			}
			if i > 0 {
				b.WriteString(" ")
			}
			fmt.Fprintf(&b, "%s=%d", k, c.badKind[k])
		}
		b.WriteString(")")
	}
	c.matched = map[string]uint64{}
	c.badKind = map[string]uint64{}
	c.fallback, c.badHello, c.dialErr, c.sidStale = 0, 0, 0, 0
	return b.String()
}

type server struct {
	cfg         atomic.Pointer[config]
	fallback    string
	helloWait   time.Duration
	dialTimeout time.Duration
	stats       *counters
	sniMu       sync.Mutex
	sniLast     map[string]int
}

func (s *server) handle(c net.Conn) {
	defer c.Close()
	c.SetReadDeadline(time.Now().Add(s.helloWait))
	raw, msg, err := readClientHello(c)
	c.SetReadDeadline(time.Time{})
	target, name := s.fallback, ""
	if err != nil {
		s.stats.bad(badClass(raw, err))
		if len(raw) == 0 {
			return
		}
	} else if h, perr := parseHello(msg); perr != nil {
		s.stats.bad("parse")
	} else {
		cfg := s.cfg.Load()
		s.sniMu.Lock()
		first, ok := s.sniLast[h.sni]
		s.sniMu.Unlock()
		if !ok {
			first = -1
		}
		if b, i, keyOnly := match(cfg, msg, h, first); b != nil {
			target, name = b.target, b.name
			if keyOnly {
				s.stats.inc(&s.stats.sidStale)
			}
			s.sniMu.Lock()
			if len(s.sniLast) > 10000 {
				s.sniLast = map[string]int{}
			}
			s.sniLast[h.sni] = i
			s.sniMu.Unlock()
		}
	}
	if name == "" && err == nil {
		// no REALITY match: a browser opening the brigade's link page, or a probe; the brigade's own name decides
		if h, perr := parseHello(msg); perr == nil {
			if b := s.cfg.Load().byDomain[strings.ToLower(h.sni)]; b != nil {
				target, name = b.target, b.name+"/web"
			}
		}
		if name == "" {
			s.stats.inc(&s.stats.fallback)
		}
	}
	up, derr := net.DialTimeout("tcp", target, s.dialTimeout)
	if derr != nil {
		s.stats.inc(&s.stats.dialErr)
		return
	}
	defer up.Close()
	if name != "" {
		s.stats.add(name)
	}
	if _, err := up.Write(raw); err != nil {
		return
	}
	pipe(c, up)
}

// pipe copies both ways; when one side finishes sending, the other side's write half is closed.
func pipe(a, b net.Conn) {
	done := make(chan struct{}, 2)
	cp := func(dst, src net.Conn) {
		io.Copy(dst, src)
		if t, ok := dst.(*net.TCPConn); ok {
			t.CloseWrite()
		} else {
			dst.Close()
		}
		done <- struct{}{}
	}
	go cp(a, b)
	go cp(b, a)
	<-done
	<-done
}

func main() {
	listen := flag.String("listen", ":8443", "address to accept connections on")
	cfgPath := flag.String("config", "/etc/reality-demux/brigades.conf", "brigades: name private_key shortids target (root only)")
	fallback := flag.String("fallback", "www.google.com:443", "where unknown connections go (looks like a normal TLS site)")
	every := flag.Duration("stats-interval", 10*time.Minute, "how often to print counters to stderr")
	helloWait := flag.Duration("hello-timeout", 10*time.Second, "time allowed for the whole ClientHello")
	dialTimeout := flag.Duration("dial-timeout", 10*time.Second, "time allowed to connect to a brigade")
	listenHTTP := flag.String("listen-http", "", "also accept plain HTTP here and route it by Host to the brigade's port 80 (certificates, link redirects); empty = off")
	flag.Parse()
	log.SetFlags(log.LstdFlags | log.LUTC)

	cfg, err := loadConfig(*cfgPath)
	if err != nil {
		log.Fatalf("config %s: %v", *cfgPath, err)
	}
	if fi, err := os.Stat(*cfgPath); err == nil && fi.Mode().Perm()&0o077 != 0 {
		log.Printf("WARNING: %s is readable by others (%v): it holds private keys, chmod 600", *cfgPath, fi.Mode().Perm())
	}
	s := &server{fallback: *fallback, helloWait: *helloWait, dialTimeout: *dialTimeout,
		stats: &counters{matched: map[string]uint64{}}, sniLast: map[string]int{}}
	s.cfg.Store(cfg)
	log.Printf("loaded %d brigades from %s", len(cfg.brigades), *cfgPath)

	hup := make(chan os.Signal, 1)
	signal.Notify(hup, syscall.SIGHUP)
	go func() {
		for range hup {
			if c, err := loadConfig(*cfgPath); err != nil {
				log.Printf("reload failed, keeping %d brigades: %v", len(s.cfg.Load().brigades), err)
			} else {
				s.cfg.Store(c)
				s.sniMu.Lock()
				s.sniLast = map[string]int{}
				s.sniMu.Unlock()
				log.Printf("reloaded: %d brigades", len(c.brigades))
			}
		}
	}()
	go func() {
		for range time.Tick(*every) {
			log.Print(s.stats.line())
		}
	}()

	ln, err := net.Listen("tcp", *listen)
	if err != nil {
		log.Fatalf("listen %s: %v", *listen, err)
	}
	log.Printf("listening on %s, fallback %s", ln.Addr(), *fallback)
	if *listenHTTP != "" {
		hl, err := net.Listen("tcp", *listenHTTP)
		if err != nil {
			log.Fatalf("listen-http %s: %v", *listenHTTP, err)
		}
		log.Printf("http by Host on %s", hl.Addr())
		go s.serveWith(hl, s.handleHTTP)
	}
	s.serve(ln)
}

// handleHTTP routes plain HTTP by its Host header to port 80 of that brigade (Let's Encrypt HTTP-01 for the
// brigade's certificate, the http -> https redirect of its link page). Unknown hosts are closed.
func (s *server) handleHTTP(c net.Conn) {
	defer c.Close()
	c.SetReadDeadline(time.Now().Add(s.helloWait))
	raw, host := readHTTPHead(c)
	c.SetReadDeadline(time.Time{})
	b := s.cfg.Load().byDomain[host]
	if b == nil {
		s.stats.inc(&s.stats.fallback)
		return
	}
	h, _, _ := net.SplitHostPort(b.target)
	up, err := net.DialTimeout("tcp", net.JoinHostPort(h, "80"), s.dialTimeout)
	if err != nil {
		s.stats.inc(&s.stats.dialErr)
		return
	}
	defer up.Close()
	s.stats.add(b.name + "/http")
	if _, err := up.Write(raw); err != nil {
		return
	}
	pipe(c, up)
}

// readHTTPHead reads up to 8 KB until the end of the request head and returns the bytes and the Host (lower
// case, no port, no trailing dot); host is "" when there is none.
func readHTTPHead(r io.Reader) (raw []byte, host string) {
	buf := make([]byte, 0, 1024)
	tmp := make([]byte, 1024)
	for len(buf) < 8<<10 {
		n, err := r.Read(tmp)
		buf = append(buf, tmp[:n]...)
		if i := strings.Index(string(buf), "\r\n\r\n"); i >= 0 {
			for _, l := range strings.Split(string(buf[:i]), "\r\n")[1:] {
				if k, v, ok := strings.Cut(l, ":"); ok && strings.EqualFold(strings.TrimSpace(k), "host") {
					v = strings.TrimSpace(v)
					if hh, _, err := net.SplitHostPort(v); err == nil {
						v = hh
					}
					return buf, strings.ToLower(strings.TrimSuffix(v, "."))
				}
			}
			return buf, ""
		}
		if err != nil {
			return buf, ""
		}
	}
	return buf, ""
}

func (s *server) serve(ln net.Listener) { s.serveWith(ln, s.handle) }

func (s *server) serveWith(ln net.Listener, handle func(net.Conn)) {
	for {
		c, err := ln.Accept()
		if err != nil {
			if ne, ok := err.(net.Error); ok && ne.Timeout() {
				time.Sleep(100 * time.Millisecond)
				continue
			}
			if strings.Contains(err.Error(), "use of closed network connection") {
				return
			}
			log.Printf("accept: %v", err)
			time.Sleep(100 * time.Millisecond)
			continue
		}
		go handle(c)
	}
}
