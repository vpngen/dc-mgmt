#!/bin/sh
#
# Read-only inventory of an incus machine before turning its pairs into two-seat
# pairs. Run on the head node as vgadmin (needs the bootstrap key and psql peer
# auth). Nothing is written on the containers or in the database.
#
#   seat-inventory.sh <control /24 prefix, e.g. 10.30.2> [first_control_host=4] [last_control_host=252]
#
# Walks control .4/.5, .6/.7, ... and stops after two pairs in a row that do not
# answer. One block per pair; the DB part at the end says which pairs are known.

set -u

NET="${1:?usage: $0 <control /24 prefix, e.g. 10.30.2> [first] [last]}"
FIRST="${2:-4}"
LAST="${3:-252}"
KEY="${SSH_KEY:-${HOME}/.ssh/id_ecdsa.preprod}"
SSHO="-o IdentitiesOnly=yes -o IdentityFile=${KEY} -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"

ctl_probe='
echo "host=$(hostname)"
echo "ctrl0_fdcc=$(ip -6 -o addr show dev ctrl0 2>/dev/null | grep -c " fdcc:")"
echo "identity_links=$(systemctl is-active vg-identity-links 2>/dev/null)"
echo "home_dirs=$(ls /home 2>/dev/null | grep -vc "^ubuntu$")"
'

ep_probe='
echo "host=$(hostname)"
echo "ctrl0_fdcc=$(ip -6 -o addr show dev ctrl0 2>/dev/null | grep -c " fdcc:")"
echo "identity_links=$(systemctl is-active vg-identity-links 2>/dev/null)"
echo "slots=$(ls /etc/wg-quick-ns.env.wg* 2>/dev/null | wc -l)"
echo "front_map=$(grep -c "^[0-9]" /etc/wg-front.map 2>/dev/null || echo none)"
echo "xt_socket=$(grep -c "^xt_socket " /proc/modules 2>/dev/null)"
for f in /wg-mng.sh /etc/systemd/system/wg-quick-ns@.service /etc/systemd/system/xray-ns@.service /etc/systemd/system/dehydrated-ns@.service; do
        echo "sha $(sha256sum "$f" 2>/dev/null | cut -c1-12) $f"
done
echo "ip_wan=$(cat /ip_wan.txt 2>/dev/null | tr -s ", \n" "  ")"
echo "wan_addrs=$(ip -4 -o addr show 2>/dev/null | awk "\$2 ~ /^wan/ {sub(/\/.*/, \"\", \$4); print \$2\"=\"\$4}" | sort -V | tr "\n" " ")"
'

misses=0
c="${FIRST}"
while [ "${c}" -le "${LAST}" ]; do
        e=$((c + 1))
        echo "===== pair ${NET}.${c} / ${NET}.${e}"

        ctl_out="$(ssh ${SSHO} "ubuntu@${NET}.${c}" "sudo sh -s" 2>&1 <<EOF
${ctl_probe}
EOF
)"
        ctl_rc=$?
        ep_out="$(ssh ${SSHO} "ubuntu@${NET}.${e}" "sudo sh -s" 2>&1 <<EOF
${ep_probe}
EOF
)"
        ep_rc=$?

        if [ "${ctl_rc}" -ne 0 ] && [ "${ep_rc}" -ne 0 ]; then
                # A stale known_hosts entry also lands here; the reason tells it apart.
                echo "no answer (ctl rc=${ctl_rc}: $(echo "${ctl_out}" | tail -n 1)) (ep rc=${ep_rc}: $(echo "${ep_out}" | tail -n 1))"
                misses=$((misses + 1))
                [ "${misses}" -ge 2 ] && { echo "===== two silent pairs in a row, stop"; break; }
        else
                misses=0
                echo "-- control ${NET}.${c} rc=${ctl_rc}"; echo "${ctl_out}"
                echo "-- endpoint ${NET}.${e} rc=${ep_rc}"; echo "${ep_out}"
        fi

        c=$((c + 2))
done

echo "===== database: pairs on ${NET}.0/24"
psql -d vgrealm -X -q -A -F ' | ' -c "
SELECT host(p.control_ip) AS control, p.is_active,
       count(pei.endpoint_ipv4) AS addrs,
       count(*) FILTER (WHERE pei.endpoint_ipv4 << '198.18.0.0/15') AS identities,
       (SELECT count(*) FROM brigades.brigades b WHERE b.pair_id = p.pair_id) AS brigades
FROM pairs.pairs p
LEFT JOIN pairs.pairs_endpoints_ipv4 pei ON pei.pair_id = p.pair_id
WHERE p.control_ip << '${NET}.0/24'
GROUP BY p.pair_id, p.control_ip, p.is_active
ORDER BY p.control_ip;"

echo "===== database: identity /24s already used"
psql -d vgrealm -X -q -A -F ' | ' -c "
SELECT network(set_masklen(endpoint_ipv4, 24)) AS identity_net, count(*)
FROM pairs.pairs_endpoints_ipv4
WHERE endpoint_ipv4 << '198.18.0.0/15'
GROUP BY 1 ORDER BY 1;"
