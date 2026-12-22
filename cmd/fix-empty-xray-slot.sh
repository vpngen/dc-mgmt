#!/bin/sh
# fix-empty-xray-slot.sh -- rebuild the slot of a brigade whose /opt/xray-wgN/config.json is empty or broken (seen on
# server 5 after its out-of-memory nights: sql.soloramtin.cyou 10.12, cp.wrysalvia.com 13.12). On an xray-only slot
# that kills VLESS AND Shadowsocks at the next xray start. Repair = the keydesk's full replay from brigade.json
# (`replay -r` as the brigade user on its control: WgDel + WgAdd + every user back, ~3 min outage of that brigade;
# proven 16.10), then the slot is switched back to xray-only at once. The slot directory is copied first.
#
# Run as root on the head node, one brigade after another:
#   sh fix-empty-xray-slot.sh -n <domain> [domain ...]    check only: slot, config size, xray state, users in brigade.json
#   sh fix-empty-xray-slot.sh -y <domain> [domain ...]    repair
# A brigade whose config is fine (one JSON document, xray active) is skipped (nothing touched). Stops at the first repair that does not come back with
# a non-empty config and an active xray.
set -eu
MODE=${1:?-n or -y}; shift
P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
ep_check() { # $1 endpoint, $2 brigade address -> "slot size xray vless_clients marker"
	ssh $P "ubuntu@$1" "sudo sh -s $2" < /dev/null 2>/dev/null <<'EOS' || echo "- - unreachable - -"
N=$(grep -lE "^(PUBLIC_IP|BRIGADE_IP|EXT_IP)=$1\$" /etc/wg-quick-ns.env.wg* 2>/dev/null | sed 's/.*\.//' | head -n 1)
[ -n "$N" ] || { echo "- - no-slot - -"; exit 0; }
C=/opt/xray-$N/config.json
# exactly ONE JSON document: a config written twice (garbage tail, 14.12 chat.damnsanket.link) still passes `jq empty`
# but makes every jq query answer twice - count the documents first
d=$(jq -s length $C 2>/dev/null || echo 0)
if [ "$d" = 1 ]; then v=$(jq '[.inbounds[] | select(.protocol == "vless") | .settings.clients[]] | length' $C 2>/dev/null || echo bad); else v=bad; fi
echo "$N $(stat -c %s $C 2>/dev/null || echo 0) $(systemctl is-active xray-ns@$N) ${v:-bad} $([ -e /opt/xray-$N/xray-only ] && echo xray-only || echo classic)"
EOS
}
for D in "$@"; do
	set -- $(sudo -u vgmigr psql -d vgrealm -X -At -F' ' -c "SELECT b.brigade_id, host(b.endpoint_ipv4), host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.domain_name = '$D' AND b.main" < /dev/null)
	[ "$#" -eq 3 ] || { echo "$D: no main brigade"; continue; }
	BID=$1; IP=$2; CTL=$3; EP=$(echo "$CTL" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')
	B32=$(python3 -I -c "import base64,uuid,sys;print(base64.b32encode(uuid.UUID(sys.argv[1]).bytes).decode().rstrip('='))" "$BID")
	U=$(ssh $P "ubuntu@$CTL" "sudo jq '[.users[] | select((.proto0_secret_router_enc // \"\") != \"\")] | length' /home/$B32/brigade.json" < /dev/null 2>/dev/null || echo "?")
	set -- $(ep_check "$EP" "$IP"); N=$1; SZ=$2; XR=$3; VC=$4; MK=$5
	echo "$D: $IP control $CTL endpoint $EP slot $N, config $SZ bytes, xray $XR, vless clients $VC, $MK; VLESS users in brigade.json $U"
	if [ "$SZ" != 0 ] && [ "$VC" != bad ] && [ "$XR" = active ]; then echo "  fine, nothing to do"; continue; fi
	[ "$MODE" = -y ] || { echo "  would repair"; continue; }
	ssh $P "ubuntu@$EP" "sudo sh -c 'cp -a /opt/xray-$N /root/xray-$N-bak-\$(date -u +%m%d-%H%M%S) && echo \"  slot copied\"'" < /dev/null
	echo "  $(date -u +%T) replay -r (slot rebuilt, ~3 min)"
	ssh $P "ubuntu@$CTL" "sudo -u $B32 /opt/vgkeydesk/replay -r" < /dev/null > /tmp/replay-$B32.log 2>&1; echo "  replay exit $? (log /tmp/replay-$B32.log)"
	sleep 30
	set -- $(ep_check "$EP" "$IP"); echo "  after replay: slot $1, config $2 bytes, xray $3, vless clients $4, $5"
	[ "$2" != 0 ] && [ "$3" = active ] || { echo "  STOP: not back - see /tmp/replay-$B32.log; try plain replay (no -r)"; exit 1; }
	ssh $P "ubuntu@$EP" "sudo sh -c 'slot-xray-only apply $1 >/dev/null 2>&1; sleep 5; slot-xray-only status $1'" < /dev/null | sed 's/^/  /'
done
