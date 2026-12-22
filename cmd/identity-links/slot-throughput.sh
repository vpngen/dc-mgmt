#!/bin/sh
# slot-throughput.sh -- how many bits per second the slots of an endpoint really move, right now.
#
# The monitor only says whether an address answers; throttling (TCP and the Reality handshake pass,
# data starves — 21.10, F21) is invisible to it. This reads the byte counters of every slot's external
# interface (the one holding the slot's EXT_IP: the public address on a classic endpoint, the
# 172.31.N.2 corridor on a two-seat endpoint), waits, reads them again and prints Mbit/s per slot and
# per endpoint. Several endpoints are sampled at the same time, so two servers with the same number of
# users can be compared in one window: bits per second per active user.
#
# Read-only (counters only). Run as vgadmin on the head node:
#   ./slot-throughput.sh [-s 60] <endpoint> [<endpoint> ...]
#   ./slot-throughput.sh -s 60 10.30.2.33 10.30.2.9 10.30.21.5 10.30.21.33
# Users per pair come from the stats schema (vgmigr): see BAREMETAL-TECH-CONTEXT.md.

SEC=60
[ "$1" = "-s" ] && { SEC="$2"; shift 2; }
[ $# -ge 1 ] || { echo "usage: $0 [-s seconds] <endpoint> [<endpoint> ...]" >&2; exit 2; }
KEY=${KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
SSH=${SSH:-ssh}
SSHO="-o IdentitiesOnly=yes -o IdentityFile=${KEY} -o BatchMode=yes -o ConnectTimeout=8"
W=$(mktemp -d) || exit 2
trap 'rm -rf "${W}"' EXIT

cat > "${W}/remote.sh" <<'EOF'
{
S=$1
snap() {
	for e in /etc/wg-quick-ns.env.wg*; do
		n=${e##*.}; ip=$(sed -n 's/^EXT_IP=//p' "$e" | head -n 1); [ -n "$ip" ] || continue
		d=$(ip -n "ns$n" -o -4 addr show 2>/dev/null | awk -v a="$ip/" 'index($4, a) == 1 { sub(/@.*/, "", $2); print $2; exit }')
		[ -n "$d" ] || continue
		ip -n "ns$n" -s -j link show dev "$d" 2>/dev/null | jq -r --arg n "$n" --arg ip "$ip" '.[0] | "\($n) \($ip) \(.stats64.rx.bytes) \(.stats64.tx.bytes)"'
	done
}
snap > "/tmp/.tp0.$$"; sleep "$S"; snap > "/tmp/.tp1.$$"
awk -v s="$S" -v h="$(hostname)" '
NR == FNR { r0[$1] = $3; t0[$1] = $4; ip[$1] = $2; next }
{ dr = $3 - r0[$1]; dt = $4 - t0[$1]; if (dr < 0) dr = 0; if (dt < 0) dt = 0; n++
  printf "   %-5s %-16s rx %7.2f  tx %7.2f Mbit/s\n", $1, ip[$1], dr * 8 / s / 1e6, dt * 8 / s / 1e6; R += dr; T += dt }
END { printf "   TOTAL %s: slots %d  rx %.2f  tx %.2f Mbit/s  over %ss\n", h, n, R * 8 / s / 1e6, T * 8 / s / 1e6, s }
' "/tmp/.tp0.$$" "/tmp/.tp1.$$"
rm -f "/tmp/.tp0.$$" "/tmp/.tp1.$$"
exit 0
}
EOF

# one ssh per endpoint, all at once, so every endpoint sees the same window
for ep in "$@"; do
	( timeout $((SEC + 60)) ${SSH} ${SSHO} "ubuntu@${ep}" "sudo sh -s -- ${SEC}" < "${W}/remote.sh" > "${W}/${ep}.out" 2>"${W}/${ep}.err" \
	  || echo "   (ssh to ${ep} failed: $(head -n 1 "${W}/${ep}.err"))" >> "${W}/${ep}.out" ) &
done
wait
for ep in "$@"; do echo "== ${ep} ($(date -u +%H:%M:%S) UTC)"; cat "${W}/${ep}.out"; done
echo "TOTALS:"; grep -h 'TOTAL' "${W}"/*.out | sed 's/^   //'
