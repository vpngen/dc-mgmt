#!/bin/sh
# seat-vless-repair.sh -- give moved brigades back the VLESS users that the move dropped.
#
# The move renders xray from brigade.json; users whose brigade.json entry lost its proto0
# secret were still served by the old slot's live config and silently lose VLESS on the
# new one (seat-vless-audit.sh: 17 -> 10.30.2 on 30.10, 4,088 users, 661 active). Their
# credentials survive only in the parked copy's config. This merges, per brigade, the
# parked config's clients[] (by email, the user's wg public key) and shortIds[] into the
# new slot's config, then restarts that slot's xray. The memory note of №736 (09.10) is
# the same repair done by hand.
#
# NOT durable: the next regeneration from brigade.json (another move, a keydesk replay)
# drops them again. The durable fix is upstream (why brigade.json loses proto0 secrets).
#
# Per brigade on the NEW endpoint: config.json backed up once to config.json.bak-repair,
# merged into a new file and moved into place (never rewritten in place: a non-truncating
# rewrite kills xray, see xray-config-truncation-bug), then xray-ns@wgN restarted. Reality
# dest is printed before and after: a shared-address primary is pinned by XRAY_DEST, any
# other slot recomputes it at start. Nothing else on the slot is touched. The parked copy
# on the old endpoint is only read.
#
# Run as vgadmin on the head node, inside screen:
#   ./seat-vless-repair.sh -src 10.30.17.0/24 -dst 10.30.2.0/24 -domain newsletter.irateartep.top -n
#   ./seat-vless-repair.sh -src 10.30.17.0/24 -dst 10.30.2.0/24 -domain newsletter.irateartep.top
#   ./seat-vless-repair.sh -src 10.30.17.0/24 -dst 10.30.2.0/24 [-n]          every moved brigade
# Result per brigade: nothing (no user missing), dry, fixed, or an ERROR line.

KEY=${KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
SSHO="-o IdentitiesOnly=yes -o IdentityFile=${KEY} -o BatchMode=yes -o ConnectTimeout=8"
SRC=""; DST=""; DOM=""; DRY=""
while [ $# -gt 0 ]; do
	case "$1" in
		-src)    SRC="$2"; shift 2 ;;
		-dst)    DST="$2"; shift 2 ;;
		-domain) DOM="$2"; shift 2 ;;
		-n)      DRY="1"; shift ;;
		*)       echo "[-] unknown argument: $1" >&2; exit 1 ;;
	esac
done
[ -n "${SRC}" ] && [ -n "${DST}" ] || { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
[ -z "${DOM}" ] || echo "${DOM}" | grep -Eq '^[A-Za-z0-9.-]+$' || { echo "[-] bad domain" >&2; exit 1; }

W="$(mktemp -d)"
trap 'rm -rf "${W}"' EXIT
chmod 700 "${W}"

_dom=""
[ -n "${DOM}" ] && _dom="AND m.domain_name = '${DOM}'"
psql -d vgrealm -X -q -t -A -F' ' -c "SELECT coalesce(m.domain_name, '-'), host(m.endpoint_ipv4), host(mp.control_ip), host(o.endpoint_ipv4), host(op.control_ip)
FROM brigades.brigades m
JOIN pairs.pairs mp ON mp.pair_id = m.pair_id
JOIN brigades.brigades o ON o.brigade_id = m.brigade_id AND NOT o.main
JOIN pairs.pairs op ON op.pair_id = o.pair_id
WHERE m.main AND mp.control_ip <<= '${DST}'::inet AND op.control_ip <<= '${SRC}'::inet ${_dom}
ORDER BY 2;" > "${W}/rows" || exit 1
[ -s "${W}/rows" ] || { echo "no moved brigade with a parked copy matches"; exit 0; }
echo "brigades: $(wc -l < "${W}/rows")${DRY:+ (dry run)}"

# slot of an address: BRIGADE_IP on a shared-address slot, EXT_IP on a classic one
SLOT='f=$(grep -lx "BRIGADE_IP=$IP" /etc/wg-quick-ns.env.wg* 2>/dev/null | head -n 1); [ -n "$f" ] || f=$(grep -lx "EXT_IP=$IP" /etc/wg-quick-ns.env.wg* 2>/dev/null | head -n 1); [ -n "$f" ] || { echo "RESULT ERROR no slot for $IP"; exit 0; }; n=${f##*.}; c=/opt/xray-$n/config.json'

# embedded inside double quotes on the remote side, hence the escaped quotes
CNT='[.inbounds[]|select(.protocol==\"vless\")|.settings.clients[]]|length'
DEST='.inbounds[]|select(.protocol==\"vless\")|.streamSettings.realitySettings.dest'

ok=0; fixed=0; nothing=0; errs=0
while read -r dom nip nctl oip octl; do
	nep="$(echo "${nctl}" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')"
	oep="$(echo "${octl}" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')"

	# the parked copy: its clients and shortIds, nothing else
	timeout 60 ssh -n ${SSHO} "ubuntu@${oep}" "sudo bash -c 'IP=${oip}; ${SLOT}; jq -c \"[.inbounds[]|select(.protocol==\\\"vless\\\")][0]|{clients: .settings.clients, sids: .streamSettings.realitySettings.shortIds}\" \$c'" \
		> "${W}/old.json" 2>/dev/null
	if ! grep -q '"clients"' "${W}/old.json"; then
		printf '%-34s ERROR old copy unreadable on %s: %s\n' "${dom}" "${oep}" "$(head -c 80 "${W}/old.json")"
		errs=$((errs + 1)); continue
	fi

	res="$(timeout 120 ssh ${SSHO} "ubuntu@${nep}" "sudo DRY='${DRY}' bash -c '
IP=${nip}; ${SLOT}
add=\$(cat)
before=\$(jq \"${CNT}\" \$c)
jq --argjson add \"\$add\" \"
  (.inbounds[] | select(.protocol == \\\"vless\\\")) |= (
    ((.settings.clients | map({(.email): true}) | add) // {}) as \\\$have
    | .settings.clients += [ \\\$add.clients[] | select(\\\$have[.email] | not) ]
    | .streamSettings.realitySettings.shortIds |= ((. + \\\$add.sids) | unique)
  )\" \$c > \$c.repair || { rm -f \$c.repair; echo \"RESULT ERROR jq merge failed\"; exit 0; }
after=\$(jq \"${CNT}\" \$c.repair 2>/dev/null)
case \"\$after\" in \"\"|*[!0-9]*) rm -f \$c.repair; echo \"RESULT ERROR merged file unreadable\"; exit 0 ;; esac
if [ \"\$after\" -le \"\$before\" ]; then rm -f \$c.repair; echo \"RESULT nothing \$n clients=\$before\"; exit 0; fi
if [ -n \"\$DRY\" ]; then rm -f \$c.repair; echo \"RESULT dry \$n clients=\$before->\$after\"; exit 0; fi
[ -e \$c.bak-repair ] || cp -p \$c \$c.bak-repair
chown --reference=\$c \$c.repair && chmod --reference=\$c \$c.repair && mv \$c.repair \$c
d0=\$(jq -r \"${DEST}\" \$c)
systemctl restart xray-ns@\$n; sleep 3
echo \"RESULT fixed \$n clients=\$before->\$(jq \"${CNT}\" \$c) xray=\$(systemctl is-active xray-ns@\$n) dest=\$d0->\$(jq -r \"${DEST}\" \$c)\"
'" < "${W}/old.json" 2>&1 | sed -n 's/^RESULT //p' | tail -n 1)"

	case "${res}" in
		fixed*)   fixed=$((fixed + 1)) ;;
		dry*)     ok=$((ok + 1)) ;;
		nothing*) nothing=$((nothing + 1)); continue ;;
		*)        errs=$((errs + 1)); res="ERROR ${res:-no answer from ${nep}}" ;;
	esac
	printf '%-34s %s\n' "${dom}" "${res}"
done < "${W}/rows"

echo "TOTAL fixed=${fixed} would_fix=${ok} nothing_missing=${nothing} errors=${errs}"
[ "${errs}" -eq 0 ]
