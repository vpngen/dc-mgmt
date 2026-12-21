package main

import (
	"testing"

	"github.com/google/uuid"
)

func TestArgsAndAnswers(t *testing.T) {
	a, b := uuid.New(), uuid.New()

	ids, chunked, err := parseArgs([]string{"-uuid", a.String(), "-uuid", b.String(), "-ch"})
	if err != nil || len(ids) != 2 || ids[0] != a || ids[1] != b || !chunked {
		t.Fatalf("parse: %v %v %v", ids, chunked, err)
	}

	for _, bad := range [][]string{{}, {"-uuid", "x"}, {"-uuid", a.String(), "extra"}} {
		if _, _, err := parseArgs(bad); err == nil {
			t.Fatalf("%v must fail", bad)
		}
	}

	if cmd := nodeCommand([]string{"ZZZ", "AAA"}); cmd != "prorequests -id AAA -id ZZZ" {
		t.Fatalf("node command: %q", cmd)
	}

	reqs, err := parseNodeAnswer([]byte(`{"code":200,"status":"ok","requests":[{"brigade_id":"AAA","kind":"basic","request_id":"r-1","created_at":"2026-12-21T15:00:00Z"}]}`+"\n"), "10.30.5.24")
	if err != nil || len(reqs) != 1 || reqs[0].ControlIP != "10.30.5.24" || reqs[0].Kind != "basic" {
		t.Fatalf("node answer: %+v %v", reqs, err)
	}

	if _, err := parseNodeAnswer([]byte(`{"code":500,"status":"error"}`), "x"); err == nil {
		t.Fatal("a failing node must be an error")
	}
}
