#!/bin/sh
# restore-freeze-batch.sh -- bring back brigades whose main sits on a dead Hostkey server, from the 23.11
# freeze, onto pinned VIP pairs, strictly one after another, with the checks of case 95 (db.tapedkam.cyou).
#
# Why (28.11): 21 VIPs were bought 23-28.11 for brigades on servers Hostkey had already switched off;
# vg-ckvip can not run vipon on a dead control (finalizer stays f), the client gets nothing. A restore onto a
# live pair lets vg-ckvip finish by itself within a minute.
#
# Per list line: <brigade_id> <base32 dir> <domain> <old address> <old /24 net> <target control ip>
#   1. root: cut the brigade out of the newest freeze file of its /24 into /home/vgmigr/tmp (total_count must be 1);
#   2. root: from the 20.11 tar backup of the old server, the old xray config of its slot and seat-vless-fp "old";
#   3. vgmigr: SNAPSHOT=<cut> migr-one-blocked.sh <domain> -force -vip -ctrl <target>/32 -min-free 0 -attempts 1;
#   4. after -y: slot on the new endpoint, seat-vless-fp "new", compare (same / only_old);
#   5. only_old > 0 and a backup config: proto0-adopt on the target control (installed from ~vgadmin/proto0-adopt.bin
#      when missing, sha checked) and seat-vless-restore-file.sh, then compare again;
#   6. DNS at the zone's own NS, dehydrated-ns@<slot> start, wait for the certificate.
# STOPS at the first error (no freeze, not one snap, target pair differs, migration without Success); the rest of
# the list is untouched. Never run two copies at once (concurrent migrations double-book a slot).
#
# Run as root on the head node, inside screen:
#   sh restore-freeze-batch.sh -list /tmp/vip-dead16.plan -n     dry run: steps 1-2 and migr -n
#   sh restore-freeze-batch.sh -list /tmp/vip-dead16.plan -y
# Logs: /home/vgadmin/restore-freeze-<time>/<id8>.log, one summary line per brigade on stdout.
# FZ = the freeze dir (periodic-hourly-<net>/ inside); BKDIR = the tar backup of the dead server for step 2 (default
# the 20.11 one; 17.12 Private Layer 3: BKDIR=/home/vgadmin/pl-fresh-20261216-1143/backup-3-20261216).
FZ=${FZ:-/vg-snapshots/freeze-hostkey-20261123}
ADM=vgadmin; MIG=vgmigr; BK=/home/${ADM}
SSHO="-i ${BK}/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8"
ADOPT=/opt/vgkeydesk-test/proto0-adopt
LIST=""; MODE=""
while [ $# -gt 0 ]; do
	case "$1" in
		-list) LIST="$2"; shift 2 ;;
		-n)    MODE=n; shift ;;
		-y)    MODE=y; shift ;;
		*)     echo "[-] unknown argument: $1" >&2; exit 1 ;;
	esac
done
[ -n "${LIST}" ] && [ -s "${LIST}" ] && [ -n "${MODE}" ] || { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
[ "$(id -u)" = 0 ] || { echo "[-] run as root" >&2; exit 1; }
for f in seat-vless-fp.sh seat-vless-restore-file.sh proto0-adopt.bin; do
	[ -s "${BK}/${f}" ] || { echo "[-] missing ${BK}/${f}" >&2; exit 1; }
done

q()     { sudo -u "${MIG}" psql -d vgrealm -X -q -t -A -F' ' -c "$1"; }
rsh()   { _rh=$1; shift; sudo -u "${ADM}" -H ssh ${SSHO} "ubuntu@${_rh}" "$@"; }
nextip() { echo "$1" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}'; }
stop()  { echo "$1 STOP $2"; exit 1; }

LOGD=${BK}/restore-freeze-$(date -u +%Y%m%d-%H%M%S)
mkdir -p "${LOGD}" "${BK}/tmp" && chown "${ADM}:" "${LOGD}"
echo "mode=${MODE} logs=${LOGD}"

# the list comes in on fd 3 and everything else in the loop reads /dev/null: an ssh without its own input
# would otherwise swallow the rest of the list (28.11: the first -y run stopped after one brigade)
while read -r bid h dom oip net pair <&3; do
	case "${bid}" in ""|\#*) continue ;; esac
	s=${bid%%-*}; L=${LOGD}/${s}.log

	# already restored onto its target pair (a re-run of the same list): leave it alone
	cur=$(q "SELECT host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.brigade_id = '${bid}' AND b.main")
	if [ "${cur}" = "${pair}" ]; then echo "${dom} SKIP already on ${pair}"; continue; fi

	# 1. cut the brigade out of the freeze
	SRC=$(find "${FZ}/periodic-hourly-${net}" -name '*.json' -size +100k 2>/dev/null | sort | tail -n 1)
	[ -n "${SRC}" ] || stop "${dom}" "no freeze file for ${net}"
	OUT=/home/${MIG}/tmp/restore-${s}-migr-$(basename "${SRC}" .json | grep -oE '[0-9]{8}-[0-9]{6}$').json
	jq --arg id "${h}" '.snaps |= map(select(.brigade_id == $id)) | .total_count = (.snaps | length) | .errors_count = 0' \
		"${SRC}" > "${OUT}" && chown "${MIG}:" "${OUT}" && chmod 600 "${OUT}" || stop "${dom}" "cannot write ${OUT}"
	[ "$(jq '.total_count' "${OUT}")" = 1 ] || stop "${dom}" "not exactly one snap for ${h} in ${SRC}"

	# 2. the 20.11 backup of the old server (optional)
	octl=$(q "SELECT host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.brigade_id = '${bid}' AND b.main")
	[ -n "${octl}" ] || stop "${dom}" "no main row in vgrealm"
	srv=$(echo "${octl}" | cut -d. -f3)
	BKD=${BKDIR:-${BK}/backup-${srv}-20261120}
	C=${BKD}/ctl-${octl}.tgz; E=${BKD}/ep-$(nextip "${octl}").tgz
	OLDCFG=${BK}/tmp/${s}-old-config.json; FPO=${BK}/tmp/fp-${s}-old.txt; bk=none; stat=-
	if [ -s "${C}" ] && [ -s "${E}" ]; then
		stat=$(tar -xzOf "${C}" "${h}/brigade.json" 2>/dev/null | jq -c '{vip, users: (.users | length), vless: ([.users[] | select((.proto0_secret_router_enc // "") != "")] | length)}' 2>/dev/null)
		slot=$(for f in $(tar -tzf "${E}" | grep 'etc/wg-quick-ns.env.wg'); do tar -xzOf "${E}" "${f}" | grep -q "=${oip}\$" && echo "${f##*.}"; done | head -n 1)
		if [ -n "${slot}" ] && tar -xzOf "${E}" "opt/xray-${slot}/config.json" > "${OLDCFG}" 2>/dev/null && [ -s "${OLDCFG}" ]; then
			chown "${ADM}:" "${OLDCFG}"
			sh "${BK}/seat-vless-fp.sh" "old=${OLDCFG}" > "${FPO}" 2>/dev/null && chown "${ADM}:" "${FPO}" && bk=$(sed -n 's/.* clients=\([0-9]*\).*/\1/p' "${FPO}")
		fi
	fi

	# 3. the restore itself
	flag=-n; [ "${MODE}" = y ] && flag=-y
	sudo -u "${MIG}" -H sh -c "cd /home/${MIG} && SNAPSHOT='${OUT}' ./migr-one-blocked.sh '${dom}' -force -vip -ctrl '${pair}/32' -min-free 0 -attempts 1 ${flag}" > "${L}" 2>&1
	to=$(sed -n 's/.*to pair *\([0-9.]*\).*/\1/p' "${L}" | head -n 1)
	[ "${to}" = "${pair}" ] || stop "${dom}" "target pair '${to}' is not ${pair} (log ${L})"
	if [ "${MODE}" != y ]; then
		echo "${dom} DRY ok to=${pair} snap=$(basename "${OUT}") backup_clients=${bk} 20.11=${stat}"
		continue
	fi
	grep -q 'Success$' "${L}" || stop "${dom}" "migration did not report Success (log ${L})"
	new=$(sed -n 's/^\[i\] now on *//p' "${L}" | tail -n 1)
	[ -n "${new}" ] || stop "${dom}" "no new address in the log (${L})"

	# 4. clients on the new slot vs the backup
	nep=$(nextip "${pair}")
	S=$(rsh "${nep}" "grep -lwF ${new} /etc/wg-quick-ns.env.wg* | sed 's/.*\\.//'" 2>/dev/null)
	cmp=-; rest=-
	if [ "${bk}" != none ] && [ -n "${S}" ]; then
		FPN=${BK}/tmp/fp-${s}-new.txt
		rsh "${nep}" "sudo sh -s new=/opt/xray-${S}/config.json" < "${BK}/seat-vless-fp.sh" > "${FPN}" 2>/dev/null
		cat "${FPO}" "${FPN}" > "${BK}/tmp/fp-${s}-cmp.txt"; cmp=$(sh "${BK}/seat-vless-fp.sh" -cmp "${BK}/tmp/fp-${s}-cmp.txt" new old 2>/dev/null | grep -oE '(only_old|same)=[0-9]+' | tr '\n' ' ')
		oo=$(echo "${cmp}" | sed -n 's/.*only_old=\([0-9]*\).*/\1/p')

		# 5. users whose secret lived only in xray: back from the backup config
		if [ "${oo:-0}" -gt 0 ]; then
			if ! rsh "${pair}" "test -x ${ADOPT}" 2>/dev/null; then
				rsh "${pair}" 'cat > /tmp/proto0-adopt.new' < "${BK}/proto0-adopt.bin"
				rsh "${pair}" "sudo install -d -m 0755 ${ADOPT%/*} && sudo install -m 0755 /tmp/proto0-adopt.new ${ADOPT} && rm -f /tmp/proto0-adopt.new"
				[ "$(rsh "${pair}" "sha256sum ${ADOPT}" | cut -c1-64)" = "$(sha256sum "${BK}/proto0-adopt.bin" | cut -c1-64)" ] \
					|| stop "${dom}" "proto0-adopt install on ${pair} failed (restore done, VLESS of ${oo} users NOT back)"
			fi
			rest=$(sudo -u "${ADM}" -H sh "${BK}/seat-vless-restore-file.sh" -domain "${dom}" -cfg "${OLDCFG}" 2>&1 | tee -a "${L}" | sed -n 's/^TOTAL //p')
			rsh "${nep}" "sudo sh -s new=/opt/xray-${S}/config.json" < "${BK}/seat-vless-fp.sh" > "${FPN}" 2>/dev/null
			cat "${FPO}" "${FPN}" > "${BK}/tmp/fp-${s}-cmp.txt"; cmp=$(sh "${BK}/seat-vless-fp.sh" -cmp "${BK}/tmp/fp-${s}-cmp.txt" new old 2>/dev/null | grep -oE '(only_old|same)=[0-9]+' | tr '\n' ' ')
		fi
	fi

	# 6. DNS and certificate
	NS=$(dig +short NS "${dom#*.}" @1.1.1.1 | head -n 1); A=""
	for i in $(seq 12); do A=$(dig +short "${dom}" "@${NS}"); [ "${A}" = "${new}" ] && break; sleep 5; done
	cert=none
	[ -n "${S}" ] && cert=$(rsh "${nep}" "sudo sh -c 'systemctl start dehydrated-ns@${S}; for i in \$(seq 30); do openssl x509 -noout -subject -ext subjectAltName -in /etc/dehydrated/certs/${S}/fullchain.pem 2>/dev/null | grep -q ${dom} && { echo ok; exit 0; }; sleep 2; done; echo none'" 2>/dev/null)

	echo "${dom} -> ${new} (${pair} ${S:-?}) backup=${bk} ${cmp:-} restore=[${rest}] dns=$([ "${A}" = "${new}" ] && echo ok || echo "${A:-none}") cert=${cert}"
done 3< "${LIST}" < /dev/null
echo "done"
