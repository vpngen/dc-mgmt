#!/bin/sh
# slot-connections.sh -- what a slot is talking to right now (abuse triage), read-only.
#
# Prints the established TCP connections of the slot's namespace: outbound ones (local = the slot's
# public address on a non-listening port) grouped by destination port and by destination address,
# and the inbound client connections per listening port (counted per client /24, no full client
# IPs). Then xray's per-user byte counters, so the heavy key stands out. Nothing is changed;
# /proc/net/nf_conntrack is usually empty inside a namespace, so this uses ss.
#
# Run as root on the endpoint node, e.g. from the head node (vgadmin):
#   ssh -o BatchMode=yes -i ~/.ssh/id_ecdsa.preprod ubuntu@<endpoint> 'sudo sh -s -- wg7' < slot-connections.sh
n=${1:?usage: slot-connections.sh wgN}
env=/etc/wg-quick-ns.env.$n
[ -f "$env" ] || { echo "no $env"; exit 1; }
ip=$(sed -n 's/^EXT_IP=//p' "$env" | cut -d/ -f1)
ssp=$(sed -n 's/^OUTLINE_SS_PORT=//p' "$env")
inb=" 80 443 ${ssp:-0} "          # listening tcp ports = inbound side
echo "slot $n ext_ip $ip ss_port ${ssp:--} role=$(sed -n 's/^FRONT_ROLE=//p' "$env") public=$(sed -n 's/^PUBLIC_IP=//p' "$env")"
t=$(mktemp)
ip netns exec "ns$n" ss -tnH state established > "$t" 2>/dev/null
echo "established tcp: $(wc -l < "$t")"
# $3 local addr:port, $4 peer addr:port
out() { awk -v ip="$ip" -v inb="$inb" 'index($3, ip ":") == 1 { l = $3; sub(/.*:/, "", l); if (index(inb, " " l " ")) next; print }' "$t"; }
echo "-- outbound by destination port:"
out | awk '{ p = $4; sub(/.*:/, "", p); print p }' | sort | uniq -c | sort -rn | head -n 12
echo "-- outbound by destination address:"
out | awk '{ d = $4; sub(/:[0-9]+$/, "", d); print d }' | sort | uniq -c | sort -rn | head -n 12
echo "-- outbound: $(out | wc -l) connections to $(out | awk '{ d = $4; sub(/:[0-9]+$/, "", d); print d }' | sort -u | wc -l) distinct addresses"
echo "-- inbound by listening port (connections, distinct client /24s):"
awk -v ip="$ip" -v inb="$inb" 'index($3, ip ":") == 1 { l = $3; sub(/.*:/, "", l); if (!index(inb, " " l " ")) next; d = $4; sub(/:[0-9]+$/, "", d); sub(/\.[0-9]+$/, ".x", d); c[l]++; k[l " " d]++ } END { for (p in c) { m = 0; for (x in k) if (index(x, p " ") == 1) m++; print "  port " p ": " c[p] " conn, " m " client /24s" } }' "$t"
rm -f "$t"
echo "-- xray per-user traffic (bytes since xray start), top 8 by downlink:"
ip netns exec "ns$n" /usr/sbin/xray api statsquery -s 127.0.0.1:10444 -pattern 'user>>>' 2>/dev/null \
	| tr -d '",' | awk '/name:/ { split($2, a, ">>>"); u = a[2]; dir = a[4] } /value:/ { v[u ">" dir] = $2; seen[u] = 1 } END { for (u in seen) printf "  %-12s… down %12d up %12d\n", substr(u, 1, 12), v[u ">downlink"], v[u ">uplink"] }' \
	| sort -k3 -rn | head -n 8
echo "-- xray running since: $(ip netns exec "ns$n" ps -o lstart= -C xray 2>/dev/null | head -n 1)"
exit 0
