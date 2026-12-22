#!/bin/sh
#
# domains-status.sh -- what state each brigade of a domain list is in, and what it needs: RESTORE (main on a dead
# Hostkey server), MOVE (main address blocked_ru), WATCH (partial), OK, NO-MAIN (only parked copies), GONE (no row).
# For RESTORE it also says whether the brigade is in the Hostkey freeze of 23.11 (the only source to restore from).
# Read-only: psql temp tables and reading the freeze dir; nothing is written outside $OUT.
#
# Input: one domain per line, an optional second word is kept as a note (e.g. the result of an outside probe).
# Run as root on the head node:   sh domains-status.sh <list> [out dir, default /root/domains-status-<date>]
# Output: status.tsv (one line per domain), summary on stdout.

set -eu
LIST=${1:?usage: domains-status.sh <list> [out dir]}
OUT=${2:-/root/domains-status-$(date -u +%Y%m%d-%H%M)}
FZ=${FZ:-/vg-snapshots/freeze-hostkey-20261123}
DEAD=${DEAD:-"14,18,20,22,24,26,27,29,30,32,33,34,37,38,51,52,53,54,55,59,60"}
PSQL=${PSQL:-"sudo -u vgmigr psql -d vgrealm -X -q -v ON_ERROR_STOP=1"}
mkdir -p "${OUT}"
awk 'NF {print $1 "\t" ($2 == "" ? "-" : $2)}' "${LIST}" | tr 'A-Z' 'a-z' | sort -u > "${OUT}/in.tsv"
echo "[i] $(wc -l < "${OUT}/in.tsv") domains from ${LIST}"

# the list goes in through COPY FROM STDIN: vgmigr cannot read files under /root
{
printf 'CREATE TEMP TABLE d (domain text, note text);\nCOPY d FROM STDIN;\n'
cat "${OUT}/in.tsv"
printf '\\.\n'
cat <<EOSQL
SELECT d.domain, d.note,
       CASE WHEN b.brigade_id IS NULL AND rc.n = 0 THEN 'GONE'
            WHEN b.brigade_id IS NULL THEN 'NO-MAIN'
            WHEN split_part(host(p.control_ip), '.', 3)::int IN (${DEAD}) THEN 'RESTORE'
            WHEN r.verdict = 'blocked_ru' THEN 'MOVE'
            WHEN r.verdict = 'partial' THEN 'WATCH'
            ELSE 'OK' END,
       coalesce(b.brigade_id::text, '-'), coalesce(split_part(host(p.control_ip), '.', 3), '-'),
       coalesce(host(b.endpoint_ipv4), '-'), coalesce(st.active_users_count, 0), coalesce(st.total_users_count, 0),
       coalesce(r.verdict || '@' || r.observed_on, '-'), rc.n
FROM d
LEFT JOIN brigades.brigades b ON b.domain_name = d.domain AND b.main
LEFT JOIN pairs.pairs p ON p.pair_id = b.pair_id
LEFT JOIN stats.brigades_stats st ON st.brigade_id = b.brigade_id AND st.instance_id = b.instance_id
LEFT JOIN LATERAL (SELECT e.verdict, e.observed_on FROM stats.endpoint_reachability e
                   WHERE e.endpoint_ipv4 = b.endpoint_ipv4 ORDER BY e.observed_on DESC LIMIT 1) r ON true
LEFT JOIN LATERAL (SELECT count(*) AS n FROM brigades.brigades x WHERE x.domain_name = d.domain) rc ON true
ORDER BY 3, 7 DESC, 1;
EOSQL
} | ${PSQL} -At -F'	' > "${OUT}/db.tsv"

# freeze: brigade ids (BASE32 home names) in the newest big snapshot json of every directory
: > "${OUT}/freeze-ids.txt"
if [ -d "${FZ}" ]; then
	find "${FZ}" -name '*.json' -size +100k -printf '%h %T@ %p\n' | sort -k1,1 -k2,2nr | awk '!s[$1]++ {print $3}' |
	while read -r f; do jq -r '.snaps[]?.brigade_id' "$f" 2>/dev/null; done | sort -u > "${OUT}/freeze-ids.txt"
fi
echo "[i] freeze ${FZ}: $(wc -l < "${OUT}/freeze-ids.txt") brigades"

python3 -I - "${OUT}/db.tsv" "${OUT}/freeze-ids.txt" > "${OUT}/status.tsv" <<'EOPY'
import base64, sys, uuid
fz = set(l.strip() for l in open(sys.argv[2]) if l.strip())
print("status\tdomain\tnote\tserver\taddress\tactive\tkeys\tlast_verdict\trows\tin_freeze\tbrigade_id")
for l in open(sys.argv[1]):
    f = l.rstrip("\n").split("\t")
    if len(f) < 10:
        continue
    dom, note, st, bid, srv, ip, act, keys, ver, rows = f[:10]
    inf = "-"
    if bid != "-":
        inf = "yes" if base64.b32encode(uuid.UUID(bid).bytes).decode().rstrip("=") in fz else "no"
    print("\t".join([st, dom, note, srv, ip, act, keys, ver, rows, inf, bid]))
EOPY

echo "== by status: brigades, active users, keys (RESTORE: how many are in the freeze)"
awk -F'\t' 'NR > 1 {n[$1]++; a[$1] += $6; k[$1] += $7; if ($10 == "yes") z[$1]++} END {for (s in n) printf "%-8s %4d brigades  %6d active  %6d keys  in_freeze %d\n", s, n[s], a[s], k[s], z[s]}' "${OUT}/status.tsv" | sort
echo "== by status and outside probe"
awk -F'\t' 'NR > 1 {c[$1 " / " $3]++} END {for (x in c) printf "%4d  %s\n", c[x], x}' "${OUT}/status.tsv" | sort -k2
echo "== RESTORE by size (active users)"
awk -F'\t' 'NR > 1 && $1 == "RESTORE" {a = $6; b = (a >= 50) ? "50+" : (a >= 30) ? "30-49" : (a >= 10) ? "10-29" : (a >= 5) ? "5-9" : "0-4"; n[b]++; s[b] += a} END {for (x in n) printf "%-6s %4d brigades  %6d active\n", x, n[x], s[x]}' "${OUT}/status.tsv" | sort
echo "[i] full table: ${OUT}/status.tsv"
