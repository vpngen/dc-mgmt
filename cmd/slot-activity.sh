#!/bin/sh
# slot-activity.sh -- per slot on one endpoint: role on a shared address and proof of live users.
#
# For every slot: role (primary / secondary / single), VLESS keys that authenticated in the last 60 min
# (authdb.log is written only on a successful Reality auth, so for a secondary it proves the chain
# primary xray -> secondary nginx -> secondary xray works), SS clients connected now (distinct client
# IPs on the slot's Outline port; DNAT keeps real sources), and whether xray / nginx / outline run.
# Ends with totals per role. Read-only.
#
# Run on the endpoint as root, e.g.:  ssh ... ubuntu@<ep> 'sudo timeout 60 sh -s' < slot-activity.sh
cut=$(date -u -d '-60 min' +%Y-%m-%dT%H:%M)
for f in /etc/wg-quick-ns.env.wg*; do
	[ -f "$f" ] || continue
	n=${f##*.}
	role=$(sed -n 's/^FRONT_ROLE=//p' "$f"); role=${role:-single}
	p=$(sed -n 's/^OUTLINE_SS_PORT=//p' "$f")
	vl=$(awk -v c="$cut" '$2 >= c' /opt/xray-$n/authdb.log 2>/dev/null | wc -l)
	ss_c=$(ip netns exec ns$n ss -tnH state established "( sport = :${p:-1} )" 2>/dev/null \
		| awk '{ip = $4; sub(/:[0-9]+$/, "", ip); gsub(/[][]/, "", ip); sub(/^::ffff:/, "", ip); if (ip !~ /^(127\.|10\.|172\.|100\.)/) u[ip] = 1} END {for (k in u) c++; print c + 0}')
	st="$(systemctl is-active xray-ns@$n 2>/dev/null | cut -c1-3)/$(systemctl is-active nginx-ns@$n 2>/dev/null | cut -c1-3)/$(systemctl is-active outline-ss-ns@$n 2>/dev/null | cut -c1-3)"
	printf 'S %s %s %s %s %s\n' "$n" "$role" "$vl" "$ss_c" "$st"
done | awk '
{ printf "  %-5s %-9s vless_1h=%-4s ss_now=%-4s x/n/o=%s\n", $2, $3, $4, $5, $6
  r = $3; slots[r]++; v[r] += $4; s[r] += $5; if ($4 > 0 || $5 > 0) alive[r]++; if ($6 != "act/act/act") bad[r]++ }
END { for (r in slots) printf "  TOTAL %-9s slots=%-3d with_users_now=%-3d vless_1h=%-5d ss_now=%-5d units_not_all_active=%d\n", r, slots[r], alive[r], v[r], s[r], bad[r] }'
