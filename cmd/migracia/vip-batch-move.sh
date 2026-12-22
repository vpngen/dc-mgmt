#!/bin/sh
# vip-batch-move.sh -- move a list of blocked VIP brigades onto server 5 (10.30.5), strictly one after another,
# with the checks we do by hand for one brigade (fp snapshot -> migr-one-blocked -> fp compare -> DNS -> cert).
#
# Why (03.12): the monitor's 02.12 run put 1201 addresses into blocked_ru in one day (usual 50-110): every old
# ColoCenter range at once (66, 67, 69, 70). VIP: 152 mains on 69, 107 on 67/5.253.237. Server 5 was not hit
# and carries the RU-services block (cmd/host-rublock) since 02.12.
# Pace (Yusup 03.12): one brigade every 10 min (vip-rotate.timer runs -max 1), at most CAP (30) new brigades per
# target /24 per UTC day, biggest brigades first (-rank) - a /24 must not fill up in one burst.
#
# List line: <server> <current address> <domain> [active users]   (vip-blocked-MMDD.txt from the 03.12 query)
# Per brigade:
#   1. still the main on that address? otherwise SKIP (moved already);
#   2. vgadmin: slot on the source endpoint, seat-vless-fp "old";
#   3. target /24 of server 5 with the fewest arrivals today and under CAP (pairs .4-.32 = 172.121.4, .36-.66 =
#      104.252.230, .34 straddles both and is never used); in it the active pair with the most free addresses;
#   4. vgmigr: migr-one-blocked -n first: SKIP if the monitor now says reachable from >= 8 of the probes;
#      then the same with -y; STOP unless "Success" and the planned pair;
#   5. seat-vless-fp "new" on the target, compare: STOP if only_old > 0 (users lost VLESS: adopt from the parked
#      old copy before going on);
#   6. DNS at the zone's own NS, dehydrated-ns@<slot>, wait for the certificate.
# Every STOP also creates the stop file, so the timer halts instead of hitting the same problem every 10 minutes.
# Never run two copies at once, and not while vg-dc-migr-rotate runs (concurrent migrations double-book a slot);
# a manual move meanwhile: touch the stop file, wait until vip-rotate.service is inactive, move, remove the file.
#
# Runs as vgadmin (no root): its own ssh key, psql on vgrealm, seat-vless-fp; the one thing it may do as vgmigr is
# /home/vgmigr/migr-one-blocked.sh, through /etc/sudoers.d/vgadmin-vip-rotate:
#   vgadmin ALL=(vgmigr) NOPASSWD: /home/vgmigr/migr-one-blocked.sh
#   sh vip-batch-move.sh -rank -list vip-blocked-1203.txt > vip-rotate.list   users active in 24 h, biggest first
#   sh vip-batch-move.sh -list vip-rotate.list -n -max 5        dry run: steps 1-4 with migr -n
#   sh vip-batch-move.sh -list vip-rotate.list -y -max 1        one brigade (what the timer runs)
# Everything in /home/vgadmin/vip-batch/: moves.tsv (date net domain new_ip), skipped.tsv, summary.tsv (one line per
# brigade), <UTC date>/<domain>.log, the lock. Stop file: /home/vgadmin/vip-batch.STOP.
# Env (17.12, VIPs off a dying Private Layer server that are NOT blocked): MOVE_REACHABLE=1 moves them even when the
# monitor says reachable; STOPF=<other file> runs by hand while the timer's stop file stays in place.
ADM=vgadmin; MIG=vgmigr; BK=/home/${ADM}; MIGR=/home/${MIG}/migr-one-blocked.sh; VB=${BK}/vip-batch
SSHO="-i ${BK}/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
STOPF=${STOPF:-${BK}/vip-batch.STOP}; STATE=${VB}/moves.tsv; SKIPS=${VB}/skipped.tsv; CAP=${CAP:-30}
NETS="172.121.4.0/24:10.30.5.4:10.30.5.32 104.252.230.0/24:10.30.5.36:10.30.5.66"
LIST=""; MODE=""; MAX=0
while [ $# -gt 0 ]; do
	case "$1" in
		-list) LIST="$2"; shift 2 ;;
		-max)  MAX="$2"; shift 2 ;;
		-n)    MODE=n; shift ;;
		-y)    MODE=y; shift ;;
		-rank) MODE=rank; shift ;;
		*)     echo "[-] unknown argument: $1" >&2; exit 1 ;;
	esac
done
[ -n "${LIST}" ] && [ -s "${LIST}" ] && [ -n "${MODE}" ] || { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
[ "$(id -un)" = "${ADM}" ] || { echo "[-] run as ${ADM}" >&2; exit 1; }
[ -s "${BK}/seat-vless-fp.sh" ] || { echo "[-] missing ${BK}/seat-vless-fp.sh" >&2; exit 1; }
[ "${MODE}" = rank ] || sudo -n -u "${MIG}" -l "${MIGR}" >/dev/null 2>&1 || { echo "[-] no sudo rule: ${ADM} -> ${MIG} ${MIGR}" >&2; exit 1; }

q()      { psql -d vgrealm -X -q -t -A -F' ' -c "$1"; }
rsh()    { _rh=$1; shift; ssh ${SSHO} "ubuntu@${_rh}" "$@"; }
nextip() { echo "$1" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}'; }
b32()    { python3 -I -c 'import base64, sys, uuid; print(base64.b32encode(uuid.UUID(sys.argv[1]).bytes).decode().rstrip("="))' "$1"; }
slotof() { rsh "$1" "grep -lwF $2 /etc/wg-quick-ns.env.wg* | sed 's/.*\\.//'" 2>/dev/null | head -n 1; }
fp()     { rsh "$1" "sudo sh -s $2=/opt/xray-$3/config.json" < "${BK}/seat-vless-fp.sh" 2>/dev/null; }
stop()   { echo "$1 STOP $2" | tee -a "${SUM}"; touch "${STOPF}"; exit 1; }

# -rank: users active in the last 24 h per brigade (brigade.json on its control), biggest first
if [ "${MODE}" = rank ]; then
	since=$(date -u -d '-1 day' +%FT%T)
	while read -r srv ip dom _ <&3; do
		case "${srv}" in ""|\#*) continue ;; esac
		set -- $(q "SELECT b.brigade_id, host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.domain_name = '${dom}' AND b.main")
		act=$( [ -n "${2:-}" ] && rsh "$2" "sudo jq --arg s '${since}' '[.users[] | select((.quotas.last_activity.total // \"0001\") >= \$s)] | length' /home/$(b32 "$1")/brigade.json" 2>/dev/null)
		echo "${srv} ${ip} ${dom} ${act:-0}"
	done 3< "${LIST}" < /dev/null | sort -k4,4nr
	exit 0
fi

systemctl is-active --quiet vg-dc-migr-rotate.service && { echo "[-] vg-dc-migr-rotate is running" >&2; exit 1; }
[ -e "${STOPF}" ] && { echo "stop file ${STOPF} present, nothing done"; exit 0; }
LOGD=${VB}/$(date -u +%F); SUM=${VB}/summary.tsv
mkdir -p "${LOGD}" "${BK}/tmp" && touch "${STATE}" "${SKIPS}" "${SUM}" || { echo "[-] cannot write ${VB}" >&2; exit 1; }
exec 9> "${VB}/.lock"; flock -n 9 || { echo "another vip-batch-move is running"; exit 0; }
today=$(date -u +%F)

# target /24: fewest arrivals today, under CAP; prints "net lo hi" or nothing
pick_net() {
	for spec in ${NETS}; do
		net=${spec%%:*}; c=$(awk -v d="${today}" -v n="${net}" '$1 == d && $2 == n' "${STATE}" | wc -l)
		[ "${c}" -lt "${CAP}" ] && echo "${c} ${spec}"
	done | sort -n | head -n 1 | awk '{print $2}' | tr ':' ' '
}

n=0
# the list on fd 3, the loop's stdin /dev/null: an ssh without its own input would eat the list (28.11 lesson)
while read -r srv ip dom act <&3; do
	case "${srv}" in ""|\#*) continue ;; esac
	[ -e "${STOPF}" ] && { echo "stop file ${STOPF} found, ending before ${dom}"; break; }
	[ "${MAX}" -gt 0 ] && [ "${n}" -ge "${MAX}" ] && break
	L=${LOGD}/${dom}.log

	# 1. still there?
	set -- $(q "SELECT host(b.endpoint_ipv4), host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.domain_name = '${dom}' AND b.main")
	[ "${1:-}" = "${ip}" ] || continue    # moved already (by us or by hand): silently next
	octl=$2; oep=$(nextip "${octl}")
	grep -qx "${today} ${dom}" "${SKIPS}" && continue    # the monitor said reachable earlier today: ask again tomorrow

	# 3 first: is there room today at all?
	set -- $(pick_net)
	[ -n "${1:-}" ] || { echo "cap ${CAP}/day reached on every target /24, nothing more today"; break; }
	net=$1; lo=$2; hi=$3
	# never the brigade's own pair: a move onto its own control destroys the brigade (same-control trap, 11.2026)
	pair=$(q "SELECT host(p.control_ip) FROM pairs.pairs p WHERE p.is_active AND p.control_ip BETWEEN '${lo}' AND '${hi}' AND p.control_ip <> '${octl}' ORDER BY (SELECT count(*) FROM pairs.pairs_endpoints_ipv4 e WHERE e.pair_id = p.pair_id) - (SELECT count(*) FROM brigades.brigades b WHERE b.pair_id = p.pair_id) DESC, p.control_ip LIMIT 1")
	[ -n "${pair}" ] || stop "${dom}" "no active pair in ${net}"

	# 2. old fingerprint
	S=$(slotof "${oep}" "${ip}"); [ -n "${S}" ] || stop "${dom}" "no slot for ${ip} on ${oep}"
	FPO=${BK}/tmp/fp-${dom}-old.txt; fp "${oep}" old "${S}" > "${FPO}"
	bk=$(sed -n 's/^S old .* clients=\([0-9]*\).*/\1/p' "${FPO}"); [ -n "${bk}" ] || stop "${dom}" "fp old failed on ${oep} ${S}"

	# 4. dry run, then the move
	mig() { sudo -n -u "${MIG}" -H "${MIGR}" "${dom}" -force -vip -ctrl "${pair}/32" -min-free 0 -attempts 1 "$1"; }
	mig -n > "${L}" 2>&1
	to=$(sed -n 's/.*to pair *\([0-9.]*\).*/\1/p' "${L}" | head -n 1)
	[ "${to}" = "${pair}" ] || stop "${dom}" "dry run did not plan ${pair} (log ${L})"
	set -- $(sed -n 's/.*checked: *\([0-9]*\)\/\([0-9]*\) reachable.*/\1 \2/p' "${L}" | head -n 1)
	if [ "${MOVE_REACHABLE:-0}" != 1 ] && [ "${1:-0}" -ge 8 ]; then echo "${today} ${dom}" >> "${SKIPS}"; echo "${dom} SKIP monitor now ${1}/${2} reachable" | tee -a "${SUM}"; continue; fi
	if [ "${MODE}" != y ]; then echo "${dom} DRY ok ${ip} (${srv} ${S}, clients ${bk}, active ${act:-?}, RU ${1:-0}/${2:-0}) -> ${pair} ${net}"; n=$((n + 1)); continue; fi
	mig -y > "${L}" 2>&1
	grep -q 'Success$' "${L}" || stop "${dom}" "migration did not report Success (log ${L})"
	new=$(sed -n 's/^\[i\] now on *//p' "${L}" | tail -n 1); [ -n "${new}" ] || stop "${dom}" "no new address in ${L}"
	echo "${today} ${net} ${dom} ${new}" >> "${STATE}"

	# 5. new fingerprint and compare
	nep=$(nextip "${pair}"); S2=$(slotof "${nep}" "${new}")
	FPN=${BK}/tmp/fp-${dom}-new.txt; [ -n "${S2}" ] && fp "${nep}" new "${S2}" > "${FPN}"
	cat "${FPO}" "${FPN}" > "${BK}/tmp/fp-${dom}-cmp.txt" 2>/dev/null
	cmp=$(sh "${BK}/seat-vless-fp.sh" -cmp "${BK}/tmp/fp-${dom}-cmp.txt" new old 2>/dev/null | grep -oE '(only_old|same)=[0-9]+' | tr '\n' ' ')
	oo=$(echo "${cmp}" | sed -n 's/.*only_old=\([0-9]*\).*/\1/p')
	[ -n "${oo}" ] && [ "${oo}" -eq 0 ] || stop "${dom}" "-> ${new} (${pair} ${S2:-?}) VLESS check failed: ${cmp:-no compare} (old copy parked on ${octl})"

	# 6. DNS and certificate
	NS=$(dig +short NS "${dom#*.}" @1.1.1.1 | head -n 1); A=""
	for i in $(seq 12); do A=$(dig +short "${dom}" "@${NS}"); [ "${A}" = "${new}" ] && break; sleep 5; done
	cert=$(rsh "${nep}" "sudo sh -c 'systemctl start dehydrated-ns@${S2}; for i in \$(seq 30); do openssl x509 -noout -ext subjectAltName -in /etc/dehydrated/certs/${S2}/fullchain.pem 2>/dev/null | grep -q ${dom} && { echo ok; exit 0; }; sleep 2; done; echo none'" 2>/dev/null)
	echo "$(date -u +%FT%TZ) ${dom} ${ip} (${srv}, active ${act:-?}) -> ${new} (${pair} ${S2}) ${cmp}dns=$([ "${A}" = "${new}" ] && echo ok || echo "${A:-none}") cert=${cert}" | tee -a "${SUM}"
	n=$((n + 1))
done 3< "${LIST}" < /dev/null
echo "done: ${n}"
