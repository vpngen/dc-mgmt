#!/bin/sh
# zones-health.sh -- every zone that brigade domains live in, and whether it still resolves.
#
# Brigade keys, keydesk links and certificates address a brigade by DOMAIN; domain-commander has no
# renewal code (FINDINGS F20). When a zone's registration lapses the registrar strips or parks its
# NS and every brigade on it is dead while the servers and the monitor stay green (dormyseyfi.org
# 30.10, four more zones found 03-04.11). This lists all zones of main brigades with their NS state,
# and asks RDAP about the bad ones.
#
# Read-only. Run as vgmigr on the head node (it reads stats.brigades_stats for users):
#   ./zones-health.sh                 → ~/tmp/zones-health-<ts>.tsv + a summary on stdout
#   DNS=8.8.8.8 ./zones-health.sh     resolver to ask (default 1.1.1.1)
#
# States: OK (NS present, not a parking service) · PARKED (NS at a parking/registrar hold service) ·
# DEAD (no NS at all) · ERR (dig failed, retried once). RDAP (status | expiry) is fetched for PARKED
# and DEAD zones only, through rdap.org (reachable from the head node).

DNS=${DNS:-1.1.1.1}
DBNAME=${DBNAME:-vgrealm}
OUT=${OUT:-"${HOME}/tmp/zones-health-$(date -u +%Y%m%d-%H%M).tsv"}
mkdir -p "$(dirname "${OUT}")"
PARKING='parktons|parkingcrew|sedoparking|bodis|above\.com|afternic|dan\.com|hugedomains|expired|suspended|hold'

psql -d "${DBNAME}" -X -q -t -A -F'	' -c "
SELECT split_part(b.domain_name, '.', 2) || '.' || split_part(b.domain_name, '.', 3) AS zone,
       count(*) AS mains, sum(coalesce(st.active_users_count, 0)) AS users
FROM brigades.brigades b
LEFT JOIN stats.brigades_stats st ON st.brigade_id = b.brigade_id AND st.instance_id = b.instance_id
WHERE b.main AND b.domain_name IS NOT NULL AND b.domain_name ~ '^[^.]+\.[^.]+\.[^.]+$'
GROUP BY 1 ORDER BY 3 DESC;" > "${OUT}.zones" || { echo "db query failed" >&2; exit 1; }

printf 'zone\tmains\tusers\tstate\tns\trdap_status\trdap_expiry\n' > "${OUT}"
n=0; dead=0; parked=0; err=0
while IFS="$(printf '\t')" read -r zone mains users; do
	n=$((n + 1))
	ns=$(dig +short +time=3 +tries=1 NS "${zone}" "@${DNS}" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')
	rc=$?
	[ -z "${ns}" ] && ns=$(dig +short +time=3 +tries=1 NS "${zone}" "@${DNS}" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')
	if [ -n "${ns}" ]; then
		if echo "${ns}" | grep -qiE "${PARKING}"; then state=PARKED; parked=$((parked + 1)); else state=OK; fi
	elif [ "${rc}" -ne 0 ]; then state=ERR; err=$((err + 1))
	else state=DEAD; dead=$((dead + 1)); fi
	status=""; expiry=""
	if [ "${state}" = DEAD ] || [ "${state}" = PARKED ]; then
		j=$(curl -sL --max-time 10 "https://rdap.org/domain/${zone}" 2>/dev/null)
		status=$(printf '%s' "${j}" | jq -r '(.status // []) | join(",")' 2>/dev/null)
		expiry=$(printf '%s' "${j}" | jq -r '((.events // [])[] | select(.eventAction == "expiration") | .eventDate) // empty' 2>/dev/null | head -n 1)
		[ -n "${status}" ] || status="no-rdap"
	fi
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${zone}" "${mains}" "${users}" "${state}" "${ns:--}" "${status:--}" "${expiry:--}" >> "${OUT}"
done < "${OUT}.zones"
rm -f "${OUT}.zones"

echo "zones=${n} dead=${dead} parked=${parked} err=${err} → ${OUT}"
awk -F'\t' 'NR > 1 && $4 != "OK" { printf "%-8s %-28s mains=%-4s users=%-6s %s | %s\n", $4, $1, $2, $3, $6, $7 }' "${OUT}" | sort | head -n 60
awk -F'\t' 'NR > 1 && $4 != "OK" { m += $2; u += $3 } END { printf "AFFECTED: mains=%d users=%d\n", m, u }' "${OUT}"
