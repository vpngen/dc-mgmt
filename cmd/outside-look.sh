#!/bin/sh
# outside-look.sh -- what a stranger (a censor's prober) sees on the addresses of one endpoint.
#
# node-tls-check looks from inside the node; this looks from the outside, the way RKN's scanners do,
# for a handful of addresses: every slot of the endpoint that carries a brigade plus one empty address
# of the same pair, at most MAX (4, hard cap 5) addresses. Per address, one connection each:
#   t443    TCP connect to :443 (open / closed / timeout)
#   nosni   TLS without a name           a real site answers with some certificate
#   rand    TLS with a random name       F36: Reality hands it to its dest -> a real site's answer;
#                                        "alert internal error" = the home-made-proxy tell
#   google  TLS with www.google.com      the disguise: Google's certificate must come back
#   domain  TLS with the brigade domain  its Let's Encrypt certificate (by design: the vgc links)
#   http    GET / on :80                 status, Server header, Location
#   ss      64 random bytes to the SS port: how the server reacts to a wrong key. "held" (waits for
#           more) or a late close is what a real server does; an instant close / reset after a fixed
#           number of bytes is the classic Shadowsocks tell that probers use
# Empty address: everything should time out (nothing there), like any unused address of a hoster.
#
# Read-only. Run as vgadmin on the head node:   ./outside-look.sh 10.30.5.5
# One ssh to the endpoint (internal) reads the slot list; the probes go from the head node to our own
# addresses, one at a time, 1 s apart: <= 5 addresses x 7 connections.
EP=${1:?usage: outside-look.sh <endpoint> (e.g. 10.30.5.5)}
MAX=${MAX:-4}
[ "$MAX" -ge 1 ] && [ "$MAX" -le 5 ] || { echo "MAX must be 1..5 (abuse rule: a handful of addresses only)" >&2; exit 2; }
echo "$EP" | grep -qE '^10\.30\.[0-9]+\.[0-9]+$' || { echo "not an endpoint address: $EP" >&2; exit 2; }
KEY=${KEY:-$HOME/.ssh/id_ecdsa.preprod}

# wgN  address  ss-port  domain  live|empty   (the domain is the CN of the slot's certificate)
list=$(ssh -i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=8 "ubuntu@$EP" 'sudo sh -s' <<'REMOTE'
for e in /etc/wg-quick-ns.env.wg*; do
	[ -f "$e" ] || continue
	n=${e##*.}; ip=$(sed -n 's/^EXT_IP=//p' "$e" | head -n 1); p=$(sed -n 's/^OUTLINE_SS_PORT=//p' "$e" | head -n 1)
	d=$(openssl x509 -noout -subject -in "/etc/dehydrated/certs/$n/fullchain.pem" 2> /dev/null | sed -n 's/.*CN *= *//p')
	[ -f "/opt/xray-$n/config.json" ] && b=live || b=empty
	echo "$n ${ip:--} ${p:-0} ${d:--} $b"
done
REMOTE
) || { echo "ssh to $EP failed" >&2; exit 1; }
targets=$(echo "$list" | awk '$5 == "live" && $2 != "-"' | head -n "$MAX")
k=$(echo "$targets" | grep -c .)
if [ "$k" -lt "$MAX" ]; then
	# one address of this pair with no brigade at all, never a seat identity (198.18.0.0/15)
	free=$(psql -d vgrealm -X -At -c "SELECT host(e.endpoint_ipv4) FROM pairs.pairs_endpoints_ipv4 e JOIN pairs.pairs p ON p.pair_id = e.pair_id WHERE host(p.control_ip + 1) = '$EP' AND NOT e.endpoint_ipv4 << '198.18.0.0/15' AND NOT EXISTS (SELECT 1 FROM brigades.brigades b WHERE b.endpoint_ipv4 = e.endpoint_ipv4) ORDER BY e.endpoint_ipv4 DESC LIMIT 1" 2> /dev/null)
	[ -n "$free" ] && targets=$(printf '%s\n%s\n' "$targets" "- $free 0 - empty" | grep .)
fi
[ -n "$targets" ] || { echo "nothing to look at on $EP"; exit 0; }

tls() { # $1 address, $2 name ("" = no name)
	if [ -n "$2" ]; then o="-servername $2"; else o="-noservername"; fi
	r=$(timeout 8 openssl s_client -connect "$1:443" $o < /dev/null 2>&1)
	cn=$(printf '%s\n' "$r" | openssl x509 -noout -subject 2> /dev/null | sed -n 's/.*CN *= *//p')
	if [ -n "$cn" ]; then echo "cert:$cn"; return; fi
	a=$(printf '%s\n' "$r" | grep -o -m 1 -E 'alert number [0-9]+|alert [a-z ]*[a-z]|Connection refused|Connection timed out|No route to host' | head -n 1)
	echo "${a:-no_cert}" | tr ' ' '_'
}
http() {
	h=$(curl -s -m 6 -o /dev/null -D - "http://$1/" 2> /dev/null | tr -d '\r')
	[ -n "$h" ] || { echo "none"; return; }
	echo "$(echo "$h" | awk 'NR == 1 {print $2}') server=$(echo "$h" | sed -n 's/^[Ss]erver: //p' | head -n 1 | tr ' ' '_') loc=$(echo "$h" | sed -n 's/^[Ll]ocation: //p' | head -n 1)"
}
ssprobe() { # $1 address, $2 port
	[ "$2" -gt 0 ] 2> /dev/null || { echo "-"; return; }
	python3 - "$1" "$2" <<'PY' 2> /dev/null || echo "no_python"
import os, socket, sys, time
try:
    s = socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=5)
except Exception as e:
    print("no_connect"); sys.exit(0)
s.settimeout(15); s.sendall(os.urandom(64)); t = time.time()
try:
    d = s.recv(100); r = "closed" if not d else "data"
except socket.timeout:
    r = "held"
except ConnectionResetError:
    r = "reset"
print("%s_after_%.0fs" % (r, time.time() - t))
PY
}
rnd=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')

echo "== outside look at $EP from $(hostname) $(date -u +%FT%TZ)"
echo "$targets" | while read -r n ip port dom kind; do
	nc -z -w 5 "$ip" 443 2> /dev/null && t=open || t=closed_or_timeout; sleep 1
	a=$(tls "$ip" ""); sleep 1
	b=$(tls "$ip" "www.$rnd.com"); sleep 1
	c=$(tls "$ip" "www.google.com"); sleep 1
	if [ "$dom" != "-" ]; then d=$(tls "$ip" "$dom"); sleep 1; else d=-; fi
	h=$(http "$ip"); sleep 1
	s=$(ssprobe "$ip" "$port")
	printf '%s %s (%s, %s)\n   t443=%s\n   nosni=%s\n   rand=%s\n   google=%s\n   domain=%s\n   http=%s\n   ss=%s\n' \
		"$ip" "$n" "$kind" "$dom" "$t" "$a" "$b" "$c" "$d" "$h" "$s"
	sleep 1
done
