#!/bin/sh
# vip-outside-scan.sh -- which VIP brigades (brigade.json vip=1) live OUTSIDE the VIP servers, and how much room
# server 5 has for them. Read-only.
#
# Why (18.12): VIP brigades also sit on ordinary pairs (66/70 had 10 behind vg-ru-2); Yusup wants them on server 5.
# VIP servers = 10.30.5, 10.30.69, 10.30.67 pairs .36-.66. Everything else is scanned: one ssh per control node that
# holds a main brigade (6 at a time), reading the vip flag of every brigade.json; a flag counts only when that control
# is the brigade's MAIN control (parked copies elsewhere are ignored).
#
# Run as root on the head node, inside screen (~5-10 min):  sh vip-outside-scan.sh
# Output in $OUT (/root/vip-outside/<MMDD-HHMM>):
#   vip-outside.list   vip-batch-move.sh list format "<server> <address> <domain> <active users>", most active first
#   unreachable.txt    control nodes that did not answer (dead servers: those brigades need a restore, not a move)
# Network: internal only (10.30.x control nodes, one ssh each), plus one ssh to the server 5 host (192.168.0.7).
set -u
OUT=${OUT:-/root/vip-outside/$(date -u +%m%d-%H%M)}; mkdir -p "${OUT}"
KEY=${KEY:-/home/vgadmin/.ssh/id_ecdsa.preprod}
W=$(mktemp -d); trap 'rm -rf "${W}"' EXIT
q() { ( cd /tmp && sudo -u vgmigr psql -d vgrealm -X -At -F' ' -c "$1" < /dev/null ); }
VIPNETS="(p.control_ip << '10.30.5.0/24' OR p.control_ip << '10.30.69.0/24' OR p.control_ip BETWEEN '10.30.67.36' AND '10.30.67.66')"

# domain address control server active_users
q "SELECT b.domain_name, host(coalesce(ss.public_ipv4, b.endpoint_ipv4)), host(p.control_ip), split_part(host(p.control_ip), '.', 3), coalesce(bs.active_users_count, 0)
   FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id
   LEFT JOIN pairs.shared_seats ss ON ss.identity_ipv4 = b.endpoint_ipv4
   LEFT JOIN stats.brigades_stats bs ON bs.brigade_id = b.brigade_id AND bs.instance_id IS NOT DISTINCT FROM b.instance_id
   WHERE b.main AND b.domain_name IS NOT NULL AND NOT ${VIPNETS}" > "${W}/mains"
awk '{print $3}' "${W}/mains" | sort -u -V > "${W}/ctrls"
echo "$(date -u +%T) $(wc -l < "${W}/mains") mains outside the VIP servers on $(wc -l < "${W}/ctrls") control nodes; scanning"

cat > "${W}/remote.sh" <<'EOR'
for f in /home/*/brigade.json; do jq -r 'select(.vip == 1 or .vip == true) | .endpoint_domain // "?"' "$f" 2>/dev/null; done
echo __ok
EOR
export KEY W
cat > "${W}/one.sh" <<'EOS'
#!/bin/sh
c=$1
timeout 60 ssh -i "$KEY" -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new "ubuntu@$c" 'sudo sh -s' < "$W/remote.sh" 2>/dev/null | sed "s/^/$c /" > "$W/c.$c"
grep -q ' __ok$' "$W/c.$c" || echo "$c" > "$W/u.$c"
EOS
chmod +x "${W}/one.sh"
xargs -P 6 -n 1 "${W}/one.sh" < "${W}/ctrls"
cat "${W}"/c.* 2>/dev/null | grep -v ' __ok$' > "${W}/vipflags"
cat "${W}"/u.* 2>/dev/null | sort -V > "${OUT}/unreachable.txt"

# VIP mains outside: flag found on the brigade's own main control
awk 'NR == FNR {v[$1 " " $2] = 1; next} (($3 " " $1) in v) {print $4, $2, $1, $5}' "${W}/vipflags" "${W}/mains" | sort -k4,4nr > "${OUT}/vip-outside.list"
echo "$(date -u +%T) done: control nodes answered $(($(wc -l < "${W}/ctrls") - $(wc -l < "${OUT}/unreachable.txt"))) of $(wc -l < "${W}/ctrls")"
echo "== unreachable control nodes per server (brigades there cannot be migrated): $(awk -F. '{print $3}' "${OUT}/unreachable.txt" | sort -n | uniq -c | awk '{printf "%s:%s ", $2, $1}')"
echo "== VIP brigades outside the VIP servers: $(wc -l < "${OUT}/vip-outside.list"), active users $(awk '{s += $4} END {print s + 0}' "${OUT}/vip-outside.list")"
awk '{n[$1]++; u[$1] += $4} END {for (s in n) printf "   server %-3s %4d brigades, %5d active users\n", s, n[s], u[s]}' "${OUT}/vip-outside.list" | sort -k2 -n
echo "== top 15:"; head -n 15 "${OUT}/vip-outside.list" | sed 's/^/   /'

echo "== server 5 room: mains now, free addresses on ACTIVE pairs per target /24 (vip-batch-move ranges)"
q "WITH pp AS (SELECT p.is_active,
          CASE WHEN p.control_ip BETWEEN '10.30.5.4' AND '10.30.5.32' THEN '172.121.4' WHEN p.control_ip BETWEEN '10.30.5.36' AND '10.30.5.66' THEN '104.252.230' ELSE 'pair-34' END AS net,
          (SELECT count(*) FROM pairs.pairs_endpoints_ipv4 e WHERE e.pair_id = p.pair_id) AS addrs,
          (SELECT count(*) FROM brigades.brigades b WHERE b.pair_id = p.pair_id) AS rows_,
          (SELECT count(*) FROM brigades.brigades b WHERE b.pair_id = p.pair_id AND b.main) AS mains
        FROM pairs.pairs p WHERE p.control_ip << '10.30.5.0/24')
   SELECT net, count(*) FILTER (WHERE is_active) AS active_pairs, sum(mains) AS mains, sum(rows_) AS all_copies,
          coalesce(sum(addrs - rows_) FILTER (WHERE is_active), 0) AS free_on_active
   FROM pp GROUP BY net ORDER BY net" | sed 's/^/   /'
set -- $(ssh -n -o BatchMode=yes -o ConnectTimeout=8 -i /root/kvm-terraform-common/.bare-ssh-keys/id_ecdsa root@192.168.0.7 'free -g | awk "/^Mem:/ {print \$2, \$7}"; sed -n "1s/.*avg10=\([0-9.]*\).*/\1/p" /proc/pressure/memory' 2>/dev/null)
echo "== server 5 host: memory total ${1:-?} GiB, available ${2:-?} GiB, pressure avg10 ${3:-?} (rule of thumb ~0.2 GiB per brigade)"
echo "files: ${OUT}/vip-outside.list ${OUT}/unreachable.txt"
