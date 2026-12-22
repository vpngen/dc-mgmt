#!/bin/sh
# brigadier-keys.sh -- assemble the CURRENT brigadier keys (SS + VLESS) of a brigade from its live slot, for support to send
# to a client whose own key is stale. The keys go ONLY into a root-only file; the screen shows the brigadier's name and a
# check of each key (method, host:port, pbk prefix, lengths) - never the key itself.
#
# Run as root on the head node:  sh brigadier-keys.sh <domain> [domain ...]
#   -> /root/vip-keys/<domain>.txt (0600). Read it yourself (`cat`), send it privately, then delete the file.
# The brigadier = the user with is_brigadier in brigade.json (the number in a key's name is NOT the keydesk user number).
# The slot config must be exactly ONE JSON document (a doubled config gives broken keys - repair it first with
# fix-empty-xray-slot.sh). SS comes from xray's shadowsocks clients; on a classic slot (SS in Outline only) the line says
# NO_SS - the brigadier copies the SS key from the keydesk.
# sni = the first FOREIGN xray serverName (Russian decoy names like m.vk.com time out on the way).
# KEYHOST=ip: put the brigade's IP address into the keys instead of its domain (domain dead or expired, VGSP-3720 16.12);
#   the file is then <domain>-ip.txt. Reality does not need the domain (sni is a decoy name), Outline/SS takes an IP too.
# Network: per domain one ssh to its control and two to its endpoint (internal 10.30.x).
set -eu
OUT=/root/vip-keys; mkdir -p "$OUT"; chmod 700 "$OUT"; umask 077
P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
for D in "$@"; do
	set -- $(sudo -u vgmigr psql -d vgrealm -X -At -F' ' -c "SELECT b.brigade_id, host(b.endpoint_ipv4), host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.domain_name = '$D' AND b.main" < /dev/null)
	[ "$#" -eq 3 ] || { echo "$D: no main brigade"; continue; }
	IP=$2; CTL=$3; EP=$(echo "$CTL" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')
	B=$(python3 -I -c "import base64,uuid,sys;print(base64.b32encode(uuid.UUID(sys.argv[1]).bytes).decode().rstrip('='))" "$1")
	BR=$(ssh -n $P "ubuntu@$CTL" "sudo jq -r '[.users[] | select(.is_brigadier == true) | [.wg_public_key, .name] | @tsv][0] // empty' /home/$B/brigade.json" 2>/dev/null) || BR=""
	[ -n "$BR" ] || { echo "$D: no brigadier in brigade.json (control $CTL)"; continue; }
	W=$(printf '%s' "$BR" | cut -f1); NAME=$(printf '%s' "$BR" | cut -f2)
	FR=$(python3 -I -c "import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1]))" "$NAME")
	H=$D; F="$OUT/$D.txt"; [ "${KEYHOST:-}" = ip ] && { H=$IP; F="$OUT/$D-ip.txt"; }
	ssh $P "ubuntu@$EP" "sudo sh -s -- '$W' '$H' '$FR' '$IP'" > "$F" <<'EOS' || echo "ENDPOINT_UNREACHABLE" > "$F"
W=$1; D=$2; FR=$3; IP=$4; WU=$(printf '%s' "$W" | tr '+/' '-_')
N=$(grep -lwF "$IP" /etc/wg-quick-ns.env.wg* 2>/dev/null | sed 's/.*\.//' | head -n 1); [ -n "$N" ] || { echo "NO_SLOT"; exit 0; }
C=/opt/xray-$N/config.json
[ "$(jq -s length $C 2>/dev/null)" = 1 ] || { echo "CONFIG_NOT_ONE_DOCUMENT slot $N"; exit 0; }
q() { jq -r --arg a "$W" --arg b "$WU" "$1" $C | head -n 1; }
SP=$(sed -n 's/^OUTLINE_SS_PORT=//p' /etc/wg-quick-ns.env.$N | head -n 1)
PW=$(q '.inbounds[] | select(.protocol == "shadowsocks") | .settings.clients[]? | select(.email == $a or .email == $b) | .password')
M=$(q '[.inbounds[] | select(.protocol == "shadowsocks") | (.settings.method // .settings.clients[0].method)][0] // "chacha20-ietf-poly1305"')
if [ -n "$PW" ]; then U=$(printf '%s:%s' "$M" "$PW" | base64 -w 0 | tr '+/' '-_' | tr -d '='); echo "ss://$U@$D:$SP/?outline=1&prefix=%16%03%01%00%C2%A8%01%01#$FR"; else echo "NO_SS"; fi
ID=$(q '.inbounds[] | select(.protocol == "vless") | .settings.clients[] | select(.email == $a or .email == $b) | .id')
if [ -n "$ID" ]; then
	SID=$(q '.inbounds[] | select(.protocol == "vless") | .settings.clients[] | select(.email == $a or .email == $b) | .shortId // empty')
	FL=$(q '.inbounds[] | select(.protocol == "vless") | .settings.clients[] | select(.email == $a or .email == $b) | .flow // "xtls-rprx-vision"')
	# sni: the first FOREIGN name of xray's serverNames. A Russian decoy name (m.vk.com) to an address that is not that
	# service's times out on the way (15.12 mx2.molarenkar.observer: the same key with www.mozilla.org connected, with
	# m.vk.com it did not); nginx routes every name to xray ("default" line), so its list does not matter.
	SNI=""
	for s in $(jq -r '.inbounds[] | select(.protocol == "vless") | .streamSettings.realitySettings.serverNames[]' $C); do
		case "$s" in *.ru|*vk.com|*vk.ru|*yandex*|*mail.ru|*ok.ru|*mvideo*|*ozon*|*wildberries*|*sber*|*gosuslugi*|*rutube*|*avito*|*kinopoisk*) continue ;; esac
		SNI=$s; break
	done
	[ -n "$SNI" ] || { echo "NO_FOREIGN_SNI slot $N"; exit 0; }
	PK=$(q '[.inbounds[] | select(.protocol == "vless") | .streamSettings.realitySettings.privateKey][0]')
	raw=$(printf '%s' "$PK" | tr '_-' '/+' | awk '{l = length % 4; if (l == 2) $0 = $0 "=="; else if (l == 3) $0 = $0 "="; print}' | base64 -d 2>/dev/null | xxd -p | tr -d '\n')
	PBK=$(printf '302e020100300506032b656e04220420%s' "$raw" | xxd -r -p | openssl pkey -inform DER -pubout -outform DER 2>/dev/null | tail -c 32 | base64 | tr '/+' '_-' | tr -d '=')
	echo "vless://$ID@$D:443?security=reality&encryption=none&pbk=$PBK&headerType=none&fp=chrome&type=tcp&flow=$FL&sni=$SNI&sid=$SID#$FR"
else echo "NO_VLESS"; fi
EOS
	chmod 600 "$F"
	echo "== $D ($IP, control $CTL) brigadier: $NAME -> $F"
	python3 -I - "$F" <<'EOPY'
import base64, sys, urllib.parse
for l in open(sys.argv[1]):
    l = l.strip()
    try:
        if l.startswith("ss://"):
            u, rest = l[5:].split("@", 1); dec = base64.urlsafe_b64decode(u + "=" * (-len(u) % 4)).decode(); m, pw = dec.split(":", 1)
            ok = "\n" not in dec and m.count("-") >= 1
            print("   ss    %s: method=%s, password length %d, host:port %s" % ("ok" if ok else "BROKEN", m, len(pw), rest.split("/")[0]))
        elif l.startswith("vless://"):
            s = urllib.parse.urlsplit(l); qq = dict(urllib.parse.parse_qsl(s.query))
            ok = len(qq.get("pbk", "")) == 43 and qq.get("sni") and s.username
            print("   vless %s: host %s, pbk %s, sni %s, sid length %d" % ("ok" if ok else "BROKEN", s.hostname, qq.get("pbk", "")[:7], qq.get("sni"), len(qq.get("sid", ""))))
        else: print("   " + l[:60])
    except Exception as e: print("   BROKEN line:", type(e).__name__)
EOPY
done
