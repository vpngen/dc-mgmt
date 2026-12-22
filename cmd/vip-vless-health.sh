#!/bin/sh
# vip-vless-health.sh -- is VLESS really working on the VIP servers, and do TLS handshakes complete? (read-only)
#
# Why (18.12): the VIP brigades went DIRECT on 16.12 (472 off the UFO entry). hotmiljan (case 183) showed the
# pattern the monitor cannot see: the address is "reachable 7/7", xray is active, the key is right, yet almost
# nobody logs in, and the few connections that arrive carry a ClientHello (~1.5 KB) and never get our reply
# acknowledged = the handshake is cut on the way. This looks at every slot of the VIP servers from the inside.
#
# Per slot (one ssh per endpoint, everything measured inside the slot's own namespace):
#   xray      systemctl is-active xray-ns@wgN
#   clients   VLESS clients in config.json
#   u1h/u24h  distinct users with a successful Reality login (authdb.log) in the last 1 h / 24 h
#   conns     established external TCP connections on :443 now
#   stuck     of those: client sent >= 200 bytes (a ClientHello) but has acknowledged nothing of ours
#             (bytes_acked <= 1) = our ServerHello never arrived; a few are normal (in flight), many = DPI cut
#   synrecv   half-open :443 connections (our SYN-ACK unanswered)
#   decoy     one openssl s_client to the slot's own address with SNI www.google.com, from inside its namespace:
#             OK = the Reality disguise handshake completes; ALERT80 = broken dest/cert links (F14); NONE = no reply;
#             NOSSL = no openssl on the endpoint (nothing tested); SKIP = DECOY=0
#   entry     established :443 connections that come from our own RU entries / the demuxer (171.22.136.0/24,
#             45.9.16.0/24, 5.39.184.92) - counted apart, never in conns/stuck, which are direct users only
#
# Run as root on the head node, inside screen (~5-10 min for ~110 endpoints, 4 at a time):
#   sh vip-vless-health.sh                    servers 5, 69, 67 (VIP pairs .36-.66 only) and 6 (Swify)
#   SRV="5 69" sh vip-vless-health.sh         only these servers
#   SRV="66 70" DECOY=0 sh vip-vless-health.sh  any server; DECOY=0 skips the openssl test (no connection leaves)
# Output: $OUT/slots.tsv (one line per slot, with the domain), summary on stdout. OUT=/root/vip-health/<MMDD-HHMM>.
# Network: one ssh per endpoint (internal 10.30.x), 4 in parallel. The decoy check makes ONE TLS connection per slot,
# from that slot's own address to itself; xray forwards it to its dest (www.google.com:443), so per slot one
# connection reaches Google from a different source address - ~400 in total, spread over ~110 hosts and minutes.
set -u
SRV=${SRV:-"5 69 67 6"}
DECOY=${DECOY:-1}
OUT=${OUT:-/root/vip-health/$(date -u +%m%d-%H%M)}; mkdir -p "$OUT"
KEY=${KEY:-/home/vgadmin/.ssh/id_ecdsa.preprod}
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
S1=$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M); S24=$(date -u -d '-24 hours' +%Y-%m-%dT%H:%M)
q() { sudo -u vgmigr psql -d vgrealm -X -At -F'	' -c "$1" < /dev/null; }

cond=""
for s in $SRV; do
	if [ "$s" = 67 ]; then c="(p.control_ip BETWEEN '10.30.67.36' AND '10.30.67.66')"
	else c="(p.control_ip << '10.30.$s.0/24')"; fi
	cond="${cond:+$cond OR }$c"
done
q "SELECT DISTINCT host(p.control_ip) FROM pairs.pairs p JOIN brigades.brigades b ON b.pair_id = p.pair_id AND b.main WHERE $cond" \
	| awk -F. '{printf "%s.%s.%s.%d\n", $1, $2, $3, $4 + 1}' | sort -u -V > "$W/eps"
q "SELECT host(b.endpoint_ipv4), b.domain_name FROM brigades.brigades b WHERE b.main AND b.domain_name IS NOT NULL" > "$W/dom"
echo "$(date -u +%T) $(wc -l < "$W/eps") endpoints on servers $SRV; logins since $S1 (1 h) and $S24 (24 h) UTC"

cat > "$W/remote.sh" <<'EOR'
S1=$1; S24=$2; DECOY=$3
for f in /etc/wg-quick-ns.env.wg*; do
	[ -f "$f" ] || continue; n=${f##*.}; C=/opt/xray-$n/config.json; L=/opt/xray-$n/authdb.log
	[ -f "$C" ] || continue
	pub=$(sed -n 's/^PUBLIC_IP=//p' "$f"); ext=$(sed -n 's/^EXT_IP=//p' "$f" | cut -d/ -f1); a=${pub:-$ext}
	[ -n "$a" ] || continue
	xa=$(systemctl is-active "xray-ns@$n" 2>/dev/null)
	cl=$(jq '[.inbounds[]? | select(.tag == "vless_tls") | .settings.clients[]?] | length' "$C" 2>/dev/null)
	u1=0; u24=0; last=-
	if [ -s "$L" ]; then
		u1=$(awk -v s="$S1" '$2 >= s {print $1}' "$L" | sort -u | wc -l)
		u24=$(awk -v s="$S24" '$2 >= s {print $1}' "$L" | sort -u | wc -l)
		last=$(tail -n 1 "$L" | awk '{print substr($2, 1, 16)}')
	fi
	cs=$(ip netns exec "ns$n" ss -tinH state established '( sport = :443 )' 2>/dev/null | awk '
		/^[^ \t]/ {peer = ""; for (i = 1; i <= NF; i++) if ($i ~ /:[0-9]+$/) peer = $i
			ip = peer; sub(/:[0-9]+$/, "", ip); gsub(/[][]/, "", ip); sub(/^::ffff:/, "", ip)
			ext = (ip ~ /^(127\.|10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.)/) ? 0 : 1
			if (ext && ip ~ /^(171\.22\.136\.|45\.9\.16\.|5\.39\.184\.92$)/) {ext = 0; en++}
			if (ext) c++
			next}
		ext {ba = 0; br = 0
			for (i = 1; i <= NF; i++) {if ($i ~ /^bytes_acked:/) ba = substr($i, 13) + 0; if ($i ~ /^bytes_received:/) br = substr($i, 16) + 0}
			if (br >= 200 && ba <= 1) st++}
		END {printf "%d %d %d", c, st, en}')
	sr=$(ip netns exec "ns$n" ss -tnH state syn-recv '( sport = :443 )' 2>/dev/null | wc -l)
	en=${cs##* }; cs=${cs% *}
	if [ "$DECOY" = 0 ]; then r=SKIP; else r=$(ip netns exec "ns$n" timeout 6 openssl s_client -connect "$a:443" -servername www.google.com </dev/null 2>&1); fi
	if [ "$r" = SKIP ]; then d=SKIP
	elif printf '%s' "$r" | grep -q 'BEGIN CERTIFICATE'; then d=OK
	elif printf '%s' "$r" | grep -q 'alert internal error\|alert number 80'; then d=ALERT80
	elif printf '%s' "$r" | grep -q 'alert number'; then d=ALERT
	else d=NONE; fi
	[ "$d" = SKIP ] || command -v openssl >/dev/null 2>&1 || d=NOSSL
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$a" "$n" "${xa:-?}" "${cl:-?}" "$u1" "$u24" "$last" "${cs% *}" "${cs#* }" "$sr" "$d" "$en"
	[ "$DECOY" = 0 ] || sleep 1
done
EOR
export KEY W S1 S24 DECOY
cat > "$W/one.sh" <<'EOS'
#!/bin/sh
ep=$1
timeout 600 ssh -i "$KEY" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "ubuntu@$ep" \
	"sudo sh -s -- $S1 $S24 $DECOY" < "$W/remote.sh" 2>/dev/null | sed "s/^/$ep	/" > "$W/ep.$ep"
[ -s "$W/ep.$ep" ] || printf '%s\tNODE_UNREACHABLE\n' "$ep" > "$W/ep.$ep"
EOS
chmod +x "$W/one.sh"
xargs -P 4 -n 1 "$W/one.sh" < "$W/eps"

printf 'endpoint\taddress\tslot\txray\tclients\tu1h\tu24h\tlast_login\tconns\tstuck\tsynrecv\tdecoy\tentry\tdomain\n' > "$OUT/slots.tsv"
cat "$W"/ep.* | awk -F'\t' 'NR == FNR {d[$1] = $2; next} {print $0 "\t" (($2 in d) ? d[$2] : "-")}' "$W/dom" - >> "$OUT/slots.tsv"
echo "$(date -u +%T) done: $(($(wc -l < "$OUT/slots.tsv") - 1)) slots -> $OUT/slots.tsv"

echo "== per server: slots | xray down | decoy not OK | users 1h / 24h | slots with clients but 0 logins 24h | direct conns | stuck (%) | synrecv | via entry"
awk -F'\t' 'NR > 1 && $2 != "NODE_UNREACHABLE" {split($1, e, "."); s = e[3]; n[s]++
	if ($4 != "active") x[s]++; if ($12 != "OK" && $12 != "SKIP") dc[s]++; u1[s] += $6; u24[s] += $7
	if ($5 + 0 >= 3 && $7 == 0) z[s]++; c[s] += $9; st[s] += $10; sr[s] += $11; en[s] += $13}
	END {for (s in n) printf "   10.30.%-3s %4d | %3d | %3d | %5d / %5d | %3d | %6d | %5d (%2.0f%%) | %5d | %d\n", s, n[s], x[s], dc[s], u1[s], u24[s], z[s], c[s], st[s], c[s] ? 100 * st[s] / c[s] : 0, sr[s], en[s]}' "$OUT/slots.tsv" | sort -t. -k3 -n
echo "== unreachable endpoints: $(awk -F'\t' '$2 == "NODE_UNREACHABLE" {printf "%s ", $1}' "$OUT/slots.tsv")"
echo "== problem slots (xray down, decoy not OK, >= 3 clients and 0 logins in 24 h, or >= 10 conns with >= 30 % stuck):"
awk -F'\t' 'NR > 1 && $2 != "NODE_UNREACHABLE" {why = ""
	if ($4 != "active") why = why "xray=" $4 " "; if ($12 != "OK" && $12 != "SKIP") why = why "decoy=" $12 " "
	if ($5 + 0 >= 3 && $7 == 0) why = why "no-logins-24h "; if ($9 >= 10 && $10 * 100 >= $9 * 30) why = why "stuck=" $10 "/" $9 " "
	if (why != "") printf "   %-15s %-14s %-6s clients %3s u24h %3s last %s  %s %s\n", $1, $2, $3, $5, $7, $8, why, $14}' "$OUT/slots.tsv" | sort -V | head -n 80
