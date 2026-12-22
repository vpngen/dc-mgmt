#!/bin/sh
# seat-brigadier-keys.sh -- rebuild a brigade's BRIGADIER VLESS and Outline keys from
# live server state, for testing a brigade after a move. Same method as
# RUNBOOK-recover-brigadier-keys.md, with three changes for seat (shared-address) slots:
#   1. the slot is found by BRIGADE_IP in /etc/wg-quick-ns.env.wgN (a shared slot's
#      namespace holds the corridor 172.31.N.2, not the brigade's address), then by
#      EXT_IP (classic slot), then by the namespace address as the runbook does;
#   2. the key host falls back to the brigade's DOMAIN, never to the address: a V
#      address (198.18.x) is not reachable from anywhere;
#   3. the endpoint part runs under bash (the Outline JSON branch uses <<<).
#
# Read-only: reads brigade.json, the xray config and the outline config; writes and
# restarts nothing.
#
# Run as vgadmin on the head node:   ./seat-brigadier-keys.sh old.adultdama.cc
#
# It prints LIVE SECRETS (the brigadier's keys): hand them to whoever tests, do not
# paste them into chats or tickets, delete them from the test device afterwards.
# A test connection shows up as the brigadier's own activity (authdb.log, last_seen).

set -e

D="$1"
[ -n "${D}" ] || { echo "usage: $0 <domain>" >&2; exit 1; }
echo "${D}" | grep -Eq '^[A-Za-z0-9.-]+$' || { echo "[-] not a domain: ${D}" >&2; exit 1; }

KEY=${KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
SSHO="-o IdentitiesOnly=yes -o IdentityFile=${KEY} -o BatchMode=yes -o ConnectTimeout=8"

ROW="$(psql -d vgrealm -X -q -t -A -F' ' -c "SELECT b.brigade_id, host(b.endpoint_ipv4), host(p.control_ip)
FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id
WHERE b.domain_name = '${D}' AND b.main;")"
[ -n "${ROW}" ] || { echo "[-] no main brigade with domain ${D}" >&2; exit 1; }
set -- ${ROW}
BID="$1"; IP="$2"; CTRL="$3"
EP="$(echo "${CTRL}" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')"
B32="$(python3 -c "import base64,uuid,sys;print(base64.b32encode(uuid.UUID(sys.argv[1]).bytes).decode().rstrip('='))" "${BID}")"
echo "brigade ${BID} (${B32}) on ${IP}, control ${CTRL}, endpoint ${EP}"

# --- brigadier identity and port from the control node's brigade.json ---
eval "$(timeout 30 ssh -n ${SSHO} "ubuntu@${CTRL}" "sudo jq -r '
  \"WGPUB=\"+(.users[]|select(.is_brigadier==true)|.wg_public_key),
  \"PPORT=\"+(.proto0_port|tostring),
  \"EPDOM=\"+(.endpoint_domain // \"\")
' /home/${B32}/brigade.json")"
BNAME="$(timeout 30 ssh -n ${SSHO} "ubuntu@${CTRL}" "sudo jq -r '.users[]|select(.is_brigadier==true)|.name' /home/${B32}/brigade.json")"
[ -n "${WGPUB}" ] || { echo "[-] no brigadier in /home/${B32}/brigade.json on ${CTRL}" >&2; exit 1; }
HOST="${EPDOM:-${D}}"
LABEL="$(python3 -c "import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1],safe=''))" "${BNAME}")"
echo "brigadier: ${BNAME} | host=${HOST} | proto0_port=${PPORT}"

# --- build both keys on the endpoint node ---
timeout 60 ssh ${SSHO} "ubuntu@${EP}" "sudo bash -s" <<EOF
IP=${IP}; WGPUB='${WGPUB}'; PPORT='${PPORT}'; HOST='${HOST}'; LABEL='${LABEL}'
F=\$(grep -lx "BRIGADE_IP=\$IP" /etc/wg-quick-ns.env.wg* 2>/dev/null | head -n 1)
[ -n "\$F" ] || F=\$(grep -lx "EXT_IP=\$IP" /etc/wg-quick-ns.env.wg* 2>/dev/null | head -n 1)
if [ -n "\$F" ]; then
  WG=\${F##*.}
else
  NS=\$(for n in \$(ip netns list|awk '{print \$1}'); do ip netns exec \$n ip -4 -br addr 2>/dev/null|grep -qw \$IP && { echo \$n; break; }; done)
  WG=\${NS#ns}
fi
[ -n "\$WG" ] || { echo "no slot for \$IP on this endpoint"; exit 9; }
XCFG=/opt/xray-\${WG}/config.json; OCFG=/opt/outline-ss-\${WG}/outline-ss-server.config
echo "slot=\$WG"

# ---- VLESS ----
WGURL=\$(printf '%s' "\$WGPUB"|tr '+/' '-_')
ID=\$(jq -r --arg a "\$WGPUB" --arg b "\$WGURL" '.inbounds[]|select(.protocol=="vless")|.settings.clients[]|select(.email==\$a or .email==\$b)|.id' "\$XCFG"|head -1)
SNI=\$(jq -r '.inbounds[]|select(.protocol=="vless")|.streamSettings.realitySettings.serverNames[0]' "\$XCFG"|head -1)
# the brigadier's own sid (from brigade.json, survives a move), never shortIds[0]: that one
# belongs to the slot and is regenerated on every move, which kills a key built with it
SID=\$(jq -r --arg a "\$WGPUB" --arg b "\$WGURL" '.inbounds[]|select(.protocol=="vless")|.settings.clients[]|select(.email==\$a or .email==\$b)|.shortId // empty' "\$XCFG"|head -1)
[ -n "\$SID" ] || { echo "VLESS: brigadier client has no shortId on this slot"; ID=; }
P=\$(jq -r '.inbounds[]|select(.protocol=="vless")|.streamSettings.realitySettings.privateKey' "\$XCFG"|head -1)
raw=\$(printf '%s' "\$P"|tr '_-' '/+'|awk '{l=length%4;if(l==2)\$0=\$0"==";else if(l==3)\$0=\$0"=";print}'|base64 -d|xxd -p|tr -d '\n')
PBK=\$(printf '302e020100300506032b656e04220420%s' "\$raw"|xxd -r -p|openssl pkey -inform DER -pubout -outform DER 2>/dev/null|tail -c 32|base64|tr '/+' '_-'|tr -d '=')
[ -n "\$ID" ] && echo "VLESS: vless://\${ID}@\${HOST}:\${PPORT}?security=reality&encryption=none&pbk=\${PBK}&headerType=none&fp=chrome&type=tcp&flow=xtls-rprx-vision&sni=\${SNI}&sid=\${SID}#\${LABEL}" || echo "VLESS: brigadier not in xray clients (proto0 off?)"

# ---- Outline (ss) ----  join is id = base64url(wg_public_key)
if jq -e . "\$OCFG" >/dev/null 2>&1; then
  read OPORT SECRET <<< "\$(jq -r --arg i "\$WGURL" '(.keys//[])[]|select(.id==\$i)|"\(.port) \(.secret)"' "\$OCFG"|head -1)"
else
  OPORT=\$(awk -v id="\$WGURL" '\$0 ~ "id: "id{f=1} f&&/port:/{print \$2;exit}' "\$OCFG")
  SECRET=\$(awk -v id="\$WGURL" '\$0 ~ "id: "id{f=1} f&&/secret:/{print \$2;exit}' "\$OCFG")
fi
if [ -n "\$SECRET" ] && [ -n "\$OPORT" ]; then
  B=\$(printf '%s' "chacha20-ietf-poly1305:\${SECRET}"|base64|tr -d '\n'|tr -d '=')
  echo "SS:    ss://\${B}@\${HOST}:\${OPORT}/?outline=1&prefix=%16%03%01%00%C2%A8%01%01#\${LABEL}"
else
  echo "SS:    no Outline entry for this user on the slot"
fi
EOF
