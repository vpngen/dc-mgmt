#!/bin/sh
# entry-verify.sh -- does traffic through the RU entry land on the RIGHT brigade? Read-only.
# Static, per pm: rule of the live rule file: the relay DNS line points the domain at the same entry address, the DNAT
# target is the brigade's current main address (vgrealm), the rule port is the SS port of the brigade's slot.
# Live, on the slot: established SS connections from the node (45.9.16.50 = masquerade source) and VLESS connections
# from the Reality demuxer (5.39.184.92) right now, plus VLESS logins (authdb) through the entry in the last hour.
# A login is only possible with that brigade's own key, so entry logins on a slot = the entry delivers to the right one.
#
# Run as root on the head node:  sh entry-verify.sh [gen-relay.nft] > /root/ru-portmap/verify-<date>.tsv
#   default rule file /root/ru-portmap/spread4/plan3/gen-relay.nft (= live d940254a); summary on stderr.
# Network: one ssh to the DNS server, one ssh per endpoint that holds entry brigades (internal 10.30.x), sequential.
set -eu
NFT=${1:-/root/ru-portmap/spread4/plan3/gen-relay.nft}
P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT INT TERM
echo "[i] rule file $(sha256sum "$NFT" | cut -c1-8)" >&2
# entry address, port, target, domain
sed -n 's/.*ip daddr \([0-9.]*\) meta l4proto { tcp, udp } th dport \([0-9]*\) counter dnat ip to \([0-9.]*\) comment "pm:\([^"]*\)".*/\1\t\2\t\3\t\4/p' "$NFT" | sort -t"$(printf '\t')" -k4,4 > "$W/rules"
[ -s "$W/rules" ] || { echo "[-] no pm: rules in $NFT" >&2; exit 1; }
sudo -u vgvpnapi -H ssh -n domain-generate@192.168.255.250 'cat domain-generate-relay-virt-bm-hz-01.csv' | awk -F';' 'NF >= 2 {print $1 "\t" $NF}' | sort -u > "$W/dns"
IN=$(cut -f4 "$W/rules" | sed "s/.*/'&'/" | paste -sd, -)
sudo -u vgmigr psql -d vgrealm -X -At -F"$(printf '\t')" -c "SELECT b.domain_name, host(b.endpoint_ipv4), host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.main AND b.domain_name IN (${IN})" < /dev/null | sort -u > "$W/db"
# domain entry port target dns_addr db_ip endpoint
awk -F'\t' 'FILENAME == ARGV[1] {dns[$1] = $2; next} FILENAME == ARGV[2] {ip[$1] = $2; split($3, c, "."); ep[$1] = c[1] "." c[2] "." c[3] "." (c[4] + 1); next}
	{d = $4; printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", d, $1, $2, $3, (d in dns) ? dns[d] : "-", (d in ip) ? ip[d] : "-", (d in ep) ? ep[d] : "-"}' "$W/dns" "$W/db" "$W/rules" > "$W/map"
: > "$W/live"
for e in $(cut -f7 "$W/map" | grep -v '^-$' | sort -u); do
	args=$(awk -F'\t' -v e="$e" '$7 == e && $6 != "-" {printf "%s ", $6}' "$W/map")
	ssh $P "ubuntu@${e}" "sudo sh -s ${args}" 2>/dev/null <<'EOS' >> "$W/live" || for a in $args; do printf '%s\t-\t-\t-\t-\t-\t-\t-\t-\n' "$a" >> "$W/live"; done
S=$(date -u -d '-60 min' +%FT%T)
for IP in "$@"; do
	N=$(grep -lwF "$IP" /etc/wg-quick-ns.env.wg* 2>/dev/null | sed 's/.*\.//' | head -n 1)
	[ -n "$N" ] || { printf '%s\tnoslot\t-\t-\t-\t-\t-\t-\t-\n' "$IP"; continue; }
	SP=$(sed -n 's/^OUTLINE_SS_PORT=//p' /etc/wg-quick-ns.env.$N | head -n 1)
	EV=$(ip netns exec ns$N ss -Htn state established 2>/dev/null | awk -v sp=":${SP}" '
		{l = $3; p = $4; sub(/:[0-9]+$/, "", p); gsub(/\[::ffff:|\]/, "", p)
		 if (l ~ sp"$") {if (p == "45.9.16.50") se++; else sd++}
		 else if (l ~ /:443$/) {if (p == "5.39.184.92") ve++; else vd++}}
		END {printf "%d\t%d\t%d\t%d", se, sd, ve, vd}')
	A=/opt/xray-$N/authdb.log
	AE=$(awk -v s="$S" '$2 >= s && /5\.39\.184\.92|45\.9\.16\.50/ {print $1}' "$A" 2>/dev/null | sort -u | wc -l)
	AD=$(awk -v s="$S" '$2 >= s && ($0 !~ /5\.39\.184\.92|45\.9\.16\.50/) {print $1}' "$A" 2>/dev/null | sort -u | wc -l)
	printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$IP" "$N" "${SP:--}" "$EV" "$AE" "$AD"
done
EOS
done
printf 'domain\tentry\tport\ttarget\tdns\tdb_ip\tslot\tslot_ss_port\tss_entry\tss_direct\tvless_entry\tvless_direct\tlogin_entry_1h\tlogin_direct_1h\tmap\ttraffic\n'
awk -F'\t' 'FILENAME == ARGV[1] {L[$1] = $2 "\t" $3 "\t" $4 "\t" $5 "\t" $6 "\t" $7 "\t" $8 "\t" $9; sp[$1] = $3; if ($2 != "-" && $2 != "noslot") t[$1] = $4 + $6 + $8; next}
	{m = "OK"
	 if ($5 != $2) m = "DNS(" $5 ")"
	 else if ($6 != $4) m = "MOVED(db " $6 ")"
	 else if (sp[$6] != $3) m = "PORT(slot " ((sp[$6] == "") ? "?" : sp[$6]) ")"
	 lv = ($6 in L) ? L[$6] : "-\t-\t-\t-\t-\t-\t-\t-"
	 tr = ($6 in t) ? ((t[$6] > 0) ? "via_entry" : "quiet") : "unread"
	 printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $1, $2, $3, $4, $5, $6, lv, m, tr}' "$W/live" "$W/map" | tee "$W/out"
awk -F'\t' '{n++; m[$15 == "OK" ? "OK" : "PROBLEM"]++; tr[$16]++; se += $9; ve += $11; le += $13}
	END {printf "[=] %d rules: map OK %d, PROBLEM %d; traffic via_entry %d, quiet %d, unread %d; now %d SS + %d VLESS conns via the entry, %d VLESS logins via the entry in 1 h\n", n, m["OK"], m["PROBLEM"], tr["via_entry"], tr["quiet"], tr["unread"], se, ve, le}' "$W/out" >&2
awk -F'\t' '$15 != "OK" {print "[!] " $1 " " $15}' "$W/out" >&2
