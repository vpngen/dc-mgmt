#!/bin/sh
# conn-quality.sh -- quality of live user TCP connections on one endpoint (read-only).
#
# Tells throttling from blocking without probing anything from outside: for every slot it reads the
# kernel's TCP state of the established user connections (VLESS behind 443/10444 and the Outline/SS
# port) and prints, per endpoint: connections, average RTT, share of connections with retransmissions,
# and the average/median delivery rate. Throttling by the censor shows as many lossy, slow connections
# at a normal RTT; a ban of some operators shows as fewer users, while those who arrive are fine.
#
# Run on the endpoint as root, e.g. from the head node (vgadmin):
#   for ep in 10.30.17.35 10.30.66.7; do printf '%-12s ' $ep; ssh -o BatchMode=yes -o ConnectTimeout=10 \
#     -i ~/.ssh/id_ecdsa.preprod ubuntu@$ep 'sudo timeout 60 sh -s' < conn-quality.sh; done
t=$(mktemp)
for f in /etc/wg-quick-ns.env.wg*; do
	[ -f "$f" ] || continue
	n=${f##*.}
	p=$(sed -n 's/^OUTLINE_SS_PORT=//p' "$f")
	ip netns exec "ns$n" ss -tinH state established "( sport = :443 or sport = :10444 or sport = :${p:-1} )" 2>/dev/null
done > "$t"
awk '
# connection line (not indented): keep only external clients; internal hops (nginx -> xray on
# 100.124.255.255, the 172.31 corridors, loopback) would inflate the numbers
/^[^ \t]/ {
	peer = ""; for (i = 1; i <= NF; i++) if ($i ~ /:[0-9]+$/) peer = $i
	ip = peer; sub(/:[0-9]+$/, "", ip); gsub(/[][]/, "", ip); sub(/^::ffff:/, "", ip)
	skip = (ip ~ /^(127\.|10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.)/ || ip ~ /^f[cd]/ || ip == "::1")
	if (!skip) { split(ip, o, "."); clients[o[1] "." o[2] "." o[3] "." o[4]] = 1 }
	next
}
skip { next }
/rtt:/ {
	c++
	for (i = 1; i <= NF; i++) {
		if ($i ~ /^rtt:/) { split(substr($i, 5), r, "/"); rtt += r[1] }
		if ($i ~ /^retrans:/) { split(substr($i, 9), q, "/"); if (q[2] + 0 > 0) lossy++ }
		if ($i == "delivery_rate") {
			s = $(i + 1); v = s + 0
			if (s ~ /Gbps/) v = v * 1000000; else if (s ~ /Mbps/) v = v * 1000; else if (s ~ /Kbps/) v = v; else v = v / 1000
			d++; vals[d] = v
		}
	}
}
END {
	if (!c) { print "no external connections"; exit }
	for (k in clients) nc++
	for (i = 2; i <= d; i++) { x = vals[i]; j = i - 1; while (j > 0 && vals[j] > x) { vals[j + 1] = vals[j]; j-- } vals[j + 1] = x }
	med = d ? vals[int((d + 1) / 2)] : 0
	p25 = d ? vals[int((d + 3) / 4)] : 0
	printf "client_ips=%d conns=%d  avg_rtt=%.0fms  with_loss=%.0f%%  delivery p25=%.0f median=%.0f kbit/s\n", nc, c, rtt / c, 100 * lossy / c, p25, med
}' "$t"
rm -f "$t"
