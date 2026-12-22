#!/bin/sh
# 09-swap-build-batches.sh -- build the batch and launch files for one wave of
# the swap between blocked and live servers.
#
#   down: main brigades on LIVE servers with pre-ban MAU < thr and current MAU
#         < thr and no parked copy anywhere, smallest first, to the BLOCKED
#         servers that have free usable slots
#   up:   main brigades on BLOCKED servers with pre-ban MAU >= thr, biggest
#         first, to the LIVE servers that have free usable slots
#
# Pre-ban MAU is stats.brigades_stats_snap_20261015 (main row); brigades absent
# from the snapshot are never selected. VIP pairs (10.30.69/24 and endpoint
# range 5.253.237.0/24) are excluded as source and as target.
#
# Targets are filled round-robin so the chains run evenly in parallel; every
# target keeps -headroom free slots for new brigades landing meanwhile.
#
# Writes:
#   <out>.txt          batch file for the 05 driver: "<tag> <ip>/32,<ip>/32,..."
#   <out>-launch.txt   one line per target server: "<srv> <control cidr> <tags...>"
#
# Usage (as vgmigr):
#   09-swap-build-batches.sh down -out /tmp/batches-down [-thr 18] [-batch 22] [-headroom 3] [-max N]
#   09-swap-build-batches.sh up   -out /tmp/batches-up   [-thr 18] [-batch 22] [-headroom 3] [-max N]
#   options: -dead "14,18,..."  -live "17,21,38,66,68"  (defaults below)
#            -pfx up2   tag prefix, so a second build of the same wave gets fresh tags
#            -exclude <file>   one endpoint IP per line (or the batch-file format);
#                              those brigades are left out, e.g. ones still in a
#                              halted batch of an earlier stage

set -e
MODE="$1"; shift || true
[ "${MODE}" = "down" ] || [ "${MODE}" = "up" ] || { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
THR=18; BATCH=22; HEADROOM=3; MAX=100000; OUT=""; PFXOPT=""; EXCL=""
DEAD="14,18,20,22,24,26,27,29,30,32,33,34,37,51,52,53,54,59,60"
LIVE="17,21,38,66,68"
while [ $# -gt 0 ]; do
	case "$1" in
		-thr) THR="$2"; shift 2 ;;
		-batch) BATCH="$2"; shift 2 ;;
		-headroom) HEADROOM="$2"; shift 2 ;;
		-max) MAX="$2"; shift 2 ;;
		-out) OUT="$2"; shift 2 ;;
		-pfx) PFXOPT="$2"; shift 2 ;;
		-exclude) EXCL="$2"; shift 2 ;;
		-dead) DEAD="$2"; shift 2 ;;
		-live) LIVE="$2"; shift 2 ;;
		*) echo "[-] unknown argument: $1" >&2; exit 1 ;;
	esac
done
[ -n "${OUT}" ] || { echo "[-] -out <prefix> is required" >&2; exit 1; }
DBNAME=${DBNAME:-"vgrealm"}
VIPNET="5.253.237.0/24"

if [ "${MODE}" = "down" ]; then
	SRC="${LIVE}"; TGT="${DEAD}"; PFX="down"
	CAND_SQL="WITH curmax AS (SELECT brigade_id, max(active_users_count) AS mau_now FROM stats.brigades_stats GROUP BY brigade_id) SELECT host(b.endpoint_ipv4), s.active_users_count, split_part(host(p.control_ip), '.', 3) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id JOIN stats.brigades_stats_snap_20261015 s ON s.brigade_id = b.brigade_id AND s.main LEFT JOIN curmax cm ON cm.brigade_id = b.brigade_id WHERE b.main AND b.domain_name IS NOT NULL AND split_part(host(p.control_ip), '.', 3)::int = ANY('{${SRC}}') AND NOT p.control_ip <<= '10.30.69.0/24' AND NOT b.endpoint_ipv4 <<= '${VIPNET}' AND s.active_users_count < ${THR} AND coalesce(cm.mau_now, 0) < ${THR} AND NOT EXISTS (SELECT 1 FROM brigades.brigades o WHERE o.brigade_id = b.brigade_id AND NOT o.main) AND NOT EXISTS (SELECT 1 FROM brigades.reserved_endpoints_ipv4 r WHERE r.endpoint_ipv4 = b.endpoint_ipv4) ORDER BY s.active_users_count ASC, b.endpoint_ipv4 LIMIT ${MAX};"
else
	SRC="${DEAD}"; TGT="${LIVE}"; PFX="up"
	CAND_SQL="SELECT host(b.endpoint_ipv4), s.active_users_count, split_part(host(p.control_ip), '.', 3) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id JOIN stats.brigades_stats_snap_20261015 s ON s.brigade_id = b.brigade_id AND s.main WHERE b.main AND b.domain_name IS NOT NULL AND split_part(host(p.control_ip), '.', 3)::int = ANY('{${SRC}}') AND NOT b.endpoint_ipv4 <<= '${VIPNET}' AND s.active_users_count >= ${THR} AND NOT EXISTS (SELECT 1 FROM brigades.reserved_endpoints_ipv4 r WHERE r.endpoint_ipv4 = b.endpoint_ipv4) ORDER BY s.active_users_count DESC, b.endpoint_ipv4 LIMIT ${MAX};"
fi

[ -z "${PFXOPT}" ] || PFX="${PFXOPT}"
psql -d "${DBNAME}" -tA -F' ' -v ON_ERROR_STOP=1 -c "${CAND_SQL}" > "${OUT}-cand-raw.txt"
if [ -n "${EXCL}" ] && [ -s "${EXCL}" ]; then
	grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' "${EXCL}" | sort -u > "${OUT}-excl.txt"
	awk 'NR == FNR {x[$1] = 1; next} !($1 in x)' "${OUT}-excl.txt" "${OUT}-cand-raw.txt" > "${OUT}-cand.txt"
	echo "excluded: $(( $(wc -l < "${OUT}-cand-raw.txt") - $(wc -l < "${OUT}-cand.txt") )) candidates listed in ${EXCL}"
else
	cp "${OUT}-cand-raw.txt" "${OUT}-cand.txt"
fi
psql -d "${DBNAME}" -tA -F' ' -v ON_ERROR_STOP=1 -c "SELECT split_part(host(s.control_ip), '.', 3), count(*) FROM brigades.slots s JOIN brigades.active_pairs ap ON ap.pair_id = s.pair_id WHERE s.domain_name IS NULL AND split_part(host(s.control_ip), '.', 3)::int = ANY('{${TGT}}') AND NOT s.control_ip <<= '10.30.69.0/24' AND NOT s.endpoint_ipv4 <<= '${VIPNET}' GROUP BY 1 ORDER BY 2 DESC;" > "${OUT}-targets.txt"

awk -v batch="${BATCH}" -v head="${HEADROOM}" -v pfx="${PFX}" -v out="${OUT}" '
FILENAME == out "-targets.txt" { cap = $2 - head; if (cap > 0) { nt++; srv[nt] = $1; left[nt] = cap } ; next }
{ nc++; ip[nc] = $1; mau[nc] = $2 }
END {
	if (nt == 0) { print "no target capacity"; exit 1 }
	t = 0; placed = 0
	for (i = 1; i <= nc; i++) {
		tries = 0
		do { t = (t % nt) + 1; tries++ } while (left[t] <= 0 && tries <= nt)
		if (left[t] <= 0) break
		if (cnt[t] == 0 || cnt[t] >= batch) { nb[t]++; tag[t] = pfx "-" srv[t] "-" sprintf("%02d", nb[t]); cnt[t] = 0; line[t, nb[t]] = "" }
		line[t, nb[t]] = line[t, nb[t]] (cnt[t] > 0 ? "," : "") ip[i] "/32"
		cnt[t]++; left[t]--; placed++; summau += mau[i]
	}
	for (t = 1; t <= nt; t++) {
		tags = ""
		for (b = 1; b <= nb[t]; b++) { print pfx "-" srv[t] "-" sprintf("%02d", b), line[t, b] > (out ".txt"); tags = tags " " pfx "-" srv[t] "-" sprintf("%02d", b) }
		if (nb[t] > 0) print srv[t], "10.30." srv[t] ".0/24" tags > (out "-launch.txt")
	}
	printf "candidates %d  placed %d  (pre-ban MAU %d)  not placed %d  targets %d\n", nc, placed, summau, nc - placed, nt
}' "${OUT}-targets.txt" "${OUT}-cand.txt"
echo "targets (srv free):"; awk '{printf "  10.30.%-4s %d\n", $1, $2}' "${OUT}-targets.txt"
echo "batches: $(wc -l < "${OUT}.txt" 2>/dev/null || echo 0) in ${OUT}.txt   launch lines: $(wc -l < "${OUT}-launch.txt" 2>/dev/null || echo 0) in ${OUT}-launch.txt"
