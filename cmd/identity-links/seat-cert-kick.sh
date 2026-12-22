#!/bin/sh
# seat-cert-kick.sh -- issue the keydesk certificate for brigades that were moved
# before DNS pointed at their new address.
#
# dehydrated-ns@wgN runs when the slot starts (ExecStartPre of wg-quick-ns@),
# which during a migration is BEFORE delegation-sync re-points the domain, and
# for a V seat before delegation-sync-seats publishes X. It then finds no name
# for the address in <crc32(ip)>.reverse.domains and issues nothing; the next
# try is the daily timer, so the keydesk link is dead (ERR_SSL_PROTOCOL_ERROR)
# for up to a day while everything else works.
#
# Input on stdin, one brigade per line, as written by
# "migr-evacuate-to-seats.sh verify" (<plan>.verify-<ts>.certs):
#   <endpoint ctrl ip> <brigade ip> <domain> <public ip>
#
# Run as vgadmin on the head node (the endpoint key lives there):
#   sudo cat /home/vgmigr/tmp/evac-70-....plan.verify-....certs | ./seat-cert-kick.sh
#
# Per line: the reverse TXT must already list the domain (else DNS-NOT-READY,
# nothing is touched); then "systemctl start dehydrated-ns@wgN" on the endpoint
# for the slot of that brigade ip: BRIGADE_IP on a shared-address slot (its EXT_IP
# is the private corridor 172.31.N.2), EXT_IP on a classic one. Starting it does not restart the
# slot, xray or nginx. After all lines, waits WAIT seconds and checks TLS again.

KEY=${KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
SSH_USER=${SSH_USER:-"ubuntu"}
# The resolver dehydrated-ns@ itself asks for reverse.domains.
REVERSE_NS=${REVERSE_NS:-"167.235.19.231"}
WAIT=${WAIT:-"120"}

[ -r "${KEY}" ] || { echo "[-] key not readable: ${KEY}" >&2; exit 1; }
command -v dig >/dev/null 2>&1 || { echo "[-] dig not found" >&2; exit 1; }

KICKED="$(mktemp)"
trap 'rm -f "${KICKED}"' EXIT

# Same number dehydrated-ns@ computes: the CRC32 from the gzip trailer.
crc () {
	printf '%s' "$1" | gzip -1c | tail -c8 | od -An -tu4 -N4 | tr -d ' '
}

# Valid = the TLS handshake completed and the certificate verified, whatever
# the request returned: over HTTP/2 the endpoint's nginx resets the stream for
# "/" (code 000) on a good certificate (30.10).
tls () {
	_o="$(curl -s -o /dev/null --http1.1 --max-time 10 --resolve "$1:443:$2" \
		-w '%{http_code} %{ssl_verify_result} %{time_appconnect}' "https://$1/" 2>/dev/null)" || true
	if [ "$(echo "${_o}" | awk '{print $2}')" = "0" ] && \
	   [ "$(echo "${_o}" | awk '{print ($3 + 0 > 0) ? "hs" : "none"}')" = "hs" ]; then
		echo "valid"
	else
		echo "NO-TLS(${_o})"
	fi
}

while read -r ep ip dom x; do
	[ -n "${x}" ] || continue
	printf '%-15s %-15s %-40s ' "${ep}" "${ip}" "${dom}"

	if [ "$(tls "${dom}" "${x}")" = "valid" ]; then
		echo "already valid"
		continue
	fi

	if ! dig +short +time=3 +tries=2 "$(crc "${x}").reverse.domains" TXT "@${REVERSE_NS}" \
		| tr -d '"' | tr ' ' '\n' | grep -qxF "${dom}"; then
		echo "DNS-NOT-READY (reverse TXT of ${x} lacks the domain; rerun later)"
		continue
	fi

	out="$(ssh -n -o BatchMode=yes -o ConnectTimeout=10 -i "${KEY}" "${SSH_USER}@${ep}" \
		"sudo sh -c 'f=\$(grep -lx BRIGADE_IP=${ip} /etc/wg-quick-ns.env.wg* 2>/dev/null | head -n 1); [ -n \"\$f\" ] || f=\$(grep -lx EXT_IP=${ip} /etc/wg-quick-ns.env.wg* 2>/dev/null | head -n 1); [ -n \"\$f\" ] || exit 9; n=\${f##*.}; systemctl start dehydrated-ns@\$n.service && echo \$n'" 2>&1)"
	rc=$?
	case "${rc}" in
		0) echo "started dehydrated-ns@${out}"; echo "${dom} ${x}" >> "${KICKED}" ;;
		9) echo "NO SLOT with BRIGADE_IP or EXT_IP ${ip} on ${ep}" ;;
		*) echo "ssh/systemctl failed rc=${rc}: $(echo "${out}" | tr '\n' ' ' | cut -c1-100)" ;;
	esac
done

[ -s "${KICKED}" ] || exit 0

echo "waiting ${WAIT}s for dehydrated ..."
sleep "${WAIT}"
ok=0; bad=0
while read -r dom x; do
	r="$(tls "${dom}" "${x}")"
	if [ "${r}" = "valid" ]; then
		ok=$((ok + 1))
	else
		bad=$((bad + 1))
		echo "still ${r}: ${dom} on ${x}"
	fi
done < "${KICKED}"
echo "certificates now valid: ${ok}, still missing: ${bad}"
