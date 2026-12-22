# rublock-rollout.sh -- put vg-rublock (host-rublock.sh + ru-nets.txt) on one server's host, test it from a live slot,
# and turn it off again at once if ordinary sites stop working. One server per run.
#
# Why (15.12): Yusup decided the RU-services block goes on EVERY live server, VIP and ordinary (it was on 5, 7, 67, 69).
# Kit = the head node copy /root/host-rublock (host-rublock.sh acf7fb449173 + ru-nets.txt 6c5e780f6033), the same that
# runs on 69/67 (KVM) and 5/server07 (incus); the table hooks the host's forward path on bridge br99.
#
# Run as root on the head node:
#   sh rublock-rollout.sh <server>        preflight: host reachable, unit state, bridge, kit copied, `check` of the list
#   sh rublock-rollout.sh <server> -y     preflight + install + slot test (+ auto off when example.com fails)
# <server> = third octet of the control network (6 = 10.30.6.x, host 10.30.6.1).
# Slot test: one main brigade of the server with verdict ok; names resolved on the head node, then from the slot's
# namespace `curl --resolve` (endpoint containers have no DNS of their own): example.com must answer, vk.com and
# www.gosuslugi.ru must be refused (000). A server where the unit is already active is left alone.
# Network: ssh to the host 10.30.N.1 and to one endpoint 10.30.N.x (internal); from that slot 3 HTTPS requests
# (example.com, vk.com, www.gosuslugi.ru).
set -u
S=${1:?server number}; Y=${2:-}
H=10.30.$S.1; SRC=/root/host-rublock; R=/root/vg-rublock-src
HS="-i /root/kvm-terraform-common/.bare-ssh-keys/id_ecdsa -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
[ -s $SRC/host-rublock.sh ] && [ -s $SRC/ru-nets.txt ] || { echo "STOP: no kit in $SRC"; exit 1; }
echo "kit: host-rublock.sh $(sha256sum $SRC/host-rublock.sh | cut -c1-12), ru-nets.txt $(sha256sum $SRC/ru-nets.txt | cut -c1-12)"
ST=$(ssh -n $HS root@$H 'echo "unit=$(systemctl is-active vg-rublock 2>/dev/null || true) br99=$(ip -br link show br99 2>/dev/null | wc -l) nft=$(command -v nft | wc -l) host=$(hostname)"' 2>&1) || { echo "STOP: host $H unreachable: $ST"; exit 1; }
echo "host $H: $ST"
case "$ST" in *unit=active*) echo "already active - nothing to do"; exit 0 ;; esac
case "$ST" in *br99=1*) ;; *) echo "STOP: no bridge br99 on $H - this host is built differently, look by hand"; exit 1 ;; esac
ssh $HS root@$H "mkdir -p $R && cat > $R/host-rublock.sh" < $SRC/host-rublock.sh && ssh $HS root@$H "cat > $R/ru-nets.txt" < $SRC/ru-nets.txt || { echo "STOP: copy failed"; exit 1; }
echo "copied: $(ssh -n $HS root@$H "sha256sum $R/host-rublock.sh $R/ru-nets.txt | cut -c1-12 | tr '\n' ' '")"
C=$(ssh -n $HS root@$H "sh $R/host-rublock.sh check $R/ru-nets.txt" 2>&1); RC=$?
echo "$C" | grep -c '^\[ok\]' | sed 's/^/check: own addresses ok /'; echo "$C" | grep -v '^\[ok\]' | head -n 5
[ "$RC" = 0 ] || { echo "STOP: check failed (an own address is in the list?)"; exit 1; }
[ "$Y" = -y ] || { echo "preflight ok - run again with -y to install"; exit 0; }
ssh -n $HS root@$H "sh $R/host-rublock.sh install $R/ru-nets.txt" 2>&1 | tail -n 2
set -- $(sudo -u vgmigr psql -d vgrealm -X -At -F' ' -c "SELECT host(b.endpoint_ipv4), host(p.control_ip + 1) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id JOIN stats.endpoint_reachability_recent r ON r.endpoint_ipv4 = b.endpoint_ipv4 WHERE b.main AND r.latest_verdict = 'ok' AND p.control_ip <<= '10.30.$S.0/24' ORDER BY random() LIMIT 1" < /dev/null)
if [ "$#" -ne 2 ]; then echo "no ok brigade to test from - left ON, test by hand"; ssh -n $HS root@$H "sh $R/host-rublock.sh status"; exit 0; fi
A=$1; EP=$2
EX=$(getent ahostsv4 example.com | awk 'NR == 1 {print $1}'); VK=$(getent ahostsv4 vk.com | awk 'NR == 1 {print $1}'); GS=$(getent ahostsv4 www.gosuslugi.ru | awk 'NR == 1 {print $1}')
T=$(ssh -n $P ubuntu@$EP "N=\$(grep -lwF $A /etc/wg-quick-ns.env.wg* | sed 's/.*\.//' | head -n 1); for x in example.com:$EX vk.com:$VK www.gosuslugi.ru:$GS; do h=\${x%%:*}; i=\${x#*:}; printf '%s=%s ' \$h \$(sudo ip netns exec ns\$N curl -s -m 5 -o /dev/null -w '%{http_code}' --resolve \$h:443:\$i https://\$h/ 2>/dev/null); done" 2>&1)
echo "slot test via $A on $EP: $T"
case "$T" in
*"example.com=000"*|"") echo "STOP: example.com does not answer from the slot - turning the block OFF"; ssh -n $HS root@$H "sh $R/host-rublock.sh off"; exit 1 ;;
*"vk.com=000"*) echo "[ok] example answers, vk refused" ;;
*) echo "WARN: vk.com was not refused - the block is ON but check by hand (status below)" ;;
esac
ssh -n $HS root@$H "sh $R/host-rublock.sh status"
