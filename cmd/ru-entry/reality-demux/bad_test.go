package main

import (
	"strings"
	"testing"
)

// TestBadHelloKinds: connections without a usable ClientHello are counted by reason, and still go where they went.
func TestBadHelloKinds(t *testing.T) {
	r := newRig(t, "alpha")
	r.send(t, []byte("GET / HTTP/1.1\r\nHost: x\r\n\r\n"), 0)
	r.send(t, []byte{22, 3, 1, 0, 200, 1, 0, 0}, 0)
	line := r.stats.line()
	for _, want := range []string{"bad_hello=2", "not_tls_47=1", "partial_eof=1"} {
		if !strings.Contains(line, want) {
			t.Fatalf("want %s in %q", want, line)
		}
	}
	if strings.Contains(r.stats.line(), "not_tls") {
		t.Fatal("kinds not reset after line()")
	}
}
