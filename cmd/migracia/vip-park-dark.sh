#!/bin/sh
# vip-park-dark.sh -- keep the parked (old) copies of the VIP brigades moved by vip-batch-move.sh dark: nothing on
# their blocked address answers from outside, except for one short monitor check a day.
#
# Why (03.12, Yusup; Kostya and Oleg saw it on their own servers): a blocked address that keeps answering stays
# blocked; a silent one gets released. The old copy is kept only as the probe that tells us the ban has lifted.
#
# Per address (from vip-batch/summary.tsv, moved more than DELAY_H (24) hours ago, then once per RECHECK_MIN):
#   1. vgrealm: the address still holds exactly one copy, non-main, same domain; otherwise logged gone/main, never
#      touched again;
#   2. its endpoint (control + 1): slot wgN, netns nswgN holds the address, nft present -> OPEN (drop the table);
#   3. monitor /check on the address; at least MINCHK (4) Russian probes answered and >= OKPCT (80) % of them got
#      through -> leave it OPEN for good (event "open": from here the daily ingest and reclaim-slots take over, as
#      for any parked copy); anything else -> CLOSE again (event "dark"). The number of probes varies (5, 9, 0/4
#      at night), so it is a share, never a fixed count;
#   4. the reading goes into stats.endpoint_reachability as TODAY's row (ok / blocked_ru / partial / no_listener,
#      ru_reachable/ru_total, median_probe_age_s = 0 marks a row written here). Fewer than MINCHK probes or no
#      answer: closed, nothing written. The ingest (~14:03 UTC) overwrites today's row with what the monitor saw
#      (no_listener for a dark address), so checks run only AFTER today's ingest: vip-dark.timer 14:00-23:58 UTC,
#      and the script waits until today's rows exist. 259 addresses fit (one per 2 min = 285 a window).
# CLOSE = one table in the slot's own netns, nothing else changes (services keep running, no files written):
#   table inet vg_dark { chain input { type filter hook input priority -5; policy accept;
#                                      ip daddr <address> ct direction original counter drop } }
# Every connection started from outside is dropped (TCP, UDP, ICMP); what the slot itself started still gets its
# replies. A reboot or wg-quick-ns restart of the slot removes the table = the address answers again until its
# next daily check closes it (fail-open, by design).
# The dark addresses STAY in the monitor feed: the monitor sees no_listener, so the ingest never records them 'ok'
# and reclaim-slots never takes them. Left out of the feed, the ingest would record them 'ok' (it marks everything
# the monitor did not report) and reclaim-slots would free a still-blocked address after 3 days.
#
# DB access (once, as postgres): GRANT USAGE ON SCHEMA stats TO vgadmin;
#                                GRANT SELECT, INSERT, UPDATE ON stats.endpoint_reachability TO vgadmin;
# Runs as vgadmin, one address at a time (vip-dark.timer: -max 1 every 2 min from 14:00 to 23:58 UTC):
#   sh vip-park-dark.sh -n -max 5      dry run: steps 1-2 read-only (no open, no close, no monitor)
#   sh vip-park-dark.sh -y -max 1      what the timer runs
#   sh vip-park-dark.sh -status        last state of every address, how many wait for their first 24 hours
#   sh vip-park-dark.sh -open <ip>     open now and never close again (a straggler complains, before a purge)
#   sh vip-park-dark.sh -skip <ip>     never touch this address (log only, nothing on the server)
# MONITOR_URL: from the environment or /home/vgadmin/.secret/vip-dark.env (not in the repository).
# Log: /home/vgadmin/vip-batch/dark.tsv, one line per event: <UTC time> <address> <domain> <event> <details>.
# Stop file /home/vgadmin/vip-dark.STOP: created on any unexpected error, the timer then does nothing.
ADM=vgadmin; BK=/home/${ADM}; VB=${BK}/vip-batch; SUMF=${VB}/summary.tsv; LOG=${VB}/dark.tsv; STOPF=${BK}/vip-dark.STOP
SSHO="-i ${BK}/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
DELAY_H=${DELAY_H:-24}; RECHECK_MIN=${RECHECK_MIN:-1380}; MINCHK=${MINCHK:-4}; OKPCT=${OKPCT:-80}; MININGEST=${MININGEST:-1000}
[ -r "${BK}/.secret/vip-dark.env" ] && . "${BK}/.secret/vip-dark.env"
MONITOR_URL=${MONITOR_URL:-""}
MODE=""; MAX=1; IPARG=""
while [ $# -gt 0 ]; do
	case "$1" in
		-n|-y|-status) MODE=${1#-}; shift ;;
		-open|-skip)   MODE=${1#-}; IPARG="$2"; shift 2 ;;
		-max)          MAX="$2"; shift 2 ;;
		*)             echo "[-] unknown argument: $1" >&2; exit 1 ;;
	esac
done
[ -n "${MODE}" ] || { sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
[ "$(id -un)" = "${ADM}" ] || { echo "[-] run as ${ADM}" >&2; exit 1; }
[ -s "${SUMF}" ] || { echo "[-] no ${SUMF}" >&2; exit 1; }
touch "${LOG}" || exit 1

q()      { psql -d vgrealm -X -q -t -A -F' ' -c "$1"; }
rsh()    { _rh=$1; shift; ssh ${SSHO} "ubuntu@${_rh}" "$@"; }
nextip() { echo "$1" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}'; }
# -n writes nothing: no log line, no stop file
ev()     { _l="$(date -u +%FT%TZ) $1 $2 $3 $4"; if [ "${MODE}" = n ]; then echo "DRY ${_l}"; else echo "${_l}" | tee -a "${LOG}"; fi; }
fail()   { ev "$1" "$2" error "$3"; [ "${MODE}" = n ] && return 1; touch "${STOPF}"; exit 1; }

# on the endpoint, as root: sh -s <probe|open|close> <slot> <address>; prints "OK dark=0|1 users24h=N" or "ERR ..."
REMOTE='act=$1; S=$2; a=$3; ns=ns$S
ip netns list | awk "{print \$1}" | grep -qx "$ns" || { echo "ERR no netns $ns"; exit 0; }
ip netns exec "$ns" ip -4 -o addr show | grep -qF " $a/" || { echo "ERR $a not in $ns"; exit 0; }
command -v nft >/dev/null || { echo "ERR no nft"; exit 0; }
case $act in
open)  ip netns exec "$ns" nft delete table inet vg_dark 2>/dev/null ;;
close) printf "table inet vg_dark\ndelete table inet vg_dark\ntable inet vg_dark {\n\tchain input {\n\t\ttype filter hook input priority -5; policy accept;\n\t\tip daddr %s ct direction original counter drop\n\t}\n}\n" "$a" | ip netns exec "$ns" nft -f - || { echo "ERR nft rejected the table"; exit 0; } ;;
esac
d=0; ip netns exec "$ns" nft list table inet vg_dark >/dev/null 2>&1 && d=1
f=/opt/xray-$S/authdb.log; s=$(( $(date +%s) - 86400 ))
u=-; [ -r "$f" ] && u=$(awk -v s=$s "\$4 >= s" "$f" | wc -l)
echo "OK dark=$d users24h=$u"'

# the parked copy on <address>: sets dom ep slot, or logs why not and returns 1
locate() {
	set -- $(q "SELECT b.main, b.domain_name, host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.endpoint_ipv4 = '$1'")
	[ $# -eq 0 ] && { ev "${a}" "${dom}" gone "no brigade on the address"; return 1; }
	[ $# -eq 3 ] || { fail "${a}" "${dom}" "more than one row on the address"; return 1; }
	ep=$(nextip "$3")
	slot=$(rsh "${ep}" "grep -lwF ${a} /etc/wg-quick-ns.env.wg* | sed 's/.*\\.//'" 2>/dev/null < /dev/null | head -n 1)
	# a main again (moved back, reverse switch): make sure it is not left dark, then never touch it again
	if [ "$1" != f ]; then
		r=-; [ -n "${slot}" ] && [ "${MODE}" != n ] && r=$(remote open)
		ev "${a}" "${dom}" main "a main again: $2 ${slot:-noslot} ${r}"; return 1
	fi
	[ "$2" = "${dom}" ] || { fail "${a}" "${dom}" "the copy belongs to $2"; return 1; }
	[ -n "${slot}" ] || { fail "${a}" "${dom}" "no slot for the address on ${ep}"; return 1; }
}
remote() { rsh "${ep}" "sudo sh -s $1 ${slot} ${a}" 2>&1 <<EOF
${REMOTE}
EOF
}

case "${MODE}" in
status)
	cut=$(date -u -d "-${DELAY_H} hours" +%FT%TZ)
	awk -v cut="${cut}" 'FILENAME == ARGV[1] { st[$2] = $4; next }
		$1 ~ /^20.*Z$/ && / -> / { if ($1 > cut) w[$3] = 1; else m[$3] = 1 }
		END { for (a in m) c[a in st ? st[a] : "first check due"]++; for (a in w) c["moved < 24 h ago"]++
		      for (k in c) print c[k], k }' "${LOG}" "${SUMF}" | sort -k2
	ls "${STOPF}" 2>/dev/null && echo "^ stop file present: the timer does nothing"
	exit 0 ;;
open|skip)
	a=${IPARG}; dom=$(awk -v a="${a}" '$3 == a && / -> / {d = $2} END {print d}' "${SUMF}")
	[ -n "${dom}" ] || { echo "[-] ${a} is not an old address in ${SUMF}" >&2; exit 1; }
	[ "${MODE}" = skip ] && { ev "${a}" "${dom}" skip "by hand"; exit 0; }
	locate "${a}" || exit 0
	r=$(remote open); case "${r}" in OK\ dark=0*) ev "${a}" "${dom}" manual "${slot} ${r#OK }" ;; *) fail "${a}" "${dom}" "open: ${r}" ;; esac
	exit 0 ;;
esac

[ -e "${STOPF}" ] && { echo "stop file ${STOPF} present, nothing done"; exit 0; }
[ "${MODE}" = n ] || [ -n "${MONITOR_URL}" ] || { echo "[-] MONITOR_URL not set (${BK}/.secret/vip-dark.env)" >&2; exit 1; }
exec 9> "${VB}/.dark.lock"; flock -n 9 || { echo "another vip-park-dark is running"; exit 0; }
ing=$(q "SELECT count(*) FROM stats.endpoint_reachability WHERE observed_on = (now() AT TIME ZONE 'UTC')::date AND median_probe_age_s <> 0" 2>&1)
case "${ing}" in
	[0-9]*) [ "${MODE}" = n ] && echo "DRY stats.endpoint_reachability readable, today's ingest rows: ${ing}"
	        [ "${MODE}" = n ] || [ "${ing}" -ge "${MININGEST}" ] || { echo "today's ingest not in yet (${ing} rows), nothing done"; exit 0; } ;;
	*)      [ "${MODE}" = n ] && echo "DRY no access to stats.endpoint_reachability: ${ing}" || fail - - "no access to stats.endpoint_reachability: ${ing}" ;;
esac

# due: moved more than DELAY_H ago; never checked, or last dark/error more than RECHECK_MIN ago; oldest check first
cut=$(date -u -d "-${DELAY_H} hours" +%FT%TZ); rc=$(date -u -d "-${RECHECK_MIN} minutes" +%FT%TZ)
awk -v cut="${cut}" -v rc="${rc}" 'FILENAME == ARGV[1] { t[$2] = $1; st[$2] = $4; next }
	$1 ~ /^20.*Z$/ && / -> / && $1 <= cut { d[$3] = $2 }
	END { for (a in d) { if (st[a] ~ /^(open|gone|main|manual|skip)$/ || (a in t && t[a] > rc)) continue
	      print (a in t ? t[a] : "0"), a, d[a] } }' "${LOG}" "${SUMF}" | sort | head -n "${MAX}" > "${VB}/.dark.due"

n=0
while read -r _ a dom <&3; do
	locate "${a}" < /dev/null || continue
	if [ "${MODE}" = n ]; then echo "DRY ${a} ${dom} ${ep} ${slot}: $(remote probe)"; n=$((n + 1)); continue; fi
	r=$(remote open); case "${r}" in OK\ dark=0*) ;; *) fail "${a}" "${dom}" "open: ${r}" ;; esac
	u=${r##*users24h=}; sleep 5
	j=$(curl -sS --max-time 30 -X POST -H 'Content-Type: application/json' --data "{\"target\":\"${a}\"}" "${MONITOR_URL}" 2>/dev/null)
	set -- $(echo "${j}" | jq -r '"\(.verdict // "none") \(.reachable_from // 0) \(.checked_from // 0)"' 2>/dev/null)
	v=${1:-none}; rf=${2:-0}; cf=${3:-0}
	# the verdict for the table: ok only by our share rule; too few probes or no answer -> nothing recorded
	dv=-; if [ "${v}" != none ] && [ "${cf}" -ge "${MINCHK}" ]; then
		if [ $((rf * 100)) -ge $((cf * OKPCT)) ]; then dv=ok; else case "${v}" in blocked_ru|partial|no_listener) dv=${v} ;; *) dv=partial ;; esac; fi
	fi
	if [ "${dv}" != ok ]; then r=$(remote close); case "${r}" in OK\ dark=1*) ;; *) fail "${a}" "${dom}" "close (left OPEN): ${r}" ;; esac; fi
	if [ "${dv}" != - ]; then
		db=$(q "INSERT INTO stats.endpoint_reachability AS r (endpoint_ipv4, observed_on, verdict, ru_reachable, ru_unreachable, ru_total, generated_at, median_probe_age_s)
			VALUES ('${a}', (now() AT TIME ZONE 'UTC')::date, '${dv}', ${rf}, $((cf - rf)), ${cf}, now() AT TIME ZONE 'UTC', 0)
			ON CONFLICT (endpoint_ipv4, observed_on) DO UPDATE SET verdict = EXCLUDED.verdict, reference = NULL, ru_reachable = EXCLUDED.ru_reachable,
			ru_unreachable = EXCLUDED.ru_unreachable, ru_no_data = NULL, ru_total = EXCLUDED.ru_total, generated_at = EXCLUDED.generated_at,
			median_probe_age_s = 0, observed_at = now() AT TIME ZONE 'UTC'" 2>&1) && db=${dv} || db="FAILED ${db}"
	else db="not written"; fi
	ev "${a}" "${dom}" "$([ "${dv}" = ok ] && echo open || echo dark)" "${slot} ${v} RU ${rf}/${cf} users24h=${u} db=${db}"
	case "${db}" in FAILED*) touch "${STOPF}"; exit 1 ;; esac
	n=$((n + 1))
done 3< "${VB}/.dark.due"
echo "done: ${n}"
