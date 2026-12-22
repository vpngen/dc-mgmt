#!/bin/sh
# restore-candidates.sh -- from a domains-status.sh table, keep the brigades worth restoring from the Hostkey freeze:
# status RESTORE, in the freeze, and their users' keys carry the brigade DOMAIN (brigade.json .endpoint_domain in the
# 20.11 backup of the dead control node). A brigade whose keys carry the bare IP is useless to restore elsewhere:
# its users' keys would still point at the dead address. Read-only; writes the filtered table to stdout.
#
# Run as root on the head node:  sh restore-candidates.sh <status.tsv> [max] > restore-status.tsv
#   max: keep at most this many, biggest (active users) first; default all.
# stderr: counts per reason. Output keeps the status.tsv columns, so plan-freeze-restore.sh reads it as is.
set -eu
ST=${1:?status.tsv}; MAX=${2:-100000}; BK=/home/vgadmin
head -n 1 "$ST"
tail -n +2 "$ST" | awk -F'\t' '$1 == "RESTORE" && $10 == "yes"' | sort -t"$(printf '\t')" -k6,6nr | while IFS='	' read -r st dom note srv ip act keys ver rows inf bid; do
	ctl=$(sudo -u vgmigr psql -d vgrealm -X -At -c "SELECT host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.brigade_id = '${bid}' AND b.main" < /dev/null)
	h=$(python3 -I -c "import base64,uuid,sys;print(base64.b32encode(uuid.UUID(sys.argv[1]).bytes).decode().rstrip('='))" "$bid")
	C=${BK}/backup-${srv}-20261120/ctl-${ctl}.tgz
	if [ ! -s "$C" ]; then echo "no-backup $dom" >&2; continue; fi
	kd=$(tar -xzOf "$C" "${h}/brigade.json" 2>/dev/null | jq -r '.endpoint_domain // ""' 2>/dev/null)
	if [ "$kd" = "$dom" ]; then printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$st" "$dom" "$note" "$srv" "$ip" "$act" "$keys" "$ver" "$rows" "$inf" "$bid"
	else echo "skip ${dom}: endpoint_domain='${kd}' (empty = keys on the IP, or not in the 20.11 backup)" >&2; fi
done | head -n "$MAX"
