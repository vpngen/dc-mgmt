#!/bin/sh
# users-back.sh -- did the users come back to restored brigades? Read-only.
# Per brigade of a restore plan: is it still main where it was restored, VLESS users who logged in since the restore and
# in the last 24 h (authdb), the newest login, and established connections on its SS port right now (SS logins are not
# in authdb, so the SS side is only seen live).
#
# Run as root on the head node:  sh users-back.sh <restore.plan> '<since, e.g. 2026-12-13T18:31>' > users-back.tsv
#   plan line: <brigade_id> <base32> <domain> <old address> <freeze net> <target control>
# Network: one ssh per endpoint that holds brigades of the plan (internal 10.30.x), sequential. Summary on stderr.
set -eu
PLAN=${1:?restore.plan}; SINCE=${2:?since}
P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT INT TERM
IN=$(awk 'NF >= 6 {printf "%s'\''%s'\''", (n++ ? "," : ""), $1}' "$PLAN")
[ -n "$IN" ] || { echo "[-] empty plan" >&2; exit 1; }
# domain ip control (current main)
sudo -u vgmigr psql -d vgrealm -X -At -F"$(printf '\t')" -c "SELECT b.domain_name, host(b.endpoint_ipv4), host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.main AND b.brigade_id IN (${IN})" < /dev/null > "$W/db"
awk 'NF >= 6 {print $3 "\t" $6}' "$PLAN" | sort > "$W/plan"
: > "$W/live"
for c in $(cut -f3 "$W/db" | sort -u); do
	e=$(echo "$c" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')
	args=$(awk -F'\t' -v c="$c" '$3 == c {printf "%s ", $2}' "$W/db")
	ssh $P "ubuntu@${e}" "sudo sh -s ${SINCE} ${args}" 2>/dev/null <<'EOS' >> "$W/live" || for a in $args; do printf '%s\tunreachable\t-\t-\t-\t-\n' "$a" >> "$W/live"; done
SINCE=$1; shift; D=$(date -u -d '-24 hours' +%FT%T)
for IP in "$@"; do
	N=$(grep -lwF "$IP" /etc/wg-quick-ns.env.wg* 2>/dev/null | sed 's/.*\.//' | head -n 1)
	[ -n "$N" ] || { printf '%s\tnoslot\t-\t-\t-\t-\n' "$IP"; continue; }
	SP=$(sed -n 's/^OUTLINE_SS_PORT=//p' /etc/wg-quick-ns.env.$N | head -n 1)
	A=/opt/xray-$N/authdb.log
	US=$(awk -v s="$SINCE" '$2 >= s {print $1}' "$A" 2>/dev/null | sort -u | wc -l)
	U24=$(awk -v s="$D" '$2 >= s {print $1}' "$A" 2>/dev/null | sort -u | wc -l)
	LAST=$(tail -n 1 "$A" 2>/dev/null | awk '{print substr($2, 1, 16)}')
	SS=$(ip netns exec ns$N ss -Htn state established 2>/dev/null | awk -v sp=":${SP}" '$3 ~ sp"$"' | wc -l)
	printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$IP" "$N" "$US" "$U24" "${LAST:--}" "$SS"
done
EOS
done
printf 'domain\tip\tcontrol\tslot\tvless_users_since\tvless_users_24h\tlast_login\tss_conns_now\tnote\n'
awk -F'\t' 'FILENAME == ARGV[1] {L[$1] = $2 "\t" $3 "\t" $4 "\t" $5 "\t" $6; next}
	FILENAME == ARGV[2] {pc[$1] = $2; next}
	{n = ($1 in pc && pc[$1] != $3) ? "moved-since-restore" : "-"; print $1 "\t" $2 "\t" $3 "\t" (($2 in L) ? L[$2] : "-\t-\t-\t-\t-") "\t" n; seen[$1] = 1}
	END {for (d in pc) if (!(d in seen)) print d "\t-\t-\t-\t-\t-\t-\t-\tno-main"}' "$W/live" "$W/plan" "$W/db" | sort | tee "$W/out"
awk -F'\t' '{n++; if ($5 ~ /^[0-9]+$/) {us += $5; u24 += $6; ss += $8; if ($5 + $8 == 0) z++; else b++} else o++}
	END {printf "[=] %d brigades: with users back %d, nobody yet %d, unread/no-main %d; VLESS users since restore %d, in 24 h %d; SS connections now %d\n", n, b, z, o, us, u24, ss}' "$W/out" >&2
awk -F'\t' '$9 != "-" || $4 == "-" || $4 == "noslot" || $4 == "unreachable" {print "[!] " $1 " " $4 " " $9}' "$W/out" >&2
