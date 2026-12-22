#!/bin/sh
# brigade-ss-check.sh -- why does a brigade's SS (or brigadier access) not answer? Read-only, no secrets printed.
# Per domain: main row, its control (brigade.json: outline_port, users, brigadier) and its endpoint slot
# (slot-xray-only status, who listens on the SS port inside the netns, xray/outline state, config valid,
# authdb logins in 24 h and the brigadier's last login).
#
# Run as root on the head node:  sh brigade-ss-check.sh dom1 [dom2 ...]
# Two ssh per brigade, both to internal addresses (its control and endpoint).
set -u
P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
for dom in "$@"; do
	echo "== ${dom}"
	set -- $(sudo -u vgmigr psql -d vgrealm -X -At -F' ' -c "SELECT b.brigade_id, host(b.endpoint_ipv4), host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.domain_name = '${dom}' AND b.main" < /dev/null)
	if [ "$#" -lt 3 ]; then echo "   no main brigade in vgrealm"; continue; fi
	bid=$1; ip=$2; ctl=$3; ep=$(echo "$ctl" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')
	b32=$(python3 -I -c "import base64,uuid,sys;print(base64.b32encode(uuid.UUID(sys.argv[1]).bytes).decode().rstrip('='))" "$bid")
	echo "   main ${ip}  control ${ctl}  endpoint ${ep}"
	info=$(ssh $P "ubuntu@${ctl}" "sudo jq -r '[(.outline_port // 0), (.endpoint_domain // \"-\"), (.users | length), ([.users[] | select(.is_brigadier == true) | .wg_public_key] | first // \"-\")] | @tsv' /home/${b32}/brigade.json" < /dev/null 2>/dev/null)
	[ -n "$info" ] || { echo "   control: brigade.json unreadable"; continue; }
	op=$(echo "$info" | cut -f1); kd=$(echo "$info" | cut -f2); nu=$(echo "$info" | cut -f3); wg=$(echo "$info" | cut -f4)
	echo "   control: outline_port=${op} endpoint_domain=${kd} users=${nu}"
	ssh $P "ubuntu@${ep}" "sudo sh -s ${ip} ${op} ${wg}" 2>/dev/null <<'EOS' || echo "   endpoint ${ep} unreachable"
IP=$1; OP=$2; WG=$3; WGU=$(printf '%s' "$WG" | tr '+/' '-_')
N=$(grep -lwF "$IP" /etc/wg-quick-ns.env.wg* 2>/dev/null | sed 's/.*\.//' | head -n 1)
[ -n "$N" ] || { echo "   endpoint: no slot with ${IP}"; exit 0; }
SP=$(sed -n 's/^OUTLINE_SS_PORT=//p' /etc/wg-quick-ns.env.$N | head -n 1)
C=/opt/xray-$N/config.json; CV=bad; [ -s "$C" ] && jq empty "$C" 2>/dev/null && CV=ok
echo "   slot ${N}: env port=${SP:-none} (brigade.json ${OP}) config=${CV} size=$(stat -c %s "$C" 2>/dev/null)"
if command -v slot-xray-only >/dev/null 2>&1; then echo "   $(slot-xray-only status "$N" 2>&1 | head -n 1)"; else echo "   slot-xray-only not installed: xray=$(systemctl is-active xray-ns@$N) outline=$(systemctl is-active outline-ss-ns@$N)"; fi
for p in $SP $OP; do echo "   listen :$p -> $(ip netns exec ns$N ss -lntupH 2>/dev/null | awk -v p=":$p" '$5 ~ p"$" {split($NF, a, "\""); print $1 "/" a[2]}' | sort -u | tr '\n' ' ')"; done
S=$(date -u -d '-24 hours' +%FT%T)
for f in /opt/xray-$N/authdb.log /opt/outline-ss-$N/authdb.log; do [ -f "$f" ] && echo "   $(basename $(dirname $f)) authdb: users 24h=$(awk -v s="$S" '$2 >= s {print $1}' "$f" | sort -u | wc -l), last=$(tail -n 1 "$f" | awk '{print $2}')"; done
echo "   brigadier last login: $(cat /opt/xray-$N/authdb.log /opt/outline-ss-$N/authdb.log 2>/dev/null | grep -F -e "$WG" -e "$WGU" | awk '{print $2}' | sort | tail -n 1)"
echo "   restarts xray/outline 24h: $(journalctl -u xray-ns@$N --since '-24h' 2>/dev/null | grep -c 'Started') / $(journalctl -u outline-ss-ns@$N --since '-24h' 2>/dev/null | grep -c 'Started')"
EOS
done
