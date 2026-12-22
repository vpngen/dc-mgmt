#!/bin/sh
# seat-proto0-adopt.sh -- run proto0-adopt for every brigade on the pairs of a control
# network, so that brigade.json again holds the VLESS secret of every user the endpoint
# serves (the users whose secret was lost from brigade.json; see seat-vless-audit.sh).
#
# Dry run by default. Run as vgadmin on the head node:
#   ./seat-proto0-adopt.sh -net 10.30.2.0/24 [-only 10.30.2.8] [-y]
#
# Per pair: one ssh to the endpoint reads every slot's VLESS settings (address = the
# slot's BRIGADE_IP, else EXT_IP); one ssh to the control lists brigade.json
# endpoint_ipv4 per brigade user; they are joined by address and each brigade's settings
# are piped to proto0-adopt as that user. With -y a brigade is written only when its dry
# run says adopted>0 and bad_clients=0. Nothing is sent to the endpoint: xray already
# serves these clients. The secrets pass through a 0700 temp dir, removed on exit.
#
# Prints one line per brigade and a TOTAL. A second dry run after -y must show
# adopted=0 everywhere.

KEY=${KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
SSHO="-o IdentitiesOnly=yes -o IdentityFile=${KEY} -o BatchMode=yes -o ConnectTimeout=8"
BIN=${BIN:-/opt/vgkeydesk-test/proto0-adopt}
NET=""; ONLY=""; REAL=""
while [ $# -gt 0 ]; do
	case "$1" in
		-net)  NET="$2"; shift 2 ;;
		-only) ONLY="$2"; shift 2 ;;
		-y)    REAL=1; shift ;;
		*)     echo "[-] unknown argument: $1" >&2; exit 1 ;;
	esac
done
[ -n "${NET}" ] || { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

W="$(mktemp -d)"
trap 'rm -rf "${W}"' EXIT
chmod 700 "${W}"

CTRLS=$(psql -d vgrealm -X -q -t -A -c "SELECT host(control_ip) FROM pairs.pairs
WHERE control_ip <<= '${NET}'::inet ORDER BY control_ip") || exit 1
[ -n "${ONLY}" ] && CTRLS=$(printf '%s\n' ${CTRLS} | grep -Fx -- "${ONLY}")
[ -n "${CTRLS}" ] || { echo "no control nodes in ${NET}${ONLY:+ matching ${ONLY}}"; exit 1; }

echo "mode: $([ -n "${REAL}" ] && echo REAL || echo dry-run), controls: $(printf '%s\n' ${CTRLS} | wc -l)"

for c in ${CTRLS}; do
	ep=$(echo "${c}" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')

	timeout 90 ssh ${SSHO} "ubuntu@${ep}" 'sudo sh -s' > "${W}/ep" 2>/dev/null <<'EOS' || { echo "${c} ERROR endpoint ${ep} unreadable"; continue; }
for f in /etc/wg-quick-ns.env.wg*; do
	[ -f "$f" ] || continue; n=${f##*.}
	ip=$(sed -n 's/^BRIGADE_IP=//p' "$f"); [ -n "$ip" ] || ip=$(sed -n 's/^EXT_IP=//p' "$f")
	s=$(jq -c '[.inbounds[]|select(.protocol=="vless")][0].settings' "/opt/xray-$n/config.json" 2>/dev/null) || continue
	[ -n "$ip" ] && [ -n "$s" ] && [ "$s" != null ] && printf '%s\t%s\n' "$ip" "$s"
done
true
EOS

	timeout 90 ssh ${SSHO} "ubuntu@${c}" 'sudo sh -s' > "${W}/ctl" 2>/dev/null <<'EOS' || { echo "${c} ERROR control unreadable"; continue; }
for f in /home/*/brigade.json; do
	[ -f "$f" ] || continue; u=${f%/brigade.json}; u=${u##*/}
	ip=$(jq -r '.endpoint_ipv4 // empty' "$f"); printf '%s\t%s\n' "$u" "${ip:--}"
done
true
EOS

	# two brigade dirs claiming one address: only one owns the slot, the other is
	# compared with a foreign slot (adopted=0, its clients all counted unused)
	cut -f2 "${W}/ctl" | grep -v '^-$' | sort | uniq -d > "${W}/dup"

	while IFS="$(printf '\t')" read -r u ip; do
		echo "${u}" | grep -qE '^[A-Z2-7]{26}$' || continue
		awk -F'\t' -v ip="${ip}" '$1 == ip { print $2; exit }' "${W}/ep" > "${W}/s"
		if [ ! -s "${W}/s" ]; then echo "${c} ${u} ${ip} NO_SLOT"; continue; fi

		dry=$(ssh ${SSHO} "ubuntu@${c}" "cd /tmp && sudo -u ${u} ${BIN} -n -" < "${W}/s" 2>&1 | grep '^RESULT')
		[ -n "${dry}" ] || { echo "${c} ${u} ${ip} ERROR dry run gave no RESULT"; continue; }
		echo "${c} ${u} ${ip} ${dry#RESULT }$(grep -qxF -- "${ip}" "${W}/dup" && echo ' dup_ip')"

		[ -n "${REAL}" ] || continue
		echo "${dry}" | grep -q ' adopted=0 ' && continue
		echo "${dry}" | grep -q ' bad_clients=0$' || { echo "${c} ${u} ${ip} SKIP bad clients, adopt by hand"; continue; }
		out=$(ssh ${SSHO} "ubuntu@${c}" "cd /tmp && sudo -u ${u} ${BIN} -" < "${W}/s" 2>&1)
		if echo "${out}" | grep -q 'committed$'; then echo "${c} ${u} ${ip} WRITTEN $(echo "${out}" | sed -n 's/.*backup //p')"
		else echo "${c} ${u} ${ip} ERROR write: $(echo "${out}" | tail -n 1)"; fi
	done < "${W}/ctl"
	rm -f "${W}/ep" "${W}/ctl" "${W}/s" "${W}/dup"
done | tee "${W}/log"

awk '
$4 ~ /^users=/ { b++; for (i = 4; i <= NF; i++) { split($i, kv, "="); t[kv[1]] += kv[2] }; if ($0 !~ / adopted=0 /) need++ }
$4 == "NO_SLOT" { noslot++ }
/ dup_ip$/ { dup++ }
$4 == "WRITTEN" { written++ }
$2 == "ERROR" || $4 == "ERROR" || $4 == "SKIP" { err++ }
END {
	printf "TOTAL brigades=%d users=%d had_secret=%d adopted=%d in_brigades=%d no_client=%d unused_clients=%d bad_clients=%d no_slot=%d dup_ip=%d written=%d errors=%d\n",
		b, t["users"], t["had_secret"], t["adopted"], need + 0, t["no_client"], t["unused_clients"], t["bad_clients"], noslot + 0, dup + 0, written + 0, err + 0
}' "${W}/log"
