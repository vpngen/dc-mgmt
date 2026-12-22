# entry-vs-direct.sh -- does the RU entry remove the slow-down? Per server, compare the brigades behind an entry with the
# brigades that go direct: traffic per active user, measured at the same minute on the same host. Read-only.
#
# Why (21.12): server 21 (Tulyev) is throttled; 243 of its 381 mains sit behind vg-ru-2 and Zabbix shows the host's
# traffic tripled once vg-ru-2 got room (18-19.12). Before putting the other 138 (and 68, others) behind the entry we
# want the number: kbit/s per active user, entry vs direct, plus a clean server (66) as the "not throttled" reference.
#
# Per endpoint of the listed servers (one ssh, 4 in parallel): every slot's interface byte counters in its namespace
# (all interfaces except lo) read twice, WAIT seconds apart, and the established TCP connections at the end, split into
# those from our entries / demuxer (171.22.136.0/24, 45.9.16.0/24, 5.39.184.92) and the rest.
# On the head node: slot address -> main brigade -> relay line (vg-ru-2 = 171.22.136.x, UFO = 45.9.16.x, else direct)
# and stats active users. Result per server and path: brigades, active users, Mbit/s, kbit/s per active user.
# Run it at the evening peak (18-22 MSK): a morning sample mostly measures how few people are online.
#
# Run as root on the head node, inside screen (~2-3 min):  SRV="21 68 66" sh entry-vs-direct.sh
# Output: $OUT/slots.tsv (one line per slot) + summary on stdout. OUT=/root/ru-portmap/evd/<MMDD-HHMM>.
# Network: one ssh per endpoint (internal 10.30.x), 4 at a time, one ssh to the DNS server (internal). Nothing is sent to
# any brigade address or outside.
set -u
SRV=${SRV:-"21 68 66"}; WAIT=${WAIT:-60}
OUT=${OUT:-/root/ru-portmap/evd/$(date -u +%m%d-%H%M)}; mkdir -p "$OUT"
KEY=${KEY:-/home/vgadmin/.ssh/id_ecdsa.preprod}
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
q() { ( cd /tmp && sudo -u vgmigr psql -d vgrealm -X -At -F"$(printf '\t')" -c "$1" < /dev/null ); }
cond=""; for s in $SRV; do cond="${cond:+$cond OR }p.control_ip << '10.30.$s.0/24'"; done
q "SELECT DISTINCT host(p.control_ip) FROM pairs.pairs p JOIN brigades.brigades b ON b.pair_id = p.pair_id AND b.main WHERE $cond" \
  | awk -F. '{printf "%s.%s.%s.%d\n", $1, $2, $3, $4 + 1}' | sort -u -V > "$W/eps"
# address domain server active_users
q "SELECT host(coalesce(ss.public_ipv4, b.endpoint_ipv4)), b.domain_name, split_part(host(p.control_ip), '.', 3), coalesce(bs.active_users_count, 0)
   FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id
   LEFT JOIN pairs.shared_seats ss ON ss.identity_ipv4 = b.endpoint_ipv4
   LEFT JOIN stats.brigades_stats bs ON bs.brigade_id = b.brigade_id AND bs.instance_id IS NOT DISTINCT FROM b.instance_id
   WHERE b.main AND b.domain_name IS NOT NULL AND ($cond)" > "$W/mains"
sudo -u vgvpnapi -H ssh -n -o BatchMode=yes -o ConnectTimeout=10 domain-generate@192.168.255.250 'cat domain-generate-relay-virt-bm-hz-01.csv' | tr -d '\r' > "$W/relay"
[ -s "$W/relay" ] || { echo "[-] could not read the relay file" >&2; exit 1; }
echo "$(date -u +%T) $(wc -l < "$W/eps") endpoints on servers $SRV, $(wc -l < "$W/mains") mains, relay lines $(wc -l < "$W/relay"); sampling ${WAIT} s"

cat > "$W/remote.sh" <<'EOR'
WAIT=$1
rd() { ip netns exec "ns$1" awk 'NR > 2 {sub(/:/, " "); if ($1 == "lo") next; r += $2; t += $10} END {printf "%.0f", r + t}' /proc/net/dev 2>/dev/null; }
for f in /etc/wg-quick-ns.env.wg*; do
  [ -f "$f" ] || continue; n=${f##*.}
  a=$(sed -n 's/^PUBLIC_IP=//p' "$f" | cut -d/ -f1); [ -n "$a" ] || a=$(sed -n 's/^EXT_IP=//p' "$f" | cut -d/ -f1)
  [ -n "$a" ] && echo "$n $a $(rd "$n")"
done > /tmp/evd.0
sleep "$WAIT"
while read -r n a b0; do
  b1=$(rd "$n")
  c=$(ip netns exec "ns$n" ss -tnH state established 2>/dev/null | awk '{p = $NF; sub(/:[0-9]+$/, "", p); gsub(/[][]/, "", p); sub(/^::ffff:/, "", p)
    if (p ~ /^(127\.|10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.)/) next
    if (p ~ /^(171\.22\.136\.|45\.9\.16\.|5\.39\.184\.92$)/) en++; else d++} END {printf "%d %d", en, d}')
  echo "$n $a $((b1 - b0)) $c"
done < /tmp/evd.0
rm -f /tmp/evd.0
EOR
export KEY W WAIT
cat > "$W/one.sh" <<'EOS'
ep=$1
timeout $((WAIT + 120)) ssh -i "$KEY" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "ubuntu@$ep" \
  "sudo sh -s -- $WAIT" < "$W/remote.sh" 2>/dev/null | sed "s/^/$ep /" > "$W/ep.$ep"
[ -s "$W/ep.$ep" ] || echo "$ep" >> "$W/unreachable"
EOS

xargs -P "${PAR:-16}" -n 1 sh "$W/one.sh" < "$W/eps"

# slots.tsv: endpoint slot address bytes conns_entry conns_direct domain server active path
printf 'endpoint\tslot\taddress\tbytes\tconns_entry\tconns_direct\tdomain\tserver\tactive\tpath\n' > "$OUT/slots.tsv"
cat "$W"/ep.* 2>/dev/null | awk -v OFS='\t' -F' ' '
  FILENAME == ARGV[1] {split($0, r, ";"); rel[r[1]] = r[2]; next}
  FILENAME == ARGV[2] {split($0, m, "\t"); dom[m[1]] = m[2]; srv[m[1]] = m[3]; act[m[1]] = m[4]; next}
  ($3 in dom) {d = dom[$3]; p = "direct"; if (d in rel) {p = (rel[d] ~ /^171\.22\.136\./) ? "vg-ru-2" : ((rel[d] ~ /^45\.9\.16\./) ? "ufo" : "relay-other")}
    print $1, $2, $3, $4, $5, $6, d, srv[$3], act[$3], p}' "$W/relay" "$W/mains" - >> "$OUT/slots.tsv"
echo "$(date -u +%T) done: $(($(wc -l < "$OUT/slots.tsv") - 1)) main slots measured; unreachable endpoints: $(cat "$W/unreachable" 2>/dev/null | tr '\n' ' ')"
echo "== server path       brigades  active  Mbit/s  kbit/s per active  conns entry/direct"
awk -F'\t' -v w="$WAIT" 'NR > 1 {k = $8 " " $10; n[k]++; a[k] += $9; b[k] += $4; ce[k] += $5; cd[k] += $6}
  END {for (k in n) {split(k, x, " "); m = b[k] * 8 / w / 1e6; printf "   %-6s %-10s %6d %7d %7.1f %10.1f %12d / %d\n", x[1], x[2], n[k], a[k], m, a[k] ? m * 1000 / a[k] : 0, ce[k], cd[k]}}' "$OUT/slots.tsv" | sort
echo "files: $OUT/slots.tsv"
