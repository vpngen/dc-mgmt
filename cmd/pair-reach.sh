#!/bin/sh
# pair-reach.sh -- per pair: how many of the pair's users actually reach the endpoint right now.
#
# Input (made by vgmigr, who can read stats): a TSV "control mains mau pct_seen_1h" per pair.
# For every pair it runs conn-quality.sh on the endpoint (control + 1; read-only: kernel TCP state of
# established user connections, no outside probes) and prints one line per pair plus a per-server
# summary: share of the pair's 30-day users connected now, brigades seen in the last hour, loss, RTT,
# median delivery. A banned range shows a low share at normal quality; throttling shows high loss.
#
# Run as vgadmin on the head node:
#   ./pair-reach.sh /tmp/pairs-17-66.tsv            (conn-quality.sh must be in the same directory)
IN=${1:?usage: pair-reach.sh <tsv: control mains mau pct_seen_1h>}
KEY=${KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
CQ=${CQ:-"$(dirname "$0")/conn-quality.sh"}
[ -r "$CQ" ] || { echo "no $CQ" >&2; exit 1; }
printf '%-13s %5s %6s %7s %8s %7s %6s %6s %8s\n' control mains mau seen1h clients share loss rtt median
while IFS="$(printf '\t')" read -r ctl mains mau pct; do
	[ -n "$ctl" ] || continue
	ep=$(echo "$ctl" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')
	out=$(ssh -o BatchMode=yes -o ConnectTimeout=10 -i "$KEY" "ubuntu@$ep" 'sudo timeout 60 sh -s' < "$CQ" 2>/dev/null)
	cl=$(echo "$out" | sed -n 's/.*client_ips=\([0-9]*\).*/\1/p'); cl=${cl:-0}
	lo=$(echo "$out" | sed -n 's/.*with_loss=\([0-9]*\)%.*/\1/p')
	rt=$(echo "$out" | sed -n 's/.*avg_rtt=\([0-9]*\)ms.*/\1/p')
	me=$(echo "$out" | sed -n 's/.*median=\([0-9]*\) kbit.*/\1/p')
	sh=$(awk -v c="$cl" -v m="$mau" 'BEGIN { if (m > 0) printf "%.1f%%", 100 * c / m; else print "-" }')
	printf '%-13s %5s %6s %6s%% %8s %7s %5s%% %5sms %8s\n' "$ctl" "$mains" "$mau" "$pct" "$cl" "$sh" "${lo:--}" "${rt:--}" "${me:--}"
done < "$IN" | tee /tmp/pair-reach.out
echo "== per server: pairs, users, clients now, share, avg seen_1h"
awk 'NR > 0 && $1 ~ /^10\./ { split($1, o, "."); s = o[3]; p[s]++; u[s] += $3; c[s] += $5; h[s] += $4 + 0 }
	END { for (s in p) printf "  10.30.%-4s pairs=%-3d mau=%-6d clients=%-5d share=%.1f%%  avg_seen_1h=%.0f%%\n", s, p[s], u[s], c[s], (u[s] ? 100 * c[s] / u[s] : 0), h[s] / p[s] }' /tmp/pair-reach.out
