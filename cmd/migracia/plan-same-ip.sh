#!/bin/sh
# plan-same-ip.sh -- plan the way home: every brigade of an earlier evacuation plan goes back to
# its OWN old public address, alone on it (X seat only, the V seat of that address stays empty).
#
# A new tool. It only reads the database and writes a plan file in the format of
# migr-evacuate-to-seats.sh, which then moves it unchanged (run -f PLAN).
#
# Run as vgmigr on the head node:
#   plan-same-ip.sh -old <earlier plan> -src 10.30.17.0/24 -dst 10.30.21.0/24 [-before 2026-11-04]
#     -old     the plan that took them away (its 7th column is the old address, the 5th the brigade)
#     -src     where they live now (only mains whose pair is inside it are planned)
#     -dst     the rebuilt server (the old address must be a free X seat on one of its pairs)
#     -before  the day they left: the monitor verdict printed per address is the last one up to it
#
# Writes ~/tmp/home-<dst>-<ts>.plan (+ .report with every brigade that is NOT planned and why).
# Columns of the report: brigade, domain, old address, where it is now, reason.
# Reasons: gone (no main row), not_on_src (main lives outside -src now), no_seat (the old address
# is not an X seat on -dst: pair not set up, or outside the pairs that were set up), busy (seat not
# free: brigade, reservation, orphan, disabled, slot taken), dup (two brigades want one address).
set -e

DBNAME=${DBNAME:-"vgrealm"}
TMPD="${HOME}/tmp"
LANDMINE_DAYS=${LANDMINE_DAYS:-"30"}
TAB="$(printf '\t')"
die () { echo "[-] $*" >&2; exit 1; }
info () { echo "[i] $*"; }
psql_q () { psql -d "${DBNAME}" -q -t -A -F"${TAB}" -v ON_ERROR_STOP=1 -c "$1"; }

OLD=""; SRC=""; DST=""; BEFORE="2026-11-04"
while [ $# -gt 0 ]; do
	case "$1" in
		-old)    OLD="$2"; shift 2 ;;
		-src)    SRC="$2"; shift 2 ;;
		-dst)    DST="$2"; shift 2 ;;
		-before) BEFORE="$2"; shift 2 ;;
		*) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
	esac
done
[ -s "${OLD}" ] && [ -n "${SRC}" ] && [ -n "${DST}" ] || { sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
for c in "${SRC}" "${DST}"; do
	[ "$(psql_q "SELECT host('${c}'::inet) = host(network('${c}'::inet));")" = "t" ] || die "${c} is not aligned on its prefix"
done

mkdir -p "${TMPD}"
TS="$(date -u +%Y%m%d-%H%M%S)"
PLAN="${TMPD}/home-$(echo "${DST%%/*}" | cut -d. -f3)-${TS}.plan"
REP="${PLAN}.report"

# brigade -> old address, from the old plan (one row per brigade)
VALUES="$(awk -F'\t' 'NF >= 7 && $5 ~ /^[0-9a-f-]+$/ && $7 ~ /^[0-9.]+$/ && !s[$5]++ { printf "%s(%c%s%c::uuid, %c%s%c::inet)", (n++ ? "," : ""), 39, $5, 39, 39, $7, 39 }' "${OLD}")"
[ -n "${VALUES}" ] || die "no brigade rows in ${OLD}"

psql_q "WITH want(bid, old_ip) AS (VALUES ${VALUES})
SELECT w.bid,
       coalesce(b.domain_name, '-'),
       host(w.old_ip),
       coalesce(host(b.endpoint_ipv4), '-'),
       coalesce(host(p.control_ip), '-'),
       coalesce(st.active_users_count, 0),
       CASE WHEN b.brigade_id IS NULL THEN 'gone'
            WHEN NOT (p.control_ip <<= '${SRC}'::inet) THEN 'not_on_src'
            WHEN tp.control_ip IS NULL OR ss.public_ipv4 IS NULL THEN 'no_seat'
            WHEN NOT (tx.enabled AND tx.endpoint_num = 0 AND NOT tp.on_demand
                  AND EXISTS (SELECT 1 FROM brigades.slots s WHERE s.endpoint_ipv4 = w.old_ip AND s.domain_name IS NULL)
                  AND NOT EXISTS (SELECT 1 FROM brigades.brigades o WHERE o.endpoint_ipv4 = w.old_ip)
                  AND NOT EXISTS (SELECT 1 FROM brigades.reserved_endpoints_ipv4 r WHERE r.endpoint_ipv4 = w.old_ip)
                  AND NOT EXISTS (SELECT 1 FROM brigades.orphaned_endpoints_ipv4 o WHERE o.endpoint_ipv4 = w.old_ip)
                  AND NOT EXISTS (SELECT 1 FROM brigades.replicated_endpoints_ipv4 re WHERE re.endpoint_ipv4 = w.old_ip AND re.src_dst = false))
                 THEN 'busy'
            ELSE 'ok' END,
       coalesce(host(tp.control_ip), '-'),
       coalesce((SELECT e.verdict || coalesce(':' || e.ru_reachable || '/' || e.ru_total, '') || '@' || e.observed_on
                 FROM stats.endpoint_reachability e WHERE e.endpoint_ipv4 = w.old_ip AND e.observed_on <= '${BEFORE}'::date
                 ORDER BY e.observed_on DESC LIMIT 1), '-'),
       EXISTS (SELECT 1 FROM stats.endpoint_reachability e WHERE e.endpoint_ipv4 = w.old_ip AND e.verdict = 'blocked_ru'
                 AND e.observed_on > (now() AT TIME ZONE 'UTC')::date - ${LANDMINE_DAYS}
                 AND NOT EXISTS (SELECT 1 FROM stats.endpoint_reachability e2 WHERE e2.endpoint_ipv4 = e.endpoint_ipv4
                                 AND e2.verdict IN ('ok', 'partial') AND e2.observed_on > e.observed_on))
FROM want w
LEFT JOIN brigades.brigades b ON b.brigade_id = w.bid AND b.main
LEFT JOIN pairs.pairs p ON p.pair_id = b.pair_id
LEFT JOIN stats.brigades_stats st ON st.brigade_id = b.brigade_id AND st.instance_id = b.instance_id
LEFT JOIN pairs.pairs_endpoints_ipv4 tx ON tx.endpoint_ipv4 = w.old_ip
LEFT JOIN pairs.pairs tp ON tp.pair_id = tx.pair_id AND tp.control_ip <<= '${DST}'::inet
LEFT JOIN pairs.shared_seats ss ON ss.public_ipv4 = w.old_ip
ORDER BY 8, 6 DESC;" > "${PLAN}.rows"

# rows: bid dom old now now_ctl users reason tpair verdict landmine
awk -F'\t' -v OFS='\t' -v plan="${PLAN}" -v rep="${REP}" '
	$7 == "ok" && seen[$3]++ { $7 = "dup" }
	$7 == "ok" { print $8, "X", $3, $3, $1, $2, $4, $5, $6 > plan; next }
	{ print $1, $2, $3, $4, $7 > rep }' "${PLAN}.rows"
touch "${PLAN}" "${REP}"

info "old plan ${OLD}: $(awk -F'\t' '$5 ~ /^[0-9a-f-]+$/' "${OLD}" | cut -f5 | sort -u | wc -l) brigades"
info "planned home: $(wc -l < "${PLAN}") brigades, $(awk -F'\t' '{u += $9} END {print u + 0}' "${PLAN}") active users, $(cut -f1 "${PLAN}" | sort -u | wc -l) pairs"
info "not planned: $(wc -l < "${REP}")"
cut -f7 "${PLAN}.rows" | sort | uniq -c | sed 's/^/    /'
info "monitor verdict of the planned addresses, last one up to ${BEFORE}:"
awk -F'\t' '$7 == "ok" { v = $9; sub(/[:@].*/, "", v); c[v]++ } END { for (k in c) printf "    %-12s %d\n", k, c[k] }' "${PLAN}.rows"
_mines="$(awk -F'\t' '$7 == "ok" && $10 == "t"' "${PLAN}.rows" | wc -l)"
if [ "${_mines}" -gt 0 ]; then
	echo "[!] ${_mines} planned address(es) are landmines for migr-one-blocked (blocked_ru in ${LANDMINE_DAYS} days, nothing better since)."
	echo "    The move would refuse them: run with LANDMINE_DAYS=0 in front of migr-evacuate-to-seats.sh run, on purpose."
fi
info "per pair (brigades, users):"
awk -F'\t' '{ n[$1]++; u[$1] += $9 } END { for (p in n) printf "    %-15s %3d %5d\n", p, n[p], u[p] }' "${PLAN}" | sort -t. -k4,4n
info "plan:   ${PLAN}"
info "report: ${REP}"
info "rows:   ${PLAN}.rows (all columns, for questions)"
