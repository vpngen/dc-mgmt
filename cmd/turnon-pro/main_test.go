package main

import (
	"errors"
	"strings"
	"testing"
)

const (
	b32   = "JNHCDRFKVJF3XDGM3XO53XO53U"
	buuid = "4b4e21c4-aaaa-4bbb-8ccc-dddddddddddd"
)

func TestParseArgsAndNodeCommand(t *testing.T) {
	for _, c := range []struct {
		args []string
		want string
		err  error
	}{
		{[]string{"-id", b32, "-state", "trial", "-until", "2026-12-29T13:00:00Z", "-on"}, "proon -id " + b32 + " -state trial -until 2026-12-29T13:00:00Z", nil},
		{[]string{"-id", b32, "-state", "paid", "-on"}, "proon -id " + b32 + " -state paid", nil},
		{[]string{"-id", b32, "-state", "paid", "-until", "2027-01-31", "-on"}, "proon -id " + b32 + " -state paid -until 2027-01-31T00:00:00Z", nil},
		{[]string{"-id", b32, "-state", "paid", "-until", "2027-01-31T10:00:00+03:00", "-on"}, "proon -id " + b32 + " -state paid -until 2027-01-31T07:00:00Z", nil},
		{[]string{"-uuid", buuid, "-state", "expired", "-off"}, "prooff -id " + b32 + " -state expired", nil},
		{[]string{"-id", b32, "-state", "paid", "-user", "994c1e8f-cce6-4a4d-b28c-57943b8822ec", "-on"}, "proon -id " + b32 + " -state paid -user 994c1e8f-cce6-4a4d-b28c-57943b8822ec", nil},
		{[]string{"-id", b32, "-state", "paid", "-user", "not-a-uuid", "-on"}, "", errInvalidArgs},
		{[]string{"-id", b32, "-off"}, "prooff -id " + b32, nil},
		{[]string{"-id", b32, "-on"}, "proon -id " + b32, nil},
		{[]string{"-id", b32, "-state", "expired", "-on"}, "", ErrBadState},
		{[]string{"-id", b32, "-state", "trial", "-off"}, "", ErrBadState},
		{[]string{"-id", b32, "-state", "gold; rm -rf /", "-on"}, "", ErrBadState},
		{[]string{"-id", b32, "-until", "tomorrow", "-on"}, "", ErrBadUntil},
		{[]string{"-id", b32, "-until", "2027-01-01", "-off"}, "", ErrBadUntil},
		{[]string{"-id", b32, "-on", "-off"}, "", ErrOnlyOneAction},
		{[]string{"-id", b32}, "", ErrOnlyOneAction},
		{[]string{"-id", b32, "-uuid", buuid, "-on"}, "", errInvalidArgs},
		{[]string{"-id", "not-base32!", "-on"}, "", nil},
	} {
		req, err := parseArgs(c.args)

		switch {
		case c.err != nil:
			if !errors.Is(err, c.err) {
				t.Errorf("%v: want %v, got %v", c.args, c.err, err)
			}
		case c.want == "":
			if err == nil {
				t.Errorf("%v: want an error", c.args)
			}
		default:
			if err != nil {
				t.Errorf("%v: %s", c.args, err)

				continue
			}

			if got := req.nodeCommand(); got != c.want {
				t.Errorf("%v:\n got %s\nwant %s", c.args, got, c.want)
			}

			if req.id != buuid {
				t.Errorf("%v: id %s", c.args, req.id)
			}

			if strings.ContainsAny(req.nodeCommand(), ";|&$`'\"\n") {
				t.Errorf("%v: shell metacharacters in %q", c.args, req.nodeCommand())
			}
		}
	}
}
