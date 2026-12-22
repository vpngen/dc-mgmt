#!/bin/sh
# tcp-compare.sh -- per-connection TCP quality in brigades' slots, sampled over time, to compare
# brigades behind the RU entry (peer 45.9.16.50 for SS, 5.39.184.92 = the Reality demuxer for VLESS since 10.12)
# with neighbours reached directly on the same server. 17.12: also the second entry gen-ufo-2 (171.22.136.137, its SS
# arrives from that address; its VLESS goes through the same demuxer 5.39.184.92).
# Paths: direct = the user's own connection (end to end); via_RU = SS from an entry node (UFO 45.9.16.50 or gen-ufo-2
# 171.22.136.137) - measures only the leg entry -> brigade (Russian DC -> our server), not the user's last mile;
# via_demux = VLESS from the demuxer on the server07 host - the leg Amsterdam -> brigade, says nothing about Russia.
# So via_* rates are NOT end-to-end and must not be compared 1:1 with direct; retrans of via_RU shows whether the
# Russia -> our server leg is clean.
# Reads `ss -tin` in the slot namespace: no tcpdump, no addresses written, only counts and medians.
# Counts only connections that moved >= 200 KB to the client (rate of an idle connection means
# nothing) and skips rtt < 5 ms (nginx -> xray hops inside the slot that keep the client address).
#
#   sh tcp-compare.sh <interval s> <samples> <domain> [domain ...] > out.tsv     (vgadmin, head node)
#   e.g. nohup sh tcp-compare.sh 600 24 mx2.takennohe.cyou beta.toedatis.cc web.drollmolly.click \
#        owa.yuckybree.one > ~/tcp-compare-$(date +%m%d).tsv 2>/dev/null &
#
# One ssh per domain per sample, to internal endpoints only. Columns (tab separated): UTC time,
# domain, path (direct | via_RU), connections, median rtt ms, retrans %, median rate kbit/s.
# Summary afterwards:
#   awk -F'\t' 'NR > 1 && $4 > 0 {k = $2 "\t" $3; n[k] += $4; r[k] += $4 * $7} END {for (k in n) printf "%s\t%d conns\t%.0f kbit/s\n", k, n[k], r[k] / n[k]}' out.tsv
set -eu
IV=${1:?interval s}; N=${2:?samples}; shift 2
[ "$#" -gt 0 ] || { echo "usage: $0 <interval s> <samples> <domain> [domain ...]" >&2; exit 1; }
SSHO="-i ${HOME}/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8"

# domain -> "ip endpoint", resolved once
TARGETS=""
for D in "$@"; do
	echo "${D}" | grep -Eq '^[A-Za-z0-9.-]+$' || { echo "not a domain: ${D}" >&2; exit 1; }
	set -- $(psql -d vgrealm -X -q -t -A -F' ' -c "SELECT host(b.endpoint_ipv4), host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.main AND b.domain_name = '${D}'")
	[ "$#" -eq 2 ] || { echo "no main brigade: ${D}" >&2; exit 1; }
	TARGETS="${TARGETS} ${D}:$1:$(echo "$2" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')"
done

sample() { # $1 = brigade ip; prints "path conns rtt retrans rate" lines
	ssh ${SSHO} "ubuntu@$2" "sudo env IP=$1 sh -s" <<'EOS'
W=$(grep -lE "^(BRIGADE_IP|EXT_IP)=$IP\$" /etc/wg-quick-ns.env.wg* 2>/dev/null | head -1 | sed 's/.*\.//')
[ -n "$W" ] || exit 3
L=" $(ip netns exec ns$W ss -Htln | awk '{n=split($4,a,":"); print a[n]}' | sort -u | tr '\n' ' ') "
ip netns exec ns$W ss -Htin state established | awk -v L="$L" -v E=45.9.16.50 -v E2=5.39.184.92 -v E3=171.22.136.137 '
function rate(s,  v) { v = s + 0; if (s ~ /Gbps/) v *= 1e6; else if (s ~ /Mbps/) v *= 1e3; else if (s ~ /Kbps/) v *= 1; else v /= 1e3; return v }
function med(a, n,  i, j, t) { for (i = 2; i <= n; i++) { t = a[i]; for (j = i - 1; j >= 1 && a[j] > t; j--) a[j + 1] = a[j]; a[j + 1] = t } return n ? a[int((n + 1) / 2)] : 0 }
/^[^ \t]/ { k = ""; nl = split($3, a, ":"); pip = $4; sub(/:[0-9]+$/, "", pip); gsub(/^\[(::ffff:)?|\]$/, "", pip)
	if (index(L, " " a[nl] " ") == 0) next
	k = (pip == E || pip == E3) ? "via_RU" : (pip == E2 ? "via_demux" : "direct"); next }
k != "" { rtt = 0; dr = 0; rt = 0; so = 0; ba = 0
	for (i = 1; i <= NF; i++) {
		if ($i ~ /^rtt:/) { split(substr($i, 5), r, "/"); rtt = r[1] + 0 }
		else if ($i == "delivery_rate") dr = rate($(i + 1))
		else if ($i ~ /^retrans:/) { split(substr($i, 9), r, "/"); rt = r[2] + 0 }
		else if ($i ~ /^segs_out:/) so = substr($i, 10) + 0
		else if ($i ~ /^bytes_acked:/) ba = substr($i, 13) + 0 }
	if (rtt < 5 || ba < 200000) { k = ""; next }
	n[k]++; R[k, n[k]] = rtt; DR[k, n[k]] = dr; RETR[k] += rt; SO[k] += so; k = "" }
END { for (g = 1; g <= 3; g++) { k = (g == 1) ? "direct" : (g == 2) ? "via_RU" : "via_demux"; c = n[k] + 0
		for (i = 1; i <= c; i++) { x[i] = R[k, i]; z[i] = DR[k, i] }
		printf "%s %d %.0f %.2f %.0f\n", k, c, med(x, c), SO[k] ? RETR[k] * 100 / SO[k] : 0, med(z, c) } }'
EOS
}

printf 'utc\tdomain\tpath\tconns\trtt_ms\tretrans_pct\trate_kbit\n'
i=0
while [ "$i" -lt "$N" ]; do
	t=$(date -u +%H:%M)
	for x in ${TARGETS}; do
		D=${x%%:*}; r=${x#*:}; IP=${r%%:*}; EP=${r#*:}
		sample "${IP}" "${EP}" 2>/dev/null | awk -v t="$t" -v d="$D" '{printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", t, d, $1, $2, $3, $4, $5}'
	done
	i=$((i + 1)); [ "$i" -lt "$N" ] && sleep "$IV"
done
