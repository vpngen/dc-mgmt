#!/bin/sh
# zones-expiry.sh -- registration expiry date of every zone that main brigades live in, soonest first.
#
# Brigade keys address a brigade by DOMAIN, and nothing renews the zones (FINDINGS F20): a zone
# whose date passes goes to the registrar's auto-renew grace, then parking, and every brigade on
# it dies while servers and monitor stay green (dormyseyfi.org 30.10). zones-health.sh asks RDAP
# only about zones that are already dead; this asks about all of them, so the renewal list can be
# made weeks ahead. RDAP cannot tell whether auto-renew is switched on at the registrar: treat
# every date as real.
#
# Read-only: one database query and one RDAP request per zone through rdap.org (reachable from the
# head node, not from the Mac); nothing is sent to our servers. Run as vgmigr, inside screen
# (about 1 s per zone, ~20 min for 1,100 zones):
#   sh zones-expiry.sh                  → ~/tmp/zones-expiry-<ts>.tsv + a summary
#   DAYS=90 sh zones-expiry.sh          list zones expiring within 90 days (default 60)
#   SLEEP=2 sh zones-expiry.sh          pause between requests (default 0.5); RDAP 429 is retried
#
# TSV columns: zone, mains, users (30-day active), expiry (UTC date), days_left, rdap_status, http.

DAYS=${DAYS:-60}
SLEEP=${SLEEP:-0.5}
DBNAME=${DBNAME:-vgrealm}
OUT=${OUT:-"${HOME}/tmp/zones-expiry-$(date -u +%Y%m%d-%H%M).tsv"}
mkdir -p "$(dirname "${OUT}")"
W=$(mktemp -d) || exit 1
trap 'rm -rf "${W}"' EXIT

psql -d "${DBNAME}" -X -q -t -A -F'	' -c "
SELECT split_part(b.domain_name, '.', 2) || '.' || split_part(b.domain_name, '.', 3) AS zone,
       count(*) AS mains, sum(coalesce(st.active_users_count, 0)) AS users
FROM brigades.brigades b
LEFT JOIN stats.brigades_stats st ON st.brigade_id = b.brigade_id AND st.instance_id = b.instance_id
WHERE b.main AND b.domain_name IS NOT NULL AND b.domain_name ~ '^[^.]+\.[^.]+\.[^.]+$'
GROUP BY 1 ORDER BY 1;" > "${W}/zones" || { echo "db query failed" >&2; exit 1; }

total=$(wc -l < "${W}/zones" | tr -d ' ')
now=$(date -u +%s)
echo "[i] ${total} zones, RDAP via rdap.org, ~$(( total * 1 / 60 + 1 )) min → ${OUT}"

n=0
while IFS="$(printf '\t')" read -r zone mains users; do
	n=$((n + 1))
	code=000
	for try in 1 2 3; do
		code=$(curl -sL --max-time 15 -o "${W}/j" -w '%{http_code}' "https://rdap.org/domain/${zone}" 2>/dev/null)
		case "${code}" in
		429|5*|000) sleep $((try * 10)) ;;
		*) break ;;
		esac
	done
	expiry=-; status=-; left=-
	if [ "${code}" = 200 ]; then
		e=$(jq -r '((.events // [])[] | select(.eventAction == "expiration") | .eventDate) // empty' "${W}/j" 2>/dev/null | head -n 1)
		s=$(jq -r '(.status // []) | join(",")' "${W}/j" 2>/dev/null)
		[ -n "${s}" ] && status=${s}
		if [ -n "${e}" ]; then
			expiry=$(echo "${e}" | cut -c1-10)
			t=$(date -u -d "${e}" +%s 2>/dev/null) && left=$(( (t - now) / 86400 ))
		fi
	fi
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${zone}" "${mains}" "${users}" "${expiry}" "${left}" "${status}" "${code}" >> "${W}/rows"
	[ $((n % 100)) -eq 0 ] && echo "    ${n}/${total}"
	sleep "${SLEEP}"
done < "${W}/zones"

{
	printf 'zone\tmains\tusers\texpiry\tdays_left\trdap_status\thttp\n'
	awk -F'\t' '$5 != "-"' "${W}/rows" | sort -t'	' -k5,5n
	awk -F'\t' '$5 == "-"' "${W}/rows"
} > "${OUT}"

echo "== by month of expiry (zones / mains / users)"
awk -F'\t' 'NR > 1 && $4 != "-" { m = substr($4, 1, 7); z[m]++; b[m] += $2; u[m] += $3 }
	END { for (k in z) printf "%s  %5d %6d %7d\n", k, z[k], b[k], u[k] }' "${OUT}" | sort | head -n 14
echo "== expired or expiring within ${DAYS} days"
awk -F'\t' -v d="${DAYS}" 'NR > 1 && $5 != "-" && $5 <= d { printf "%-28s %s  %4s d  mains=%-4s users=%-6s %s\n", $1, $4, $5, $2, $3, $6; m += $2; u += $3; c++ }
	END { printf "TOTAL within %s days: zones=%d mains=%d users=%d\n", d, c, m, u }' "${OUT}"
echo "== no expiry date (RDAP error or no data): $(awk -F'\t' 'NR > 1 && $5 == "-"' "${OUT}" | wc -l) zones; see the http column"
