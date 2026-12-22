#!/bin/sh
# check-decoy-handshake.sh -- does the Reality disguise handshake complete on every brigade address?
#
# A VLESS client sends a TLS ClientHello with a decoy SNI; xray (Reality) mirrors that handshake
# with its `dest` (the slot's own nginx on classic nodes, the secondary's nginx on a shared seat).
# If dest cannot serve a certificate for the decoy name (the /etc/dehydrated/certs/<name> links of
# the node point at a brigade without fullchain.pem -- F14, incident I1 on 10.30.34.43), every VLESS
# user of the node gets "alert internal error (80)" and a timeout, while xray/nginx are active, the
# config validates and the monitor's TCP-connect verdict stays "reachable". Nothing we have checks
# this; this does. One plain `openssl s_client` per address with SNI www.google.com (wg_add puts it
# into every brigade's serverNames): a certificate back = the chain works; "alert 80" = broken node.
#
# DEFAULT = LOCAL (F32): one ssh per endpoint node; the handshake runs INSIDE each slot's namespace
# against the slot's own public address, so no connection ever crosses a provider's network. The
# first run (05.11) probed 10,400 addresses from the head node in six minutes and Hetzner filed a
# netscan abuse report for the head node. Never do that again: `-remote` exists for a handful of
# addresses only and refuses more than 50.
#
# Run from the head node, as vgadmin (ssh key to the endpoints) -- the brigade list comes from the DB,
# so as vgadmin it needs `psql -d vgrealm` to work (it does), or run as vgmigr with KEY=~vgadmin's key.
#   ./check-decoy-handshake.sh                 every endpoint with main brigades, 8 nodes at a time
#   ./check-decoy-handshake.sh -srv 34,37      only servers 10.30.34 and 10.30.37
#   ./check-decoy-handshake.sh -remote -addr 82.115.28.58   one address from the head node (<= 50)
#   -sni <name> (www.google.com)   -p <parallel nodes|addresses> (8 local / 40 remote)   -t <s> (10)
# Output: ~/tmp/decoy-handshake-<ts>.tsv (address domain control result) + a summary by server and
# the list of broken control nodes (= endpoint node control+1).
#
# Results: OK:<CN of the cert served> | ALERT80 (broken dest/cert links) | ALERT:<n> (other TLS alert)
#          | REFUSED | TIMEOUT (nothing on :443 or path dead -- a different problem) | ERR
#          | NODE_UNREACHABLE (local mode: ssh to the endpoint failed)
# Fix for ALERT80 nodes: relink the decoy names to a directory with fullchain.pem (ISSUES.md I1),
# no restarts.

DBNAME=${DBNAME:-vgrealm}
SNI="www.google.com"; PAR=""; TMO=10; SRV=""; ADDR=""; REMOTE=""
KEY=${KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
while [ $# -gt 0 ]; do
	case "$1" in
		-remote) REMOTE=1; shift ;;
		-srv)  SRV="$2"; shift 2 ;;
		-addr) ADDR="$2"; shift 2 ;;
		-sni)  SNI="$2"; shift 2 ;;
		-p)    PAR="$2"; shift 2 ;;
		-t)    TMO="$2"; shift 2 ;;
		*) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
	esac
done
TS=$(date -u +%Y%m%d-%H%M); OUT="${HOME}/tmp/decoy-handshake-${TS}.tsv"; mkdir -p "${HOME}/tmp"
W=$(mktemp -d)
[ -n "${PAR}" ] || PAR=$( [ -n "${REMOTE}" ] && echo 40 || echo 8 )

if [ -n "${ADDR}" ]; then
	printf '%s\t-\t-\n' "${ADDR}" > "${W}/rows"
else
	cond=""
	[ -n "${SRV}" ] && cond="AND split_part(host(p.control_ip), '.', 3)::int = ANY('{${SRV}}')"
	# On a two-seat server the second brigade's endpoint_ipv4 is its identity (198.18.0.0/15,
	# not routable); pairs.shared_seats says which public address really serves it.
	if [ "$(psql -d "${DBNAME}" -X -q -t -A -c "SELECT to_regclass('pairs.shared_seats') IS NOT NULL")" = "t" ]; then
		addr="coalesce(ss.public_ipv4, b.endpoint_ipv4)"
		join="LEFT JOIN pairs.shared_seats ss ON ss.identity_ipv4 = b.endpoint_ipv4"
	else
		addr="b.endpoint_ipv4"; join=""
	fi
	psql -d "${DBNAME}" -X -q -t -A -F"$(printf '\t')" -c "
	SELECT host(${addr}), coalesce(nullif(b.domain_name, ''), '-'), host(p.control_ip)
	FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id ${join}
	WHERE b.main AND b.endpoint_ipv4 IS NOT NULL ${cond}
	ORDER BY p.control_ip, 1;" > "${W}/rows" || { echo "db query failed" >&2; exit 1; }
fi
n=$(wc -l < "${W}/rows")
echo "$(date -u +%T) ${n} addresses, sni ${SNI}, ${PAR} parallel, ${TMO}s each -> ${OUT}"

# one handshake per line of rows: "addr domain control" -> "addr domain control result"
# classify() is shared by both modes; it reads an openssl transcript on stdin
cat > "${W}/classify.sh" <<'EOS'
res=$(cat)
cn=$(printf '%s' "${res}" | sed -n 's/^subject=.*CN *= *\([^,/]*\).*/\1/p' | head -n 1)
if [ -n "${cn}" ]; then echo "OK:${cn}"
elif printf '%s' "${res}" | grep -q "alert internal error\|alert number 80"; then echo "ALERT80"
elif printf '%s' "${res}" | grep -q "alert number"; then echo "ALERT:$(printf '%s' "${res}" | sed -n 's/.*alert number \([0-9]*\).*/\1/p' | head -n 1)"
elif printf '%s' "${res}" | grep -qi "connection refused"; then echo "REFUSED"
elif [ -z "${res}" ] || printf '%s' "${res}" | grep -qi "connect:errno\|timed out\|Connection timed out"; then echo "TIMEOUT"
else echo "ERR"; fi
EOS

if [ -n "${REMOTE}" ]; then
	[ "${n}" -le 50 ] || { echo "refusing: ${n} addresses from the head node looks like a port scan to its provider (F32); use the local mode" >&2; rm -rf "${W}"; exit 2; }
	export SNI TMO W
	cat > "${W}/one.sh" <<'EOS'
#!/bin/sh
addr=$1; dom=$2; ctl=$3
r=$(timeout "${TMO}" openssl s_client -connect "${addr}:443" -servername "${SNI}" </dev/null 2>&1 | sh "${W}/classify.sh")
printf '%s\t%s\t%s\t%s\n' "${addr}" "${dom}" "${ctl}" "${r}"
EOS
	chmod +x "${W}/one.sh"
	tr '\t' ' ' < "${W}/rows" | xargs -P "${PAR}" -L 1 "${W}/one.sh" > "${OUT}.part" 2>/dev/null
else
	# LOCAL: one ssh per endpoint node (control + 1); inside each slot namespace, handshake to the
	# slot's own public address (PUBLIC_IP on a seat, else EXT_IP). Domain names are joined from the
	# DB rows afterwards. Node unreachable -> one NODE_UNREACHABLE row per brigade of that node.
	awk -F'\t' '{ print $3 }' "${W}/rows" | sort -u | awk -F. '{ printf "%s.%s.%s.%d %s\n", $1, $2, $3, $4 + 1, $0 }' > "${W}/nodes"
	echo "$(date -u +%T) ${n} brigades on $(wc -l < "${W}/nodes") endpoint nodes, ${PAR} nodes at a time (local probes)"
	export SNI TMO W KEY
	cat > "${W}/node.sh" <<'EOS'
#!/bin/sh
ep=$1; ctl=$2
out=$(timeout 300 ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -i "${KEY}" "ubuntu@${ep}" "sudo SNI='${SNI}' TMO='${TMO}' sh -s" 2>/dev/null <<'EOR'
for f in /etc/wg-quick-ns.env.wg*; do
  [ -f "$f" ] || continue; n=${f##*.}
  pub=$(sed -n 's/^PUBLIC_IP=//p' "$f"); ext=$(sed -n 's/^EXT_IP=//p' "$f" | cut -d/ -f1); a=${pub:-$ext}
  [ -n "$a" ] || continue
  printf '%s\t' "$a"
  ip netns exec "ns$n" timeout "$TMO" openssl s_client -connect "$a:443" -servername "$SNI" </dev/null 2>&1 | tr '\n' '\r'
  printf '\n'
done
EOR
)
if [ -z "${out}" ]; then grep -F "	${ctl}" "${W}/rows" | awk -F'\t' '{ printf "%s\t%s\t%s\tNODE_UNREACHABLE\n", $1, $2, $3 }'; exit 0; fi
printf '%s\n' "${out}" | while IFS="$(printf '\t')" read -r addr transcript; do
  r=$(printf '%s' "${transcript}" | tr '\r' '\n' | sh "${W}/classify.sh")
  printf '%s\t%s\t%s\n' "${addr}" "${ctl}" "${r}"
done
EOS
	chmod +x "${W}/node.sh"
	xargs -P "${PAR}" -L 1 "${W}/node.sh" < "${W}/nodes" > "${W}/local" 2>/dev/null
	# join domains: rows (addr dom ctl) x local (addr ctl result) on addr+ctl; a probed address with
	# no brigade row (free slot) is kept with domain '-'
	awk -F'\t' 'NR == FNR { d[$1 "\t" $3] = $2; next } { k = $1 "\t" $2; printf "%s\t%s\t%s\t%s\n", $1, (k in d ? d[k] : "-"), $2, $3 }' "${W}/rows" "${W}/local" > "${OUT}.part"
fi
mv "${OUT}.part" "${OUT}"; rm -rf "${W}"

echo "$(date -u +%T) done: $(wc -l < "${OUT}") results"
echo "== by server (control /24): ok / alert80 / other"
awk -F'\t' '{ split($3, c, "."); s = c[3]; n[s]++; if ($4 ~ /^OK/) ok[s]++; else if ($4 == "ALERT80") a[s]++; else o[s]++ }
	END { for (s in n) printf "  10.30.%-4s %5d  ok %5d  alert80 %5d  other %5d\n", s, n[s], ok[s], a[s], o[s] }' "${OUT}" | sort -t. -k3 -n
echo "== broken nodes (control -> endpoint = control+1), ALERT80 count:"
awk -F'\t' '$4 == "ALERT80" { c[$3]++ } END { for (k in c) print "  " k, c[k] }' "${OUT}" | sort -t. -k3,3n -k4,4n
echo "== other failures by kind:"
awk -F'\t' '$4 !~ /^OK/ && $4 != "ALERT80" { c[$4]++ } END { for (k in c) print "  " k, c[k] }' "${OUT}" | sort
bad=$(awk -F'\t' '$4 == "ALERT80"' "${OUT}" | wc -l)
echo "ALERT80 total: ${bad} (list: awk -F'\\t' '\$4 == \"ALERT80\"' ${OUT})"
[ "${bad}" -eq 0 ]
