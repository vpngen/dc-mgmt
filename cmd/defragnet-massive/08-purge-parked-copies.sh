#!/bin/sh
# 08-purge-parked-copies.sh -- destroy parked (main = false) brigade copies on
# the given servers and delete their rows, to free the slots they occupy.
#
# A parked copy is the old instance a migration leaves behind. It serves nobody
# once DNS points at the new instance; it only shields the brigade from
# getwasted and keeps a rollback option. Destroying it frees the slot.
#
# Every copy must pass ALL checks, otherwise it is listed and skipped:
#   IS_MAIN         the row is main (never touched; the filter excludes it anyway)
#   NO_MAIN         the brigade has no main instance anywhere
#   MULTI_MAIN      the brigade has more than one main instance
#   MAIN_NO_DOMAIN  the main instance has no domain (half-switched)
#   RESERVED        the copy's slot is inside an open reservation
#   DISABLED_SLOT   the slot is disabled (detached pair): freeing it gains nothing
#   RECENT          the main instance is younger than -recent-days (default 1), or
#                   has no stats row yet: a fresh migration keeps its rollback copy
#   STRAGGLER       the copy's last handshake is later than the main instance's
#                   creation + -keep-hours (default 3): someone still connects to
#                   the old address. (A copy's stats keep the handshakes from
#                   before the switch, so "seen recently" alone proves nothing.)
#
# Usage (as vgmigr):
#   08-purge-parked-copies.sh -srv 17,21,38,66,67,68,70 [-x 5.253.237.0/24] plan
#       writes ~/tmp/purge-parked-<ts>.txt with the OK rows, prints the verdicts
#   08-purge-parked-copies.sh -f ~/tmp/purge-parked-<ts>.txt run
#       destroys each listed copy on its control node (sudo -u vgvpnapi ssh
#       _serega_@<ctrl> destroy -force -id <brigade>), 8 nodes at a time, then
#       deletes the rows of the copies whose destroy returned 0
#
# Run the fleet-wide stats carry-forward (03 step 1b) before purging, so the
# main instances keep peak_active_users / protected_until of their old copies.

set -e

SRV=""; XCIDR="0.0.0.0/32"; KEEP_HOURS=3; RECENT_DAYS=1; FILE=""; MODE=""
while [ $# -gt 0 ]; do
	case "$1" in
		-srv) SRV="$2"; shift 2 ;;
		-x) XCIDR="$2"; shift 2 ;;
		-keep-hours) KEEP_HOURS="$2"; shift 2 ;;
		-recent-days) RECENT_DAYS="$2"; shift 2 ;;
		-f) FILE="$2"; shift 2 ;;
		plan|run) MODE="$1"; shift ;;
		*) echo "[-] unknown argument: $1" >&2; exit 1 ;;
	esac
done
[ -n "${MODE}" ] || { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

DBNAME=${DBNAME:-"vgrealm"}
TMPDIR_MIGR="${HOME}/tmp"
LOGDIR="${HOME}/migr-logs"
mkdir -p "${TMPDIR_MIGR}" "${LOGDIR}"
TS="$(date -u +%Y%m%d-%H%M%S)"

if [ "${MODE}" = "plan" ]; then
	[ -n "${SRV}" ] || { echo "[-] plan needs -srv <list of server numbers>" >&2; exit 1; }
	ALL="${TMPDIR_MIGR}/purge-parked-${TS}-all.txt"
	OUT="${TMPDIR_MIGR}/purge-parked-${TS}.txt"
	psql -d "${DBNAME}" -tA -F' ' -v ON_ERROR_STOP=1 -c "WITH mains AS (SELECT brigade_id, count(*) AS n, bool_and(domain_name IS NOT NULL) AS has_domain FROM brigades.brigades WHERE main GROUP BY brigade_id) SELECT host(p.control_ip), c.brigade_id, c.instance_id, host(c.endpoint_ipv4), coalesce(split_part(host(mp.control_ip), '.', 3), '-'), CASE WHEN c.main THEN 'IS_MAIN' WHEN mn.n IS NULL THEN 'NO_MAIN' WHEN mn.n <> 1 THEN 'MULTI_MAIN' WHEN NOT mn.has_domain THEN 'MAIN_NO_DOMAIN' WHEN r.endpoint_ipv4 IS NOT NULL THEN 'RESERVED' WHEN NOT pei.enabled THEN 'DISABLED_SLOT' WHEN ms.instance_created_at IS NULL OR ms.instance_created_at > now() - interval '${RECENT_DAYS} days' THEN 'RECENT' WHEN cs.last_seen > ms.instance_created_at + interval '${KEEP_HOURS} hours' THEN 'STRAGGLER' ELSE 'OK' END FROM brigades.brigades c JOIN pairs.pairs p ON p.pair_id = c.pair_id LEFT JOIN mains mn ON mn.brigade_id = c.brigade_id LEFT JOIN brigades.brigades m ON m.brigade_id = c.brigade_id AND m.main AND mn.n = 1 LEFT JOIN pairs.pairs mp ON mp.pair_id = m.pair_id LEFT JOIN brigades.reserved_endpoints_ipv4 r ON r.endpoint_ipv4 = c.endpoint_ipv4 JOIN pairs.pairs_endpoints_ipv4 pei ON pei.endpoint_ipv4 = c.endpoint_ipv4 LEFT JOIN stats.brigades_stats cs ON cs.brigade_id = c.brigade_id AND cs.instance_id = c.instance_id LEFT JOIN stats.brigades_stats ms ON ms.brigade_id = m.brigade_id AND ms.instance_id = m.instance_id WHERE NOT c.main AND split_part(host(p.control_ip), '.', 3)::int = ANY('{${SRV}}') AND NOT (c.endpoint_ipv4 <<= '${XCIDR}') ORDER BY p.control_ip, c.endpoint_ipv4;" > "${ALL}"
	awk '$6 == "OK"' "${ALL}" > "${OUT}"
	echo "parked copies on servers ${SRV}: $(wc -l < "${ALL}")"
	echo "verdicts:"; awk '{c[$6]++} END {for (k in c) printf "  %-15s %d\n", k, c[k]}' "${ALL}" | sort
	echo "skipped rows (not OK), if any:"; awk '$6 != "OK" {printf "  %s %s on %s main_on=%s %s\n", $6, $2, $1, $5, $4}' "${ALL}" | head -40
	echo "OK copies by server:"; awk '{split($1, a, "."); c[a[3]]++} END {for (k in c) printf "  10.30.%-4s %d\n", k, c[k]}' "${OUT}" | sort -k2,2nr
	echo "plan file: ${OUT}  ($(wc -l < "${OUT}") copies)  --  run: $0 -f ${OUT} run"
	exit 0
fi

# ------------------------------------------------------------------ run
[ -n "${FILE}" ] && [ -s "${FILE}" ] || { echo "[-] run needs -f <plan file from plan>" >&2; exit 1; }
RES="${LOGDIR}/purge-parked-${TS}-destroy.txt"
n="$(wc -l < "${FILE}")"
echo "$(date -u +%T) destroying ${n} parked copies, 8 nodes at a time, results -> ${RES}"
# each line: ctrl brigade instance endpoint main_srv OK
awk '{print $1, $2, $3}' "${FILE}" | xargs -P 8 -n3 sh -c 'ctrl=$0; bid=$1; inst=$2; b32=$(echo "$bid" | tr -d - | xxd -r -p | base32 | tr -d =); [ ${#b32} -eq 26 ] || { echo "$ctrl $bid $inst rc=99 bad base32 id, not sent"; exit 0; }; out=$(sudo -u vgvpnapi ssh -n -o ConnectTimeout=15 -o BatchMode=yes _serega_@$ctrl destroy -force -id $b32 2>&1); rc=$?; echo "$ctrl $bid $inst rc=$rc $(echo "$out" | tr "\n" " " | cut -c1-120)"' > "${RES}" 2>&1 || true
ok="$(grep -c ' rc=0 ' "${RES}" || true)"
bad="$(grep -vc ' rc=0 ' "${RES}" || true)"
echo "$(date -u +%T) destroy done: ${ok} ok, ${bad} failed"
[ "${bad}" -eq 0 ] || { echo "failed (rows kept, slots stay occupied):"; grep -v ' rc=0 ' "${RES}" | head -20; }
# delete the rows of the destroyed copies, re-checking main = false
DEL="${LOGDIR}/purge-parked-${TS}-delete.sql"
grep ' rc=0 ' "${RES}" | awk '{printf "DELETE FROM brigades.brigades WHERE instance_id = '\''%s'\'' AND brigade_id = '\''%s'\'' AND NOT main;\n", $3, $2}' > "${DEL}"
psql -d "${DBNAME}" -q -v ON_ERROR_STOP=1 -1 -f "${DEL}"
ids="$(awk '{print $3}' "${FILE}" | sed "s/.*/'&'/" | paste -sd, -)"
left="$(psql -d "${DBNAME}" -tA -c "SELECT count(*) FROM brigades.brigades WHERE instance_id IN (${ids});")"
echo "$(date -u +%T) rows deleted; copies from the plan still in the DB: ${left} (expect ${bad})"
exit 0
