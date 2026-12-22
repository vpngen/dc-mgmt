# replay-one-brigade.sh -- rebuild the slot of one brigade from its brigade.json when the slot lost its users: xray runs,
# but the config holds no SS inbound and no VLESS clients (forums.oldenmihael.icu 15.12 after the out-of-memory nights of
# server 5: ss_xray=0 ss_yaml=0 vless clients 0). fix-empty-xray-slot.sh skips such a slot because the config is valid.
# Repair = the keydesk's full replay (`replay -r` as the brigade user on its control, ~3 min outage of that brigade),
# then the slot goes back to xray-only. The slot directory is copied first. Refuses when brigade.json has no users.
#
# Run as root on the head node:  sh replay-one-brigade.sh <domain>
# Network: ssh to the brigade's control and endpoint only (internal 10.30.x).
set -u
D=${1:?domain}
P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
set -- $(sudo -u vgmigr psql -d vgrealm -X -At -F' ' -c "SELECT b.brigade_id, host(b.endpoint_ipv4), host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.domain_name = '$D' AND b.main" < /dev/null)
[ "$#" -eq 3 ] || { echo "$D: no main brigade"; exit 1; }
BID=$1; IP=$2; CTL=$3; EP=$(echo "$CTL" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')
B32=$(python3 -I -c "import base64,uuid,sys;print(base64.b32encode(uuid.UUID(sys.argv[1]).bytes).decode().rstrip('='))" "$BID")
N=$(ssh -n $P "ubuntu@$EP" "grep -lE '^(PUBLIC_IP|BRIGADE_IP|EXT_IP)=$IP\$' /etc/wg-quick-ns.env.wg* | sed 's/.*\.//' | head -n 1")
[ -n "$N" ] || { echo "$D: no slot for $IP on $EP"; exit 1; }
slot() { ssh -n $P "ubuntu@$EP" "sudo slot-xray-only status $N; sudo jq -r '\"vless clients: \" + ([.inbounds[] | select(.protocol == \"vless\") | .settings.clients[]] | length | tostring)' /opt/xray-$N/config.json"; }
U=$(ssh -n $P "ubuntu@$CTL" "sudo jq -r '\"\(.users | length) \([.users[] | select(.is_brigadier)] | length)\"' /home/$B32/brigade.json" 2>/dev/null)
echo "$D: $IP control $CTL endpoint $EP slot $N; brigade.json users/brigadier: ${U:-unreadable}"
echo "before:"; slot | sed 's/^/  /'
set -- $U
[ "${1:-0}" -gt 0 ] && [ "${2:-0}" -gt 0 ] || { echo "STOP: brigade.json has no users or no brigadier - look by hand"; exit 1; }
ssh -n $P "ubuntu@$EP" "sudo cp -a /opt/xray-$N /root/xray-$N-bak-\$(date -u +%m%d-%H%M%S)" && echo "slot copied"
echo "$(date -u +%T) replay -r (slot rebuilt, ~3 min)"
ssh -n $P "ubuntu@$CTL" "sudo -u $B32 /opt/vgkeydesk/replay -r" > "/root/replay-$B32.log" 2>&1; echo "replay exit $? (log /root/replay-$B32.log)"
sleep 30
ssh -n $P "ubuntu@$EP" "sudo slot-xray-only apply $N > /dev/null 2>&1; sleep 5"
echo "after:"; slot | sed 's/^/  /'
