#!/bin/sh
# relay-direct.sh -- send brigades behind an RU entry back DIRECT: remove their relay DNS lines once their own address
# is clean again by the monitor's live snapshot. (18.12: 66/70 unblocked while vg-ru-2 is capped at ~300 Mbit/s.)
#
# Run as root on the head node:
#   sh relay-direct.sh -srv "66 70" -n               candidates per server, list in $OUT/candidates.txt
#   sh relay-direct.sh -srv "66 70" -y -batch 150    remove the first 150 (most active users first), backup + reload
# A candidate: has a relay line, is a main on a control in 10.30.<srv>.0/24, and the monitor's live verdict for its own
# address is neither blocked_ru nor partial. Rollback: as domain-generate on the DNS server, cat the printed
# .bak-direct-* back over the relay file and touch ~/domain-generate.reload. The entry node's rules are not touched,
# so going back behind the entry is DNS only.
# Network: one GET to our monitor's API, one psql, two ssh to the internal DNS server. Nothing touches brigade addresses.
set -u
SRV=""; MODE=""; BATCH=150
while [ $# -gt 0 ]; do
	case "$1" in
		-srv)   SRV="$2"; shift 2 ;;
		-batch) BATCH="$2"; shift 2 ;;
		-n)     MODE=n; shift ;;
		-y)     MODE=y; shift ;;
		*)      echo "[-] unknown argument: $1" >&2; exit 1 ;;
	esac
done
[ -n "${SRV}" ] && [ -n "${MODE}" ] || { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
CONFDIR=${CONFDIR:-/etc/vg-dc-stats}; . "${CONFDIR}/endpoints-feed.env"
STATUS_URL=${STATUS_URL:-"${API_URL}/status?select=problems&nodes=1"}
OUT=${OUT:-/root/ru-portmap/direct}; mkdir -p "${OUT}"
RF=domain-generate-relay-virt-bm-hz-01.csv
dns() { sudo -u vgvpnapi -H ssh -o BatchMode=yes -o ConnectTimeout=10 domain-generate@192.168.255.250 "$@"; }
W=$(mktemp -d); trap 'rm -rf "${W}"' EXIT

curl -sS -f -m 60 -H "Authorization: Bearer ${API_TOKEN}" "${STATUS_URL}" > "${W}/s.json" || { echo "[-] monitor API failed" >&2; exit 1; }
echo "[i] monitor snapshot $(jq -r '.generated_at' < "${W}/s.json")"
jq -r '.addresses[] | select(.verdict == "blocked_ru" or .verdict == "partial") | .ip' < "${W}/s.json" | sort -u > "${W}/bad"
cond=""; for s in ${SRV}; do cond="${cond:+${cond} OR }p.control_ip << '10.30.${s}.0/24'"; done
( cd /tmp && sudo -u vgmigr psql -d vgrealm -X -At -F' ' -c "SELECT b.domain_name, host(coalesce(ss.public_ipv4, b.endpoint_ipv4)), split_part(host(p.control_ip), '.', 3), coalesce(bs.active_users_count, 0) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id LEFT JOIN pairs.shared_seats ss ON ss.identity_ipv4 = b.endpoint_ipv4 LEFT JOIN stats.brigades_stats bs ON bs.brigade_id = b.brigade_id AND bs.instance_id IS NOT DISTINCT FROM b.instance_id WHERE b.main AND b.domain_name IS NOT NULL AND (${cond})" < /dev/null ) > "${W}/mains"
dns -n "cat ${RF}" | tr -d '\r' > "${W}/relay"
[ -s "${W}/relay" ] || { echo "[-] could not read the relay file" >&2; exit 1; }

# all: domain own_ip server active_users entry_address ok|bad, most active first
awk -F'[ ;]' 'FILENAME == ARGV[1] {bad[$1] = 1; next} FILENAME == ARGV[2] {r[$1] = $2; next}
	($1 in r) {print $1, $2, $3, $4, r[$1], (($2 in bad) ? "bad" : "ok")}' "${W}/bad" "${W}/relay" "${W}/mains" | sort -k4,4nr > "${W}/all"
echo "[i] relay lines $(wc -l < "${W}/relay"); behind an entry from servers ${SRV}: $(wc -l < "${W}/all")"
echo "    server state   brigades  active_users"
awk '{k = $3 " " $6; n[k]++; m[k] += $4} END {for (k in n) printf "    %-13s %6d  %8d\n", k, n[k], m[k]}' "${W}/all" | sort
awk '$6 == "ok"' "${W}/all" > "${OUT}/candidates.txt"
echo "[i] candidates (own address clean now): $(wc -l < "${OUT}/candidates.txt"), active users $(awk '{s += $4} END {print s + 0}' "${OUT}/candidates.txt") -> ${OUT}/candidates.txt"
[ "${MODE}" = y ] || exit 0

head -n "${BATCH}" "${OUT}/candidates.txt" | awk '{print $1}' > "${W}/batch"
k=$(($(wc -l < "${W}/batch"))); [ "${k}" -gt 0 ] || { echo "nothing to do"; exit 0; }
T=$(date -u +%m%d-%H%M%S); cp "${W}/batch" "${OUT}/batch-${T}.txt"
{
	echo "F=${RF}; T=${T}; K=${k}; B=\${F}.bak-direct-\${T}"
	echo "cat > /tmp/rd-\${T}.txt <<'EOL'"; cat "${W}/batch"; echo "EOL"
	cat <<'EOR'
cp -p $F $B || exit 1
awk -F';' 'NR == FNR {d[$1] = 1; next} ($1 in d) {next} {print}' /tmp/rd-$T.txt $B > $F.new
n=$(( $(wc -l < $B) - $(wc -l < $F.new) ))
if [ $n -eq $K ]; then cat $F.new > $F && touch ~/domain-generate.reload && echo "applied: removed $n, relay now $(wc -l < $F), backup $B"; else echo "STOP: would remove $n, expected $K - nothing changed"; fi
rm -f $F.new /tmp/rd-$T.txt
EOR
} | dns 'sh -s' | tee -a "${OUT}/applied.log"
echo "[i] batch list ${OUT}/batch-${T}.txt ($(awk 'NR == FNR {b[$1] = 1; next} ($1 in b) {s += $4} END {print s + 0}' "${OUT}/batch-${T}.txt" "${OUT}/candidates.txt") active users)"
