#!/bin/sh
# seat-vless-audit.sh -- after a move, compare every moved brigade's VLESS users on the
# new (main) copy with its parked old copy, and say whether the users that did not come
# along were actually in use.
#
# The xray client list is rendered from brigade.json proto0 secrets. A brigade.json that
# lost secrets keeps working on its old slot until the config is regenerated; the move
# regenerates it and those users silently lose VLESS (№736 on 29.09; search.flyanya.cfd
# on 30.10: 32 clients -> 22, none of the 10 seen since 10-01). The parked copy is the
# only place their credentials still exist, so run this BEFORE purging parked copies.
#
# Read-only. Prints counts only, never a credential. Run as vgadmin on the head node:
#   ./seat-vless-audit.sh -src 10.30.17.0/24 -dst 10.30.2.0/24 [-since 2026-10-01]
#
# Per brigade with a difference: users old/new, missing, missing seen in the old
# authdb.log at all, and since -since. "active" > 0 means real users lost VLESS: repair
# by merging clients[] and shortIds[] from the parked config into the new one.

KEY=${KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
SSHO="-o IdentitiesOnly=yes -o IdentityFile=${KEY} -o BatchMode=yes -o ConnectTimeout=8"
SRC=""; DST=""; SINCE="2026-10-01"
while [ $# -gt 0 ]; do
	case "$1" in
		-src)   SRC="$2"; shift 2 ;;
		-dst)   DST="$2"; shift 2 ;;
		-since) SINCE="$2"; shift 2 ;;
		*)      echo "[-] unknown argument: $1" >&2; exit 1 ;;
	esac
done
[ -n "${SRC}" ] && [ -n "${DST}" ] || { sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

W="$(mktemp -d)"
trap 'rm -rf "${W}"' EXIT
chmod 700 "${W}"

# domain new_ip new_ctrl old_ip old_ctrl
psql -d vgrealm -X -q -t -A -F' ' -c "SELECT coalesce(m.domain_name, '-'), host(m.endpoint_ipv4), host(mp.control_ip), host(o.endpoint_ipv4), host(op.control_ip)
FROM brigades.brigades m
JOIN pairs.pairs mp ON mp.pair_id = m.pair_id
JOIN brigades.brigades o ON o.brigade_id = m.brigade_id AND NOT o.main
JOIN pairs.pairs op ON op.pair_id = o.pair_id
WHERE m.main AND mp.control_ip <<= '${DST}'::inet AND op.control_ip <<= '${SRC}'::inet
ORDER BY 2;" > "${W}/rows" || exit 1
[ -s "${W}/rows" ] || { echo "no moved brigades with a parked copy between ${SRC} and ${DST}"; exit 0; }

# every endpoint that holds an old or a new copy: control + 1
awk '{print $3; print $5}' "${W}/rows" | sort -u \
	| awk -F. '{printf "%s.%s.%s.%d\n", $1, $2, $3, $4 + 1}' > "${W}/eps"
echo "brigades: $(wc -l < "${W}/rows"), endpoints to read: $(wc -l < "${W}/eps")"

# One ssh per endpoint. C <ip> <email> for every VLESS client, A <ip> <email> <time> for
# every authdb line; <ip> is the slot's own address (BRIGADE_IP, else EXT_IP).
while read -r ep; do
	timeout 90 ssh -n ${SSHO} "ubuntu@${ep}" "sudo bash -c '
for f in /etc/wg-quick-ns.env.wg*; do
  [ -f \"\$f\" ] || continue; n=\${f##*.}
  ip=\$(sed -n \"s/^BRIGADE_IP=//p\" \"\$f\"); [ -n \"\$ip\" ] || ip=\$(sed -n \"s/^EXT_IP=//p\" \"\$f\")
  jq -r \".inbounds[]|select(.protocol==\\\"vless\\\")|.settings.clients[].email\" /opt/xray-\$n/config.json 2>/dev/null | sed \"s|^|C \$ip |\"
  awk -v ip=\"\$ip\" \"{print \\\"A\\\", ip, \\\$1, \\\$2}\" /opt/xray-\$n/authdb.log 2>/dev/null
done; true'" >> "${W}/dump" 2>/dev/null || echo "[!] ${ep} unreachable" >&2
done < "${W}/eps"

awk -v since="${SINCE}" '
FILENAME ~ /dump$/ {
	if ($1 == "C") c[$2 " " $3] = 1
	if ($1 == "A") { k = $2 " " $3; seen[k] = 1; if ($4 >= since) recent[k] = 1 }
	next
}
{
	dom = $1; nip = $2; oip = $4
	o = 0; n = 0; miss = 0; ever = 0; act = 0
	for (k in c) {
		split(k, a, " ")
		if (a[1] == oip) { o++; if (!((nip " " a[2]) in c)) { miss++; if ((oip " " a[2]) in seen) ever++; if ((oip " " a[2]) in recent) act++ } }
		if (a[1] == nip) n++
	}
	tb++; to += o; tn += n; tm += miss; ta += act
	if (o == 0) noold++
	if (miss > 0 || n < o) printf "%-34s old=%-4d new=%-4d missing=%-4d seen_ever=%-3d active_since_%s=%d\n", dom, o, n, miss, ever, since, act
}
END {
	printf "TOTAL brigades=%d users_old=%d users_new=%d missing=%d active_missing=%d old_copies_unreadable=%d\n", tb, to, tn, tm, ta, noold + 0
}' "${W}/dump" "${W}/rows"
