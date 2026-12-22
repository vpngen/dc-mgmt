#!/bin/sh
# check-pending-20261213.sh -- one read-only status pass over everything left open on 11.12 (Discours restore,
# Swify memory, sql.soloramtin.cyou, server 5 memory, RU entry demuxer, via-entry comparison, vpn.works certs,
# blocking, RU-services block, the 6 VIP tickets that need a new brigadier key). Changes nothing.
# Run as root on the head node:  sh check-pending-20261213.sh 2>&1 | tee /root/pending-20261213.txt
K=/root/kvm-terraform-common/.bare-ssh-keys/id_ecdsa; P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8"
H="ssh -i $K -o BatchMode=yes -o ConnectTimeout=30"
say() { echo; echo "=== $*"; }

say "1. Discours restore (46) and the rotation pause"
L=/root/discours-20261211/restore.log
echo "restored $(grep -c ' -> ' $L) of 46, STOP lines $(grep -c STOP $L), cert=none $(grep -c 'cert=none' $L), only_old>0 $(grep -c 'only_old=[1-9]' $L), screen: $(screen -ls | grep -c discours-y)"
grep STOP $L | cut -c1-200; tail -n 1 $L | cut -c1-120
echo "migr-rotate STOP file: $(ls -l --time-style=+%d.%m_%H:%M /home/vgmigr/migr-logs/STOP 2>/dev/null | awk '{print $6}' || echo absent), rotate service: $(systemctl is-active vg-dc-migr-rotate.service)"

say "2. Discours domains now (domains-status)"
sh /root/domains-status.sh /tmp/discours-domains-20261211.txt /root/discours-20261213 2>/dev/null | sed -n '/== by status:/,/== by status and/p' | grep -v '== by status and'

say "3. Swify: xray with the memory ceiling, host memory"
$H root@10.30.6.1 'sh -s' <<'EOS'
for c in $(incus list -c n --format csv | grep -- '-ep-'); do
  incus exec $c -- sh -c 'for u in $(systemctl list-units --plain --no-legend --state=active "xray-ns@*" | cut -d" " -f1); do CG=$(systemctl show -p ControlGroup --value $u); echo "$u $(systemctl show -p MemoryMax --value $u) $(( $(cat /sys/fs/cgroup$CG/memory.current) / 1048576 )) $(grep -o "oom_kill [0-9]*" /sys/fs/cgroup$CG/memory.events | cut -d" " -f2)"; done'
done | awk '{n++; if ($2 == 1677721600) c++; m += $3; if ($3 > mx) mx = $3; k += $4} END {printf "xray %d, with ceiling %d, total %d MB, biggest %d MB, oom_kills %d\n", n, c, m, mx, k}'
echo "host: $(free -g | awk '/^Mem:/ {print $7 " GB available of " $2}'), zram $(zramctl --noheadings -o DATA /dev/zram0)"
EOS

say "4. sql.soloramtin.cyou (server 5, ep-18 wg3)"
[ -f /root/fix-soloramtin.log ] && tail -n 6 /root/fix-soloramtin.log | cut -c1-200 || echo "fix NOT run yet (/root/fix-soloramtin.log absent)"
$H root@10.30.5.1 "incus exec incus-ep-18 -- sh -c 'C=/opt/xray-wg3/config.json; echo config \$(stat -c %s \$C) bytes, xray \$(systemctl is-active xray-ns@wg3) since \$(systemctl show -p ActiveEnterTimestamp --value xray-ns@wg3 | cut -c5-20), last login \$(sort -k2 /opt/xray-wg3/authdb.log | tail -n 1 | cut -d\" \" -f2)'"

say "5. Server 5 memory and the 7 capped xray"
$H root@10.30.5.1 'sh -s' <<'EOS'
echo "load $(cut -d' ' -f1-3 /proc/loadavg), $(grep MemAvailable /proc/meminfo | tr -s ' '), swap used $(free -g | awk '/^Swap:/ {print $3}') GB"
for f in $(ls -d /var/lib/incus/containers/*/rootfs/etc/systemd/system/*.service.d/70-memory.conf 2>/dev/null); do
  CT=$(echo $f | cut -d/ -f6); U=$(basename $(dirname $f) .d)
  incus exec $CT -- sh -c "CG=\$(systemctl show -p ControlGroup --value $U); echo \"$CT $U restarts \$(systemctl show -p NRestarts --value $U) mem \$((\$(cat /sys/fs/cgroup\$CG/memory.current) / 1048576)) MB \$(grep -E 'high|oom_kill' /sys/fs/cgroup\$CG/memory.events | tr '\n' ' ')\""
done
echo "top xray now (MB RSS+swap): $(for p in $(pgrep -x xray); do awk '/^(VmRSS|VmSwap):/ {s += $2} END {print int(s / 1024)}' /proc/$p/status; done | sort -rn | head -5 | tr '\n' ' ')"
EOS

say "6. RU entry demuxer, last 3 windows"
nc -z -w 3 5.39.184.92 22222; $H root@5.39.184.92 'journalctl -u reality-demux --no-pager -q --since "-20 min" | grep matched | tail -n 3' | awk '{s = $0; sub(/; fallback.*/, "", s); sub(/.*matched:/, "", s); k = split(s, a, " "); c = 0; br = 0; for (i = 1; i <= k; i++) {split(a[i], kv, "="); if (kv[1] !~ /\/(web|http)$/) {br++; c += kv[2]}}; printf "%s brigades %d, VLESS matched %d, %s\n", $3, br, c, substr($0, index($0, "fallback"), 60)}'

say "7. via entry vs direct (tcp-compare, server 5, 11.12)"
T=/home/vgadmin/tcp-compare-v5-1211.tsv
[ -s $T ] && awk -F'\t' 'NR > 1 && $4 > 0 {k = $2 "\t" $3; n[k] += $4; r[k] += $4 * $7; t[k] += $4 * $6} END {for (k in n) printf "%s\t%d conns\t%.0f kbit/s\tretrans %.1f%%\n", k, n[k], r[k] / n[k], t[k] / n[k]}' $T | sort || echo "no data in $T"

say "8. vpn.works keydesk certificate (fleet check of 11.12)"
tail -n 3 /home/vgadmin/cert-chk-1211.log 2>/dev/null; echo "nodes still on bld-7: $(grep -c 'bld-7' /home/vgadmin/cert-chk-1211/vpn-works-cert.last.tsv 2>/dev/null)"

say "9. Blocking now (live monitor snapshot), servers 3 5 21 51 66 67 68 69 70"
sh /root/blocking-today.sh 7 2>/dev/null | awk '/=== NOW per server/ {f = 1} /=== DAILY/ {f = 0} f && ($1 ~ /^(server|3|5|21|51|66|67|68|69|70)$/ || /---/)'

say "10. RU-services block counters"
for h in 10.30.5.1 10.30.67.1 10.30.69.1; do echo "$h: $($H root@$h 'systemctl is-active vg-rublock; nft list counter inet vg_rublock ru_v4 2>/dev/null | grep -o "packets [0-9]*"' | tr '\n' ' ')"; done

say "11. The 6 VIP tickets that need a new brigadier key"
for x in VG-2933:m.builttaniaa.top VG-2934:media.briskxing.page VG-2954:newsletter.runtyyadira.name VG-3002:relay.sootypelao.click VG-3011:secure.scrubgencay.cyou VG-3046:chat.damnsanket.link; do
  t=${x%%:*}; d=${x#*:}
  set -- $(sudo -u vgmigr psql -d vgrealm -X -At -F' ' -c "SELECT b.brigade_id, host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.domain_name = '$d' AND b.main" < /dev/null)
  b32=$(python3 -I -c "import base64,uuid,sys;print(base64.b32encode(uuid.UUID(sys.argv[1]).bytes).decode().rstrip('='))" $1)
  n=$(ssh $P ubuntu@$2 "sudo jq -r '.users[] | select(.is_brigadier == true) | .name' /home/$b32/brigade.json" < /dev/null 2>/dev/null | head -n 1)
  printf '%s  %s  %s  server %s  brigadier: %s\n' "$t" "$1" "$d" "$(echo $2 | cut -d. -f3)" "${n:--}"
done
