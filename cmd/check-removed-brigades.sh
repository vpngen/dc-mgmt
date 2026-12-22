#!/bin/sh
# check-removed-brigades.sh -- find brigades whose keydesk lost brigade.json (F37).
#
# F37 (18.11): the "Disable doubled brigades" block in create/restore/patch/repair matches
# endpoint_ipv4 as a substring, stops the keydesk of every OTHER brigade on that control whose
# brigade.json "contains" the address, and renames its brigade.json to brigade.json.removed.
# The VPN keeps working (the endpoint is untouched), but the keydesk is dead, the brigadier
# cannot add or remove users, and a later migration snapshots a home without brigade.json.
#
# Read-only on the servers. Run as vgadmin on the head node, one control at a time:
#   ./check-removed-brigades.sh 70            every control of 10.30.70.0/24 that holds a brigade
#   ./check-removed-brigades.sh 70,67,69      several servers
#   ./check-removed-brigades.sh -all          every control in the DB that holds a brigade
# Per control one ssh reads every /home/<b32>: brigade.json ok / missing / empty / badjson,
# whether brigade.json.removed exists (its endpoint_ipv4, users, mtime) and the keydesk unit.
# Homes are joined to the DB rows of that pair (b32 = base32 of the brigade uuid):
#   BAD MAIN     the DB main instance lives here and its brigade.json is not ok  -> restore it
#   BAD PARKED   a main=false copy here has no brigade.json (do not purge before its main is ok)
#   BAD NO_ROW   a home the DB does not know on this pair
#   NO_HOME      a DB row on this pair whose home is absent on the control (MAIN = serious)
#   DOWN MAIN    brigade.json is fine but the main's keydesk unit is not active
# Exit 1 if any BAD MAIN, NO_HOME MAIN or DOWN MAIN was found, or a control was unreadable.
KEY=${KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
SSHO="-o IdentitiesOnly=yes -o IdentityFile=${KEY} -o BatchMode=yes -o ConnectTimeout=10"
A=${1:?usage: check-removed-brigades.sh <third octet[,octet...]> | -all}
if [ "$A" = "-all" ]; then F="true"
else
	echo "$A" | grep -qE '^[0-9]{1,3}(,[0-9]{1,3})*$' || { echo "bad server list: $A" >&2; exit 1; }
	F="split_part(host(p.control_ip), '.', 3)::int = ANY('{$A}') AND p.control_ip <<= '10.30.0.0/16'::inet"
fi
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT; chmod 700 "$W"
T=$(printf '\t')
CTRLS=$(psql -d vgrealm -X -q -t -A -c "SELECT host(p.control_ip) FROM pairs.pairs p WHERE ${F} AND EXISTS (SELECT 1 FROM brigades.brigades b WHERE b.pair_id = p.pair_id) ORDER BY p.control_ip") || exit 1
[ -n "$CTRLS" ] || { echo "no control with brigades for: $A"; exit 1; }
echo "controls: $(echo "$CTRLS" | wc -l | tr -d ' ')"
for c in $CTRLS; do
	# DB rows of this pair: b32, uuid, main|parked, endpoint
	psql -d vgrealm -X -q -t -A -F"$T" -c "SELECT b.brigade_id, CASE WHEN b.main THEN 'MAIN' ELSE 'PARKED' END, coalesce(host(b.endpoint_ipv4), '-') FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE p.control_ip = '$c'::inet" |
	while IFS="$T" read -r id role ip; do
		printf '%s\t%s\t%s\t%s\n' "$(echo "$id" | tr -d - | xxd -r -p | base32 | tr -d =)" "$id" "$role" "$ip"
	done > "$W/db"
	# one line per home: b32 json removed removed_ip removed_users removed_at svc
	if ! timeout 60 ssh ${SSHO} "ubuntu@$c" 'sudo sh -s' > "$W/ctl" 2>/dev/null <<'EOS'
for d in /home/[A-Z2-7]*; do
	[ -d "$d" ] || continue; b=${d#/home/}; f=$d/brigade.json; r=$f.removed
	if [ ! -e "$f" ]; then j=missing; elif [ ! -s "$f" ]; then j=empty; elif jq -e .users "$f" >/dev/null 2>&1; then j=ok; else j=badjson; fi
	if [ -f "$r" ]; then rm=y; rip=$(jq -r '.endpoint_ipv4 // "-"' "$r" 2>/dev/null); ru=$(jq '.users|length' "$r" 2>/dev/null); rat=$(date -u -r "$r" +%FT%H:%MZ)
	else rm=n; rip=-; ru=-; rat=-; fi
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$b" "$j" "$rm" "${rip:--}" "${ru:--}" "$rat" "$(systemctl is-active vgkeydesk@$b.service 2>/dev/null)"
done
true
EOS
	then echo "$c ERROR control unreadable"; continue; fi
	awk -F'\t' -v c="$c" '
	FNR == NR { role[$1] = $3; uuid[$1] = $2; ep[$1] = $4; next }
	{
		seen[$1] = 1; homes++
		if ($2 == "ok") { ok++; if (role[$1] == "MAIN" && $7 != "active") { printf "DOWN MAIN %s %s %s db_ep=%s json=ok svc=%s\n", c, $1, uuid[$1], ep[$1], $7; m++ }; next }
		r = ($1 in role) ? role[$1] : "NO_ROW"
		printf "BAD %s %s %s %s db_ep=%s json=%s removed=%s removed_ep=%s removed_users=%s removed_at=%s svc=%s\n", r, c, $1, ($1 in uuid) ? uuid[$1] : "-", ($1 in ep) ? ep[$1] : "-", $2, $3, $4, $5, $6, $7
		if (r == "MAIN") m++
	}
	END {
		for (b in role) if (!(b in seen)) { printf "NO_HOME %s %s %s %s db_ep=%s\n", role[b], c, b, uuid[b], ep[b]; if (role[b] == "MAIN") m++ }
		printf "%s homes=%d ok=%d main_problems=%d\n", c, homes, ok, m
		exit (m > 0)
	}' "$W/db" "$W/ctl"
done | tee "$W/log"
echo "TOTAL bad_main=$(grep -c '^BAD MAIN ' "$W/log") bad_parked=$(grep -c '^BAD PARKED ' "$W/log") no_row=$(grep -c '^BAD NO_ROW ' "$W/log") no_home_main=$(grep -c '^NO_HOME MAIN ' "$W/log") no_home_parked=$(grep -c '^NO_HOME PARKED ' "$W/log") down_main=$(grep -c '^DOWN MAIN ' "$W/log") unreadable=$(grep -c ' ERROR control unreadable$' "$W/log")"
grep -qE '^(BAD MAIN|NO_HOME MAIN|DOWN MAIN) | ERROR control unreadable$' "$W/log" && exit 1
exit 0
