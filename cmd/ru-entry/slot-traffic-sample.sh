#!/bin/sh
# slot-traffic-sample.sh -- traffic of ONE brigade slot over time, from interface byte counters in the slot's
# namespace (no tcpdump, no user addresses: only totals and connection counts). Run on the head node as vgadmin.
#
#   sh slot-traffic-sample.sh <endpoint ip> <slot wgN> [interval s, default 300] [samples, default 12] > out.tsv
#
# One ssh per sample to one internal address. Columns (tab separated): UTC time, seconds since the previous sample,
# MB in, MB out (all slot interfaces except lo), average Mbit/s (in+out), established TCP connections in the slot,
# of them from the RU entry 45.9.16.50. Before/after comparison: run it with the brigade direct, then again behind
# the entry, at similar hours; compare Mbit/s per established connection.
set -eu
EP=${1:?endpoint ip}; WG=${2:?slot wgN}; IV=${3:-300}; N=${4:-12}
SSHO="-i ${HOME}/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8"
sample() {
	ssh ${SSHO} "ubuntu@${EP}" "sudo ip netns exec ns${WG} sh -s" <<'EOS'
awk 'NR>2 { gsub(":", " "); if ($1 != "lo") { rx += $2; tx += $10 } } END { printf "%d %d ", rx, tx }' /proc/net/dev
e=$(ss -tn state established | tail -n +2 | wc -l); v=$(ss -tn state established | grep -c '45\.9\.16\.50' || true); echo "$e $v"
EOS
}
printf 'utc\tsec\tMB_in\tMB_out\tMbit_s\testab\tvia_entry\n'
set -- $(sample); prx=$1; ptx=$2; pt=$(date +%s)
i=0
while [ "$i" -lt "$N" ]; do
	sleep "$IV"
	s=$(sample) || { echo "# $(date -u +%H:%M) sample failed"; i=$((i + 1)); continue; }
	set -- $s
	now=$(date +%s); dt=$((now - pt))
	awk -v t="$(date -u +%H:%M)" -v dt="$dt" -v rx="$1" -v tx="$2" -v prx="$prx" -v ptx="$ptx" -v e="$3" -v v="$4" \
		'BEGIN { di = (rx - prx) / 1e6; dout = (tx - ptx) / 1e6; printf "%s\t%d\t%.1f\t%.1f\t%.2f\t%d\t%d\n", t, dt, di, dout, (di + dout) * 8 / dt, e, v }'
	prx=$1; ptx=$2; pt=$now; i=$((i + 1))
done
