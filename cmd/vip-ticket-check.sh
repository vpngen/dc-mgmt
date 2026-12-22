#!/bin/sh
# vip-ticket-check.sh -- does the brigadier key a client sent in a ticket still match the server, and is the
# brigade alive? One line per ticket. Input is a FINGERPRINT file (no secrets): the key's uuid / SS password /
# shortId only as sha256 prefixes, pbk (a public key) as 7 chars, sni, host, port - built on the Mac from the
# Jira export. The server side is hashed the same way; nothing secret is printed or stored.
#
# Run as root on the head node:  sh vip-ticket-check.sh <keyfp.tsv> > result.tsv
#   keyfp.tsv: domain ticket kind(vless|ss|none) key_host port secret_h sid_h pbk7 sni   (header line first)
# Columns out: ticket domain server path(entry|direct) slot xray config key detail brigadier_last users_24h
#   key: OK (brigadier's own key, every part matches) | STALE (a part differs: detail says which) |
#        OTHER_USER (the key is a valid key of another user of this brigade) | ABSENT (no such user) | - (no key)
# Two ssh per brigade (its control and endpoint, internal addresses) and one to the DNS server.
set -eu
FP=${1:?keyfp.tsv}
P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
RELAY=$(sudo -u vgvpnapi -H ssh domain-generate@192.168.255.250 'cut -d";" -f1 domain-generate-relay-virt-bm-hz-01.csv' 2>/dev/null | tr '\n' ' ')
printf 'ticket\tdomain\tserver\tpath\tslot\txray\tconfig\tkey\tdetail\tbrigadier_last\tusers_24h\n'
tail -n +2 "$FP" | while IFS='	' read -r dom tk kind host port sh sidh pbk sni; do
	set -- $(sudo -u vgmigr psql -d vgrealm -X -At -F' ' -c "SELECT b.brigade_id, host(b.endpoint_ipv4), host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.domain_name = '${dom}' AND b.main" < /dev/null)
	if [ "$#" -lt 3 ]; then printf '%s\t%s\t-\t-\t-\t-\t-\t-\tno main brigade\t-\t-\n' "$tk" "$dom"; continue; fi
	bid=$1; ip=$2; ctl=$3; srv=$(echo "$ctl" | cut -d. -f3); ep=$(echo "$ctl" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')
	case " ${RELAY} " in *" ${dom} "*) path=entry ;; *) path=direct ;; esac
	b32=$(python3 -I -c "import base64,uuid,sys;print(base64.b32encode(uuid.UUID(sys.argv[1]).bytes).decode().rstrip('='))" "$bid")
	# a dead server (Hostkey) does not answer: that must not stop the run (set -e), only mark the line
	wg=$(ssh $P "ubuntu@${ctl}" "sudo jq -r '.users[] | select(.is_brigadier == true) | .wg_public_key' /home/${b32}/brigade.json" < /dev/null 2>/dev/null | head -n 1) || true
	res=$(ssh $P "ubuntu@${ep}" "sudo sh -s ${ip} ${wg:-none} ${kind} ${sh} ${sidh} ${pbk} ${sni} ${port}" 2>/dev/null <<'EOS'
IP=$1; WG=$2; KIND=$3; SH=$4; SIDH=$5; PBK=$6; SNI=$7; PORT=$8; WGU=$(printf '%s' "$WG" | tr '+/' '-_')
h() { [ -n "$1" ] && printf '%s' "$1" | sha256sum | cut -c1-12 || echo -; }
N=$(grep -lwF "$IP" /etc/wg-quick-ns.env.wg* 2>/dev/null | sed 's/.*\.//' | head -n 1)
[ -n "$N" ] || { printf -- '-\t-\t-\t-\tno slot with this address\t-\t-'; exit 0; }
C=/opt/xray-$N/config.json; Y=/opt/outline-ss-$N/outline-ss-server.config; A=/opt/xray-$N/authdb.log; AO=/opt/outline-ss-$N/authdb.log
XR=$(systemctl is-active xray-ns@$N 2>/dev/null); CV=bad; [ -s "$C" ] && jq empty "$C" 2>/dev/null && CV=ok
KEY=-; DET=-
if [ "$KIND" = vless ] && [ "$CV" = ok ]; then
	BID=$(jq -r --arg a "$WG" --arg b "$WGU" '.inbounds[] | select(.protocol == "vless") | .settings.clients[] | select(.email == $a or .email == $b) | .id' "$C" | head -n 1)
	BSID=$(jq -r --arg a "$WG" --arg b "$WGU" '.inbounds[] | select(.protocol == "vless") | .settings.clients[] | select(.email == $a or .email == $b) | .shortId // empty' "$C" | head -n 1)
	if [ "$(h "$BID")" = "$SH" ]; then KEY=OK; else
		KEY=ABSENT; for i in $(jq -r '.inbounds[] | select(.protocol == "vless") | .settings.clients[].id' "$C"); do [ "$(h "$i")" = "$SH" ] && { KEY=OTHER_USER; break; }; done
	fi
	D=""
	if [ "$SIDH" != "$(h "$BSID")" ]; then
		in=no; for s in $(jq -r '.inbounds[] | select(.protocol == "vless") | .streamSettings.realitySettings.shortIds[]?' "$C"); do [ "$(h "$s")" = "$SIDH" ] && in=yes; done
		[ "$in" = yes ] && D="${D}sid=slot-sid(dies-on-move) " || D="${D}sid=UNKNOWN "
	fi
	[ "$(jq -r --arg s "$SNI" '[.inbounds[] | select(.protocol == "vless") | .streamSettings.realitySettings.serverNames[]?] | index($s) != null' "$C")" = true ] || D="${D}sni=NOT-ON-SERVER "
	PK=$(jq -r '.inbounds[] | select(.protocol == "vless") | .streamSettings.realitySettings.privateKey' "$C" | head -n 1)
	raw=$(printf '%s' "$PK" | tr '_-' '/+' | awk '{l = length % 4; if (l == 2) $0 = $0 "=="; else if (l == 3) $0 = $0 "="; print}' | base64 -d 2>/dev/null | xxd -p | tr -d '\n')
	SPK=$(printf '302e020100300506032b656e04220420%s' "$raw" | xxd -r -p | openssl pkey -inform DER -pubout -outform DER 2>/dev/null | tail -c 32 | base64 | tr '/+' '_-' | tr -d '=' | cut -c1-7)
	[ "$SPK" = "$PBK" ] || D="${D}pbk=DIFFERENT "
	[ "$PORT" = 443 ] || D="${D}port=$PORT "
	[ "$KEY" = OK ] && [ -n "$D" ] && KEY=STALE
	DET=${D:--}
elif [ "$KIND" = ss ]; then
	SP=$(sed -n 's/^OUTLINE_SS_PORT=//p' /etc/wg-quick-ns.env.$N | head -n 1)
	KEY=ABSENT
	for s in $( { jq -r '.inbounds[] | select(.protocol == "shadowsocks") | .settings.clients[]?.password' "$C" 2>/dev/null; awk '/^    secret:/ {print $2}' "$Y" 2>/dev/null; } | sort -u); do [ "$(h "$s")" = "$SH" ] && { KEY=OK; break; }; done
	[ "$PORT" = "$SP" ] || { DET="port key=$PORT server=$SP"; [ "$KEY" = OK ] && KEY=STALE; }
fi
S=$(date -u -d '-24 hours' +%FT%T)
LAST=$(cat "$A" "$AO" 2>/dev/null | grep -F -e "$WG" -e "$WGU" | awk '{print $2}' | sort | tail -n 1)
U=$(cat "$A" "$AO" 2>/dev/null | awk -v s="$S" '$2 >= s {print $1}' | sort -u | wc -l)
printf '%s\t%s\t%s\t%s\t%s\t%s\t%s' "$N" "${XR:-none}" "$CV" "$KEY" "$DET" "${LAST:--}" "$U"
EOS
) || res=$(printf -- '-\t-\t-\t-\tendpoint %s unreachable (dead server?)\t-\t-' "$ep")
	printf '%s\t%s\t%s\t%s\t%s\n' "$tk" "$dom" "$srv" "$path" "${res:-endpoint unreadable}"
done
