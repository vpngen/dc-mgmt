#!/bin/sh
# ticket-brigade-check.sh -- one look at a VIP brigade from a support ticket: is it behind the RU entry, did it already go
# direct, how its entry connections behaved overnight, its own address verdict, and the health of its slot (SS listening,
# config one JSON document, xray since, recent VLESS logins). Prints a suggested action. Read-only.
#
# Run as root on the head node:  sh ticket-brigade-check.sh <domain> [domain ...]
# Uses /root/ru-portmap/allvip (plan.tsv, on66-direct.txt, weak-direct.txt, night-cmp.txt, hourly-brig.txt).
# Network: per domain one DNS query to our DNS server, one psql, one ssh to its endpoint (internal 10.30.x).
set -u
F=${F:-/root/ru-portmap/allvip}
P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
for D in "$@"; do
	echo "== $D"
	EA=$(awk -F'\t' -v d="$D" '$2 == d {print $1}' "$F/plan/plan.tsv" 2>/dev/null)
	DIR=$(cat "$F/on66-direct.txt" "$F/weak-direct.txt" 2>/dev/null | grep -cx "$D")
	DNS=$(dig +short "$D" @167.235.19.231 | tail -n 1)
	NIGHT=$(awk -v d="$D" '$1 == d {print $2}' "$F/night-cmp.txt" 2>/dev/null)
	HOURS=$(awk -v d="$D" '$2 == d {s[$1] += $3} END {for (h in s) print substr(h, 9) "=" s[h]}' "$F/hourly-brig.txt" 2>/dev/null | sort | tail -n 8 | tr '\n' ' ')
	set -- $(sudo -u vgmigr psql -d vgrealm -X -At -F' ' -c "SELECT host(b.endpoint_ipv4), host(p.control_ip), coalesce(er.latest_verdict, '-'), coalesce(bs.active_users_count, 0) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id LEFT JOIN stats.endpoint_reachability_recent er ON er.endpoint_ipv4 = b.endpoint_ipv4 LEFT JOIN stats.brigades_stats bs ON bs.brigade_id = b.brigade_id AND bs.instance_id IS NOT DISTINCT FROM b.instance_id WHERE b.domain_name = '$D' AND b.main" < /dev/null)
	[ "$#" -ge 3 ] || { echo "   no main brigade in vgrealm"; continue; }
	OWN=$1; CTL=$2; VER=$3; ACT=${4:-0}; EP=$(echo "$CTL" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')
	echo "   own $OWN (server $(echo "$CTL" | cut -d. -f3), verdict $VER, active $ACT) | entry ${EA:-none} | went direct today: $DIR | DNS now: $DNS"
	echo "   entry night 14->15.12: ${NIGHT:--} | entry conns/h: ${HOURS:--}"
	S=$(ssh -n $P "ubuntu@$EP" "N=\$(grep -lwF $OWN /etc/wg-quick-ns.env.wg* | sed 's/.*\.//' | head -n 1); [ -n \"\$N\" ] || { echo NOSLOT; exit 0; }; st=\$(sudo slot-xray-only status \$N 2>/dev/null | head -n 1); echo \"\$st\"; echo \"docs=\$(sudo jq -s length /opt/xray-\$N/config.json 2>/dev/null) since=\$(systemctl show -p ActiveEnterTimestamp --value xray-ns@\$N | cut -d' ' -f2-3) last=\$(sudo tail -n 1 /opt/xray-\$N/authdb.log 2>/dev/null | awk '{print substr(\$2, 1, 16)}') users24h=\$(sudo awk -v s=\$(date -u -d '-24 hours' +%FT%T) '\$2 >= s {print \$1}' /opt/xray-\$N/authdb.log 2>/dev/null | sort -u | wc -l)\"" 2>/dev/null) || S="UNREACHABLE"
	echo "$S" | sed 's/^/   /'
	LISTEN=$(echo "$S" | grep -oE 'listen=[^ ]*' | head -n 1); DOCS=$(echo "$S" | grep -oE 'docs=[0-9]+' | cut -d= -f2)
	if echo "$S" | grep -qE 'UNREACHABLE|NOSLOT'; then A="endpoint unreachable / no slot - look by hand"
	elif [ "$LISTEN" = "listen=" ] || [ "${DOCS:-1}" != 1 ]; then A="SLOT BROKEN (SS not listening or config not one document) - rebuild: replay -r + slot-xray-only apply"
	elif [ "$DIR" = 1 ] || [ "$DNS" = "$OWN" ]; then A="already DIRECT on its own address - reply 'fixed, reconnect'"
	elif [ -n "$EA" ] && [ "$VER" = ok ]; then A="behind the entry ($EA), own address ok - send DIRECT (remove its relay DNS line), reply 'fixed, reconnect'"
	elif [ -n "$EA" ]; then A="behind the entry, own address $VER - keep on the entry (move to another entry address if this one is cut)"
	else A="not behind the entry - check own address ($VER) and the ticket key"; fi
	echo "   => $A"
done
