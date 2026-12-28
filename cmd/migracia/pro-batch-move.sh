#!/bin/sh
# pro-batch-move.sh -- move PRO brigades onto the PRO servers (PRO_INTERNAL_NETWORKS), strictly one after another,
# with the checks vip-batch-move.sh does for one brigade (fp snapshot -> migr-one-blocked -> fp compare -> DNS -> cert).
#
# Why (22.12): server09 (10.30.8) and server10 (10.30.9) are PRO-only. A brigade moves there when its PRO starts
# (trial or paid, Yusup 22.12); when PRO ends it stays. Which brigades are PRO the realm knows from
# brigades.pro_brigades: turnon-pro writes every proon/prooff the ministry relays (patch 050-pro-brigades), so the
# list is one local query, no ssh fan-out. A brigade born PRO (ministry procreate, addbrigade -pro) is already inside
# and never appears here.
#
#   sh pro-batch-move.sh -scan                  PRO brigades outside the PRO nets, most active first; read-only
#   sh pro-batch-move.sh -auto -n -max 5        dry run on that list: steps 1-3 with migr -n, nothing moves
#   sh pro-batch-move.sh -auto -y -max 1        one brigade (what pro-rotate.timer runs every 10 min)
#   sh pro-batch-move.sh -list FILE -y -max 1   the same from a hand-made list "<server> <address> <domain> [active]"
#   sh pro-batch-move.sh -restore -auto -n      AS ROOT: PRO brigades whose control node is DEAD, restored from the
#   sh pro-batch-move.sh -restore -auto -y -max 1   newest hourly snapshot onto a PRO pair (see RESTORE below)
#
# Per brigade:
#   1. still the main on that address? otherwise SKIP (moved already);
#   2. slot on the source endpoint, seat-vless-fp "old";
#   3. target: the PRO control /24 with the fewest arrivals today and under CAP (default 30/day), in it the active
#      pair with the most free addresses, never the brigade's own pair;
#   4. vgmigr: migr-one-blocked -n first (-force: the address is not blocked, this is a placement move; -ctrl pins the
#      pair, -attempts 1 so it never falls back to a random pair); STOP unless the plan names our pair; then -y and
#      STOP unless "Success";
#   5. seat-vless-fp "new" on the target, compare: STOP if only_old > 0 (users lost VLESS: adopt from the parked copy);
#   6. DNS at the zone's own NS, dehydrated-ns@<slot>, wait for the certificate.
# Every STOP also creates the stop file, so the timer halts instead of hitting the same problem every 10 minutes.
# Never run two movers at once (this, vip-batch-move.sh, vg-dc-migr-rotate: concurrent migrations double-book a slot).
# A manual move meanwhile: touch the stop file, wait until pro-rotate.service is inactive, move, remove the file.
#
# A brigade whose control node does not answer ssh is SKIPPED by the mover (line "DEAD ..."), never a STOP: a live
# migration needs a live source. Those brigades are the job of -restore.
#
# RESTORE (-restore, root, mirrors restore-freeze-batch.sh; pro-restore.timer runs it every 10 minutes with
# -auto -y -max 1, so a brigade on a dead node that turns PRO on comes back by itself): for every PRO brigade outside
# the PRO nets whose control node is DEAD, cut its snap out of the newest hourly snapshot of its endpoint /24 and
# restore it onto a PRO pair. DEAD is not "one ssh failed" (Swify 24.12 and 10.30.66/70 out of memory looked exactly
# like that and came back after a reboot): dead means the control /24 is listed in /home/vgadmin/pro-dead-nets
# (DEADF=<other>), one line "<control /24> [<freeze dir>]", # comments, written by Yusup, AND the control does not
# answer ssh. A listed net that answers is reported and skipped. Without the list -restore -auto restores nothing.
# Snapshots: /vg-snapshots/periodic-hourly-<net>/ first, then the freeze dir of the brigade's dead net from the list
# (Hostkey: /vg-snapshots/freeze-hostkey-20261123, periodic-hourly-<net>/ inside), then FREEZE_DIRS (space
# separated); fallback: the newest file of every hourly dir in those places. -force-restore (-list, by hand) skips
# the dead list and the ssh check. The cut goes into /home/vgmigr/tmp, take the old xray config from the newest daily backup of its server
# (/home/vgadmin/backup-<srv>-<date>/, backup-server.sh) when there is one, then
#   vgmigr: SNAPSHOT=<cut> migr-one-blocked.sh <domain> -force -ctrl <PRO pair>/32 -min-free 0 -attempts 1
# and the same checks: seat-vless-fp old/new when the backup gave a config (users whose secret lived only in xray are
# adopted back with proto0-adopt + seat-vless-restore-file.sh), DNS, certificate. Without a backup the restore goes
# ahead on the snapshot alone (keydesk state is complete; VLESS secrets issued before the keydesk kept them may be
# lost, the summary says "backup=none"). -pair <control ip> pins the target (tests; any pair, not only PRO).
#
# Runs as vgadmin (no root): its own ssh key, psql on vgrealm, seat-vless-fp; the one thing it may do as vgmigr is
# /home/vgmigr/migr-one-blocked.sh through /etc/sudoers.d/vgadmin-vip-rotate (the VIP mover's rule):
#   vgadmin ALL=(vgmigr) NOPASSWD: /home/vgmigr/migr-one-blocked.sh
# -restore runs as root (reads /vg-snapshots, writes /home/vgmigr/tmp) and needs ~vgadmin/seat-vless-fp.sh,
# seat-vless-restore-file.sh and proto0-adopt.bin (the restore-freeze-batch.sh kit).
# Everything in /home/vgadmin/pro-batch/: moves.tsv (date net domain new_ip), summary.tsv (one line per brigade),
# <UTC date>/<domain>.log, the lock. Stop file: /home/vgadmin/pro-batch.STOP (STOPF=<other> for a run by hand).
# Env: PRO_INTERNAL_NETWORKS (same list as /etc/vg-dc-vpnapi/creation.env; default 10.30.8.0/24,10.30.9.0/24), CAP.
# Abuse check: per brigade two ssh to its old control and endpoint, two to the new ones, one migration; all inside
# 10.30.x; the list is capped by -max and CAP; nothing leaves the fleet but the DNS lookup of the brigade's own zone.
ADM=vgadmin; MIG=vgmigr; BK=/home/${ADM}; MIGR=/home/${MIG}/migr-one-blocked.sh; VB=${BK}/pro-batch
SSHO="-i ${BK}/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
STOPF=${STOPF:-${BK}/pro-batch.STOP}; STATE=${VB}/moves.tsv; CAP=${CAP:-30}
PRONETS=${PRO_INTERNAL_NETWORKS:-"10.30.8.0/24,10.30.9.0/24"}
SNAPS=${SNAPSHOTS_BASE_DIR:-/vg-snapshots}
ADOPT=/opt/vgkeydesk/proto0-adopt
LIST=""; MODE=""; MAX=0; AUTO=""; RESTORE=""; FORCE_RESTORE=""; PAIR_PIN=""
while [ $# -gt 0 ]; do
	case "$1" in
		-list) LIST="$2"; shift 2 ;;
		-max)  MAX="$2"; shift 2 ;;
		-auto) AUTO=x; shift ;;
		-scan) MODE=scan; shift ;;
		-restore) RESTORE=x; shift ;;
		-force-restore) RESTORE=x; FORCE_RESTORE=x; shift ;;
		-pair) PAIR_PIN="$2"; shift 2 ;;
		-n)    MODE=n; shift ;;
		-y)    MODE=y; shift ;;
		*)     echo "[-] unknown argument: $1" >&2; exit 1 ;;
	esac
done
usage() { sed -n '2,58p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
[ -n "${MODE}" ] || usage
[ "${MODE}" = scan ] || [ -n "${AUTO}" ] || { [ -n "${LIST}" ] && [ -s "${LIST}" ]; } || usage
if [ -n "${RESTORE}" ]; then
	[ "$(id -u)" = 0 ] || { echo "[-] -restore runs as root" >&2; exit 1; }
	[ "${MODE}" != scan ] || { echo "[-] -restore takes -n or -y" >&2; exit 1; }
	for f in seat-vless-fp.sh seat-vless-restore-file.sh proto0-adopt.bin; do
		[ -s "${BK}/${f}" ] || { echo "[-] missing ${BK}/${f} (the restore-freeze-batch.sh kit)" >&2; exit 1; }
	done
	q()   { sudo -u "${MIG}" psql -d vgrealm -X -q -t -A -F' ' -c "$1"; }
	rsh() { _rh=$1; shift; sudo -u "${ADM}" -H ssh ${SSHO} "ubuntu@${_rh}" "$@"; }
	# the dead list: "<control /24> [<freeze dir>]" per line; without it nothing is restore material
	DEADF=${DEADF:-${BK}/pro-dead-nets}
	DEAD_LIST=$(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "${DEADF}" 2>/dev/null)
	for _n in $(echo "${DEAD_LIST}" | awk '{print $1}'); do
		echo "${_n}" | grep -Eq '^[0-9]+(\.[0-9]+){3}/[0-9]+$' || { echo "[-] bad net in ${DEADF}: ${_n}" >&2; exit 1; }
	done
	for _d in $(echo "${DEAD_LIST}" | awk 'NF > 1 {print $2}'); do
		[ -d "${_d}" ] || { echo "[-] freeze dir in ${DEADF} does not exist: ${_d}" >&2; exit 1; }
	done
	if [ -z "${DEAD_LIST}" ] && [ -z "${FORCE_RESTORE}" ]; then
		echo "no dead nets listed in ${DEADF}: nothing is restore material (one failed ssh is not dead)"; exit 0
	fi
else
	[ "$(id -un)" = "${ADM}" ] || { echo "[-] run as ${ADM} (or root with -restore)" >&2; exit 1; }
	q()   { psql -d vgrealm -X -q -t -A -F' ' -c "$1"; }
	rsh() { _rh=$1; shift; ssh ${SSHO} "ubuntu@${_rh}" "$@"; }
fi
# alive: the control node answers ssh (ConnectTimeout 8); a dead one is restore material
alive()  { rsh "$1" true >/dev/null 2>&1; }
# dead_net <control ip>: 0 and the freeze dir ("none" without one) when the control sits in a listed dead /24
dead_net() {
	for _n in $(echo "${DEAD_LIST:-}" | awk '{print $1}'); do
		if [ "$(q "SELECT '$1'::inet <<= '${_n}'::inet")" = t ]; then
			echo "${DEAD_LIST}" | awk -v n="${_n}" '$1 == n {print ($2 == "" ? "none" : $2); exit}'
			return 0
		fi
	done
	return 1
}
nextip() { echo "$1" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}'; }
b32()    { python3 -I -c 'import base64, sys, uuid; print(base64.b32encode(uuid.UUID(sys.argv[1]).bytes).decode().rstrip("="))' "$1"; }
slotof() { rsh "$1" "grep -lwF $2 /etc/wg-quick-ns.env.wg* | sed 's/.*\\.//'" 2>/dev/null | head -n 1; }
fp()     { rsh "$1" "sudo sh -s $2=/opt/xray-$3/config.json" < "${BK}/seat-vless-fp.sh" 2>/dev/null; }
stop()   { echo "$1 STOP $2" | tee -a "${SUM}"; touch "${STOPF}"; exit 1; }

# the SQL expression "control address inside one of the PRO nets"
pro_expr() {
	_e=""
	for _n in $(echo "${PRONETS}" | tr ',' ' '); do
		echo "${_n}" | grep -Eq '^[0-9]+(\.[0-9]+){3}/[0-9]+$' || { echo "[-] bad entry in PRO_INTERNAL_NETWORKS: ${_n}" >&2; exit 1; }
		[ -n "${_e}" ] && _e="${_e} OR "
		_e="${_e}p.control_ip <<= '${_n}'::inet"
	done
	[ -n "${_e}" ] || { echo "[-] PRO_INTERNAL_NETWORKS is empty" >&2; exit 1; }
	echo "(${_e})"
}
PRO_EXPR=$(pro_expr) || exit 1

# PRO brigades (trial or paid, per the ministry's relay) whose MAIN pair is outside the PRO nets, most active first.
# "<server> <address> <domain> <active users>"; a seat (198.18.x) prints the public address it rides on.
scan_list() {
	_sql="SELECT split_part(host(p.control_ip), '.', 3), host(coalesce(ss.public_ipv4, b.endpoint_ipv4)), b.domain_name, coalesce(bs.active_users_count, 0)
	FROM brigades.pro_brigades pb
	JOIN brigades.brigades b ON b.brigade_id = pb.brigade_id AND b.main
	JOIN pairs.pairs p ON p.pair_id = b.pair_id
	LEFT JOIN pairs.shared_seats ss ON ss.identity_ipv4 = b.endpoint_ipv4
	LEFT JOIN stats.brigades_stats bs ON bs.brigade_id = b.brigade_id AND bs.instance_id IS NOT DISTINCT FROM b.instance_id
	WHERE pb.state IN ('trial', 'paid') AND b.domain_name IS NOT NULL AND NOT ${PRO_EXPR}
	ORDER BY 4 DESC, 3"
	if ! q "${_sql}" 2>/dev/null; then
		# no SELECT on stats for this user: the same list without the activity column
		q "SELECT split_part(host(p.control_ip), '.', 3), host(coalesce(ss.public_ipv4, b.endpoint_ipv4)), b.domain_name, 0
		FROM brigades.pro_brigades pb
		JOIN brigades.brigades b ON b.brigade_id = pb.brigade_id AND b.main
		JOIN pairs.pairs p ON p.pair_id = b.pair_id
		LEFT JOIN pairs.shared_seats ss ON ss.identity_ipv4 = b.endpoint_ipv4
		WHERE pb.state IN ('trial', 'paid') AND b.domain_name IS NOT NULL AND NOT ${PRO_EXPR}
		ORDER BY 3"
	fi
}

# free addresses on ACTIVE PRO pairs per control /24
room() {
	for _n in $(echo "${PRONETS}" | tr ',' ' '); do
		set -- $(q "SELECT count(*) FILTER (WHERE p.is_active), coalesce(sum((SELECT count(*) FROM pairs.pairs_endpoints_ipv4 e WHERE e.pair_id = p.pair_id) - (SELECT count(*) FROM brigades.brigades b WHERE b.pair_id = p.pair_id)) FILTER (WHERE p.is_active), 0), count(*) FROM pairs.pairs p WHERE p.control_ip <<= '${_n}'::inet")
		echo "   ${_n}: active pairs ${1:-0} of ${3:-0}, free addresses on them ${2:-0}"
	done
}

if [ "${MODE}" = scan ]; then
	scan_list > "${BK}/tmp.pro-scan.$$" || exit 1
	echo "== PRO brigades outside the PRO servers: $(wc -l < "${BK}/tmp.pro-scan.$$"), active users $(awk '{s += $4} END {print s + 0}' "${BK}/tmp.pro-scan.$$")"
	awk '{n[$1]++; u[$1] += $4} END {for (s in n) printf "   server %-3s %4d brigades, %5d active users\n", s, n[s], u[s]}' "${BK}/tmp.pro-scan.$$" | sort -k2 -n
	echo "== list (pro-batch-move.sh -list format):"; sed 's/^/   /' "${BK}/tmp.pro-scan.$$"
	echo "== room on the PRO pairs:"; room
	echo "== arrivals today: $(awk -v d="$(date -u +%F)" '$1 == d' "${STATE}" 2>/dev/null | wc -l), cap ${CAP} per /24"
	rm -f "${BK}/tmp.pro-scan.$$"
	exit 0
fi

[ -s "${BK}/seat-vless-fp.sh" ] || { echo "[-] missing ${BK}/seat-vless-fp.sh" >&2; exit 1; }
[ -n "${RESTORE}" ] || sudo -n -u "${MIG}" -l "${MIGR}" >/dev/null 2>&1 || { echo "[-] no sudo rule: ${ADM} -> ${MIG} ${MIGR}" >&2; exit 1; }
for u in vg-dc-migr-rotate.service vip-rotate.service; do
	systemctl is-active --quiet "${u}" && { echo "[-] ${u} is running" >&2; exit 1; }
done
[ -e "${STOPF}" ] && { echo "stop file ${STOPF} present, nothing done"; exit 0; }
LOGD=${VB}/$(date -u +%F); SUM=${VB}/summary.tsv
mkdir -p "${LOGD}" "${BK}/tmp" && touch "${STATE}" "${SUM}" || { echo "[-] cannot write ${VB}" >&2; exit 1; }
[ "$(id -u)" = 0 ] && chown -R "${ADM}:" "${VB}" "${BK}/tmp" 2>/dev/null
exec 9> "${VB}/.lock"; flock -n 9 || { echo "another pro-batch-move is running"; exit 0; }
today=$(date -u +%F)

if [ -n "${AUTO}" ]; then
	LIST=${VB}/auto.list
	scan_list > "${LIST}" || { echo "[-] scan failed" >&2; exit 1; }
	[ -s "${LIST}" ] || { echo "nothing to move: every PRO brigade is on the PRO servers"; exit 0; }
fi

# target pair for a brigade on control $1: the PRO /24 with the fewest arrivals today under CAP, in it the active
# pair with the most free addresses, never the brigade's own pair; prints "pair net" or nothing
pick_pair() {
	if [ -n "${PAIR_PIN}" ]; then echo "${PAIR_PIN} pinned"; return; fi
	for net in $(echo "${PRONETS}" | tr ',' ' '); do
		c=$(awk -v d="${today}" -v n="${net}" '$1 == d && $2 == n' "${STATE}" | wc -l)
		[ "${c}" -lt "${CAP}" ] || continue
		p=$(q "SELECT host(p.control_ip) FROM pairs.pairs p WHERE p.is_active AND p.control_ip <<= '${net}'::inet AND p.control_ip <> '$1' ORDER BY (SELECT count(*) FROM pairs.pairs_endpoints_ipv4 e WHERE e.pair_id = p.pair_id) - (SELECT count(*) FROM brigades.brigades b WHERE b.pair_id = p.pair_id) DESC, p.control_ip LIMIT 1")
		[ -n "${p}" ] && echo "${c} ${p} ${net}"
	done | sort -n | head -n 1 | awk '{print $2, $3}'
}

# restore_one - the brigade of the current loop line (dom, ip, srv, act, octl, pair, net, L) from its newest hourly
# snapshot onto ${pair}; mirrors restore-freeze-batch.sh steps 1-6. Uses stop() like the mover.
restore_one() {
	set -- $(q "SELECT b.brigade_id, host(network(set_masklen(b.endpoint_ipv4::inet, 24))) FROM brigades.brigades b WHERE b.domain_name = '${dom}' AND b.main")
	bid=${1:-}; enet=${2:-}
	[ -n "${bid}" ] || stop "${dom}" "no main row in vgrealm"
	h=$(b32 "${bid}"); s=${bid%%-*}

	# 1. the newest hourly snapshot that holds the brigade: its endpoint /24 first, in the live hourly dir, then in
	#    the freeze dir of its dead net (the list) and FREEZE_DIRS; fallback: every hourly dir of those places
	newest() { find "$1" -name '*.json' -size +100k 2>/dev/null | sort | tail -n 1; }
	holds()  { [ -n "$1" ] && [ "$(jq --arg id "${h}" '[.snaps[]? | select(.brigade_id == $id)] | length' "$1" 2>/dev/null)" = 1 ]; }
	PLACES=${SNAPS}; [ "${FZD:-none}" != none ] && PLACES="${PLACES} ${FZD}"; PLACES="${PLACES} ${FREEZE_DIRS:-}"
	SRC=""
	for base in ${PLACES}; do
		[ -d "${base}" ] || continue
		f=$(newest "${base}/periodic-hourly-${enet}"); holds "${f}" && SRC=${f} && break
	done
	if [ -z "${SRC}" ]; then
		for base in ${PLACES}; do
			[ -d "${base}" ] || continue
			for d in "${base}"/periodic-hourly-*; do
				f=$(newest "${d}"); holds "${f}" && SRC=${f} && break 2
			done
		done
	fi
	[ -n "${SRC}" ] || stop "${dom}" "no hourly snapshot holds ${h} (looked in ${PLACES})"
	mkdir -p "/home/${MIG}/tmp" && chown "${MIG}:" "/home/${MIG}/tmp"
	OUT=/home/${MIG}/tmp/pro-restore-${s}-migr-$(basename "${SRC}" .json | grep -oE '[0-9]{8}-[0-9]{6}$').json
	jq --arg id "${h}" '.snaps |= map(select(.brigade_id == $id)) | .total_count = (.snaps | length) | .errors_count = 0' \
		"${SRC}" > "${OUT}" && chown "${MIG}:" "${OUT}" && chmod 600 "${OUT}" || stop "${dom}" "cannot write ${OUT}"
	[ "$(jq '.total_count' "${OUT}")" = 1 ] || stop "${dom}" "not exactly one snap for ${h} in ${SRC}"

	# 2. the newest daily backup of the old server, for the old xray config (optional)
	BKD=${BKDIR:-$(ls -d "${BK}"/backup-"${srv}"-* 2>/dev/null | sort | tail -n 1)}
	C=${BKD}/ctl-${octl}.tgz; E=${BKD}/ep-${oep}.tgz
	OLDCFG=${BK}/tmp/${s}-old-config.json; FPO=${BK}/tmp/fp-${s}-old.txt; bk=none
	if [ -n "${BKD}" ] && [ -s "${C}" ] && [ -s "${E}" ]; then
		slot=$(for f in $(tar -tzf "${E}" | grep 'etc/wg-quick-ns.env.wg'); do tar -xzOf "${E}" "${f}" | grep -q "=${ip}\$" && echo "${f##*.}"; done | head -n 1)
		if [ -n "${slot}" ] && tar -xzOf "${E}" "opt/xray-${slot}/config.json" > "${OLDCFG}" 2>/dev/null && [ -s "${OLDCFG}" ]; then
			chown "${ADM}:" "${OLDCFG}"
			sh "${BK}/seat-vless-fp.sh" "old=${OLDCFG}" > "${FPO}" 2>/dev/null && chown "${ADM}:" "${FPO}" && bk=$(sed -n 's/.* clients=\([0-9]*\).*/\1/p' "${FPO}")
		fi
	fi

	# 3. the restore: migr-one-blocked with the cut snapshot instead of a fresh one from the dead node
	flag=-n; [ "${MODE}" = y ] && flag=-y
	sudo -u "${MIG}" -H sh -c "cd /home/${MIG} && SNAPSHOT='${OUT}' ./migr-one-blocked.sh '${dom}' -force -ctrl '${pair}/32' -min-free 0 -attempts 1 ${flag}" > "${L}" 2>&1
	to=$(sed -n 's/.*to pair *\([0-9.]*\).*/\1/p' "${L}" | head -n 1)
	[ "${to}" = "${pair}" ] || stop "${dom}" "dry run did not plan ${pair} (log ${L})"
	if [ "${MODE}" != y ]; then echo "${dom} DRY restore ok ${ip} (${srv} dead, snap $(basename "${SRC}"), backup clients ${bk}) -> ${pair} ${net}"; return; fi
	grep -q 'Success$' "${L}" || stop "${dom}" "restore did not report Success (log ${L})"
	new=$(sed -n 's/^\[i\] now on *//p' "${L}" | tail -n 1); [ -n "${new}" ] || stop "${dom}" "no new address in ${L}"
	echo "${today} ${net} ${dom} ${new}" >> "${STATE}"

	# 4-5. clients on the new slot against the backup; secrets that lived only in xray come back from it
	nep=$(nextip "${pair}"); S2=$(slotof "${nep}" "${new}"); cmp=-; rest=-
	if [ "${bk}" != none ] && [ -n "${S2}" ]; then
		FPN=${BK}/tmp/fp-${s}-new.txt
		fp "${nep}" new "${S2}" > "${FPN}"
		cat "${FPO}" "${FPN}" > "${BK}/tmp/fp-${s}-cmp.txt"
		cmp=$(sh "${BK}/seat-vless-fp.sh" -cmp "${BK}/tmp/fp-${s}-cmp.txt" new old 2>/dev/null | grep -oE '(only_old|same)=[0-9]+' | tr '\n' ' ')
		oo=$(echo "${cmp}" | sed -n 's/.*only_old=\([0-9]*\).*/\1/p')
		if [ "${oo:-0}" -gt 0 ]; then
			if ! rsh "${pair}" "test -x ${ADOPT}" 2>/dev/null; then
				rsh "${pair}" 'cat > /tmp/proto0-adopt.new' < "${BK}/proto0-adopt.bin"
				rsh "${pair}" "sudo install -d -m 0755 ${ADOPT%/*} && sudo install -m 0755 /tmp/proto0-adopt.new ${ADOPT} && rm -f /tmp/proto0-adopt.new"
				[ "$(rsh "${pair}" "sha256sum ${ADOPT}" | cut -c1-64)" = "$(sha256sum "${BK}/proto0-adopt.bin" | cut -c1-64)" ] \
					|| stop "${dom}" "proto0-adopt install on ${pair} failed (restore done, VLESS of ${oo} users NOT back)"
			fi
			rest=$(sudo -u "${ADM}" -H sh "${BK}/seat-vless-restore-file.sh" -domain "${dom}" -cfg "${OLDCFG}" 2>&1 | tee -a "${L}" | sed -n 's/^TOTAL //p')
			fp "${nep}" new "${S2}" > "${FPN}"
			cat "${FPO}" "${FPN}" > "${BK}/tmp/fp-${s}-cmp.txt"
			cmp=$(sh "${BK}/seat-vless-fp.sh" -cmp "${BK}/tmp/fp-${s}-cmp.txt" new old 2>/dev/null | grep -oE '(only_old|same)=[0-9]+' | tr '\n' ' ')
		fi
	fi

	# 6. DNS and certificate
	NS=$(dig +short NS "${dom#*.}" @1.1.1.1 | head -n 1); A=""
	for i in $(seq 12); do A=$(dig +short "${dom}" "@${NS}"); [ "${A}" = "${new}" ] && break; sleep 5; done
	cert=none
	[ -n "${S2}" ] && cert=$(rsh "${nep}" "sudo sh -c 'systemctl start dehydrated-ns@${S2}; for i in \$(seq 30); do openssl x509 -noout -ext subjectAltName -in /etc/dehydrated/certs/${S2}/fullchain.pem 2>/dev/null | grep -q ${dom} && { echo ok; exit 0; }; sleep 2; done; echo none'" 2>/dev/null)
	echo "$(date -u +%FT%TZ) ${dom} ${ip} (${srv} dead, active ${act:-?}) RESTORED -> ${new} (${pair} ${S2:-?}) backup=${bk} ${cmp:-} restore=[${rest}] dns=$([ "${A}" = "${new}" ] && echo ok || echo "${A:-none}") cert=${cert}" | tee -a "${SUM}"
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

	# 3 first: is there room today at all?
	set -- $(pick_pair "${octl}")
	[ -n "${1:-}" ] || { echo "no PRO pair free under cap ${CAP}/day (or none active), nothing more today"; break; }
	pair=$1; net=$2

	# a dead source: the mover cannot migrate it, -restore can (and a live one is not restore material)
	if [ -n "${RESTORE}" ]; then
		FZD=none
		if [ -z "${FORCE_RESTORE}" ]; then
			FZD=$(dead_net "${octl}") || { echo "${dom} on ${octl}: not in ${DEADF}, not restore material"; continue; }
			alive "${octl}" && { echo "${dom} ALIVE on ${octl} although ${DEADF} lists it: fix the list" | tee -a "${SUM}"; continue; }
		fi
		restore_one; n=$((n + 1)); continue
	fi
	if ! alive "${octl}"; then echo "${dom} DEAD control ${octl}: run -restore as root" | tee -a "${SUM}"; continue; fi

	# 2. old fingerprint
	S=$(slotof "${oep}" "${ip}"); [ -n "${S}" ] || stop "${dom}" "no slot for ${ip} on ${oep}"
	FPO=${BK}/tmp/fp-${dom}-old.txt; fp "${oep}" old "${S}" > "${FPO}"
	bk=$(sed -n 's/^S old .* clients=\([0-9]*\).*/\1/p' "${FPO}"); [ -n "${bk}" ] || stop "${dom}" "fp old failed on ${oep} ${S}"

	# 4. dry run, then the move
	mig() { sudo -n -u "${MIG}" -H "${MIGR}" "${dom}" -force -ctrl "${pair}/32" -min-free 0 -attempts 1 "$1"; }
	mig -n > "${L}" 2>&1
	to=$(sed -n 's/.*to pair *\([0-9.]*\).*/\1/p' "${L}" | head -n 1)
	[ "${to}" = "${pair}" ] || stop "${dom}" "dry run did not plan ${pair} (log ${L})"
	if [ "${MODE}" != y ]; then echo "${dom} DRY ok ${ip} (${srv} ${S}, clients ${bk}, active ${act:-?}) -> ${pair} ${net}"; n=$((n + 1)); continue; fi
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
