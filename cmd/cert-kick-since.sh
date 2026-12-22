#!/bin/sh
# cert-kick-since.sh -- issue the domain certificate for every MAIN brigade whose instance was created after a moment
# (moved, restored or new) and that has no certificate yet. dehydrated-ns@wgN finds its domain only through TXT
# <crc32(ip)>.reverse.domains (context/DNS-REVERSE-CERTS.md): this tool first checks that this TXT lists the domain
# (else DNS-NOT-READY, nothing started), then on the endpoint finds the slot by address and runs
# `systemctl start dehydrated-ns@wgN` - start, never restart; xray, nginx and the slot are not touched.
#
# Run as root on the head node:
#   sh cert-kick-since.sh '2026-12-09 07:50' [-n] [-net 10.30.6.0/24]
#     -n    list only (reverse TXT check + cert present?), start nothing
#     -net  only brigades whose control is in this network
# Per line: domain address endpoint slot result (already | DNS-NOT-READY | started | would-start | no-slot | unreachable).
# One DNS query to our DNS server and one ssh to the internal endpoint per brigade, one after another.
set -eu
SINCE=${1:?"since 'YYYY-MM-DD HH:MM' (UTC)"}; shift; DRY=0; NET=0.0.0.0/0
while [ $# -gt 0 ]; do case "$1" in -n) DRY=1; shift ;; -net) NET=$2; shift 2 ;; *) echo "unknown $1" >&2; exit 1 ;; esac; done
RNS=${RNS:-167.235.19.231}
P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
crc() { printf '%s' "$1" | gzip -1c | tail -c8 | od -An -tu4 -N4 | tr -d ' '; }
echo "zone reverse.domains @${RNS}: $(dig reverse.domains SOA @${RNS} +time=3 +tries=1 | grep -oE 'status: [A-Z]+')" >&2
sudo -u vgmigr psql -d vgrealm -X -At -F' ' -c "
SELECT b.domain_name, host(b.endpoint_ipv4), host(p.control_ip)
FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id
JOIN stats.brigades_stats st ON st.brigade_id = b.brigade_id AND st.instance_id = b.instance_id
WHERE b.main AND b.domain_name IS NOT NULL AND p.control_ip <<= '${NET}'
  AND st.instance_created_at >= '${SINCE}'::timestamp
ORDER BY p.control_ip, b.endpoint_ipv4" < /dev/null | while read -r dom ip ctl; do
	ep=$(echo "$ctl" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')
	if ! dig +short +time=3 +tries=1 "$(crc "$ip").reverse.domains" TXT "@${RNS}" | tr -d '"' | grep -qxF "$dom"; then
		echo "$dom $ip $ep - DNS-NOT-READY"; continue
	fi
	r=$(ssh $P "ubuntu@$ep" "sudo sh -s $ip $dom $DRY" 2>/dev/null <<'EOS'
IP=$1; D=$2; DRY=$3
f=$(grep -lE "^(PUBLIC_IP|BRIGADE_IP|EXT_IP)=$IP\$" /etc/wg-quick-ns.env.wg* 2>/dev/null | head -n 1); [ -n "$f" ] || { echo "- no-slot"; exit 0; }
N=${f##*.}
[ -s /etc/dehydrated/certs/$D/fullchain.pem ] && { echo "$N already"; exit 0; }
[ "$DRY" = 1 ] && { echo "$N would-start"; exit 0; }
systemctl start dehydrated-ns@$N && echo "$N started"
EOS
) || r="- unreachable"
	echo "$dom $ip $ep $r"
done
