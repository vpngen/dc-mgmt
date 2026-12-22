#!/bin/sh
# seat-decoy-links.sh -- keep VLESS alive for the PRIMARY brigade of every shared address.
#
# On a shared address the primary's Reality dest is the secondary's nginx
# (XRAY_DEST=172.31.N.2:443), and Reality copies the TLS handshake of dest for every
# connection, its own users included. The secondary's nginx can only finish that
# handshake for the primary's decoy names (Reality serverNames) if
# /etc/dehydrated/certs/<name> exists ("branch A" links). On a fresh address where the
# secondary arrives first, nothing creates them: "tlsv1 alert internal error", and every
# VLESS user of the primary times out (found 30.10 on 10.30.2.9, support.fluidlets.cc).
#
# For every slot with XRAY_DEST on the given endpoints, this tests the handshake to
# XRAY_DEST for each serverName of the slot, from the slot's own namespace. With -fix,
# a failing name is linked to a certificate directory that really holds fullchain.pem:
# certs/wgN when it resolves, otherwise any real domain directory. Reality only needs
# the handshake to complete, not this brigade's own certificate; and on a shared
# address certs/wgN is unreliable: both slots' dehydrated see both domains, so wg3 may
# point at the other brigade's domain and wg2 may not exist at all (10.30.2.9, 30.10).
# A missing name is created, a link whose target has no fullchain.pem is replaced, a
# real directory is never touched. No restart: nginx resolves the cert per request.
# Undo: remove the links this printed as "fixed".
#
# Run as vgadmin on the head node:
#   ./seat-decoy-links.sh 10.30.2.9                     check one endpoint
#   ./seat-decoy-links.sh -machine 10.30.2              check every endpoint of a seat machine
#   ./seat-decoy-links.sh -fix -machine 10.30.2         and repair
# EXIT: 0 every primary handshake passes (after -fix), 1 some still fail or unreachable

KEY=${KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
SSHO="-o IdentitiesOnly=yes -o IdentityFile=${KEY} -o BatchMode=yes -o ConnectTimeout=8"

FIX=""
EPS=""
while [ $# -gt 0 ]; do
	case "$1" in
		-fix)     FIX="1"; shift ;;
		-machine)
			echo "$2" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || { echo "[-] -machine wants three octets, e.g. 10.30.2" >&2; exit 1; }
			# incus-ct-N at .(4+2N), endpoint at +1, N = 0..31
			EPS="${EPS} $(i=5; while [ $i -le 67 ]; do printf '%s.%d ' "$2" $i; i=$((i + 2)); done)"
			shift 2 ;;
		-*)       echo "[-] unknown option: $1" >&2; exit 1 ;;
		*)        EPS="${EPS} $1"; shift ;;
	esac
done
[ -n "${EPS}" ] || { sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

BAD=0
for ep in ${EPS}; do
	out="$(timeout 120 ssh ${SSHO} "ubuntu@${ep}" "sudo FIX='${FIX}' bash -s" 2>&1 <<'EOF'
cd /etc/dehydrated/certs 2>/dev/null || { echo "RESULT no-certs-dir"; exit 0; }
fail=0; fixed=0; prim=0
# a directory that surely holds a certificate, for slot $1
pick () {
  if [ -s "$1/fullchain.pem" ]; then echo "$1"; return; fi
  for d in */; do d=${d%/}; [ -L "$d" ] && continue; [ -s "$d/fullchain.pem" ] && { echo "$d"; return; }; done
}
for f in /etc/wg-quick-ns.env.wg*; do
  [ -f "$f" ] || continue
  dest=$(sed -n 's/^XRAY_DEST=//p' "$f"); [ -n "$dest" ] || continue
  n=${f##*.}; prim=$((prim + 1))
  cfg=/opt/xray-$n/config.json
  for name in $(jq -r '.inbounds[]|select(.protocol=="vless")|.streamSettings.realitySettings.serverNames[]' "$cfg" 2>/dev/null); do
    hs () { ip netns exec ns$n timeout 8 openssl s_client -connect "$dest:443" -servername "$name" </dev/null 2>&1 | grep -q -m1 'subject='; }
    if hs; then continue; fi
    if [ -n "$FIX" ] && { [ ! -e "$name" ] || { [ -L "$name" ] && [ ! -s "$name/fullchain.pem" ]; }; }; then
      tgt=$(pick "$n")
      if [ -n "$tgt" ]; then
        ln -snf "$tgt" "$name" && chown -h www-data:www-data "$name"
        if hs; then echo "fixed $n $name -> $tgt"; fixed=$((fixed + 1)); continue; fi
      fi
    fi
    echo "FAIL $n $name"; fail=$((fail + 1))
  done
done
echo "RESULT primaries=$prim fixed=$fixed failing=$fail"
EOF
)" || true
	res="$(echo "${out}" | sed -n 's/^RESULT //p' | tail -n 1)"
	if [ -z "${res}" ]; then
		printf '%-14s UNREACHABLE: %s\n' "${ep}" "$(echo "${out}" | tr '\n' ' ' | cut -c1-100)"
		BAD=$((BAD + 1))
		continue
	fi
	printf '%-14s %s\n' "${ep}" "${res}"
	echo "${out}" | grep -E '^(fixed|FAIL) ' | sed 's/^/    /'
	case "${res}" in *"failing=0"*|"no-certs-dir") : ;; *) BAD=$((BAD + 1)) ;; esac
done
[ "${BAD}" -eq 0 ]
