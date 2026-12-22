#!/bin/sh
# capture-for-kostya.sh -- 5 minutes of traffic on the banned 17 and, as the control, on 21 (same
# provider, alive), in one bundle Kostya can open: full packets on 17, headers (160 bytes) on 21,
# real addresses (he is cleared for them), our own analysis of both, the address map and a README.
#
# Passive: tcpdump only listens on the host's uplink, nothing is sent anywhere except the one copy
# of each file to the head node. Run as root on the head node, inside screen (~15 min):
#   sh capture-for-kostya.sh [seconds]          default 300
# Result: /home/door/kostya-<UTC stamp>.tar (owned by door) -> on the Mac:
#   scp vg-hz-head:kostya-<stamp>.tar ~/Downloads/
# The captures are removed from 17 and 21 once their copy on the head node passes `zstd -t`.
T=${1:-300}
K=/root/kvm-terraform-common/.bare-ssh-keys/id_ecdsa
S="ssh -o BatchMode=yes -i $K"
H17=94.131.0.18; N17="94.131.124.0/24,94.131.127.0/24"
H21=94.131.0.19; N21="94.131.21.0/24,94.131.22.0/24"
TS=$(date -u +%Y%m%d-%H%M); D=/home/door/kostya-$TS; SH=/tmp/pcap-shaping.sh
bpf() { echo "$1" | tr ',' '\n' | sed 's/^/net /' | paste -sd' ' | sed 's/ net / or net /g'; }
mkdir -p "$D"

echo "[i] capture ${T}s: 17 full packets, 21 headers (160 B); start $(date -u +%FT%TZ)"
echo "start $(date -u +%FT%TZ)" > "$D/capture-times.txt"
$S root@$H17 "timeout $T tcpdump -i eno1 -s 0 -nn -U -w /root/kostya-17-$TS.pcap '$(bpf $N17)' 2>&1 | tail -3" > "$D/tcpdump-17.txt" &
$S root@$H21 "timeout $T tcpdump -i eno1 -s 160 -nn -U -w /root/kostya-21-$TS.pcap '$(bpf $N21)' 2>&1 | tail -3" > "$D/tcpdump-21.txt" &
wait
echo "end   $(date -u +%FT%TZ)" >> "$D/capture-times.txt"
cat "$D/tcpdump-17.txt" "$D/tcpdump-21.txt"

if [ -f "$SH" ]; then
	echo "[i] our analysis (pcap-shaping -r) of both captures"
	$S root@$H17 "sh -s -- -net $N17 -r /root/kostya-17-$TS.pcap" < "$SH" > "$D/analysis-17.txt" 2>&1 &
	$S root@$H21 "sh -s -- -net $N21 -r /root/kostya-21-$TS.pcap" < "$SH" > "$D/analysis-21.txt" 2>&1 &
	wait
	echo "== 17"; cat "$D/analysis-17.txt"; echo "== 21"; cat "$D/analysis-21.txt"
else
	echo "[!] $SH missing: no analysis in the bundle (scp cmd/pcap-shaping.sh vg-hz-head:/tmp/)"
fi

echo "[i] compress on the hosts (zstd -T0 -10), copy, test, remove the remote files"
bad=0
for x in 17:$H17 21:$H21; do
	n=${x%%:*}; h=${x#*:}; f=kostya-$n-$TS.pcap
	$S root@$h "zstd -q -T0 -10 --rm /root/$f" || { echo "[-] zstd failed on $n"; bad=1; continue; }
	scp -q -o BatchMode=yes -i $K root@$h:/root/$f.zst "$D/" || { echo "[-] copy failed from $n, left on the host: /root/$f.zst"; bad=1; continue; }
	if zstd -q -t "$D/$f.zst"; then $S root@$h "rm -f /root/$f.zst"; echo "    $n: $(du -h "$D/$f.zst" | cut -f1) ok, removed from the host"
	else echo "[-] $f.zst on the head node is damaged; the host copy is kept"; bad=1; fi
done

echo "[i] address map"
( cd /tmp && sudo -u vgmigr psql -d vgrealm -X -A -F, -c "
SELECT CASE WHEN p.control_ip <<= '10.30.17.0/24' THEN '17' ELSE '21' END AS server,
       host(coalesce(ss.public_ipv4, b.endpoint_ipv4)) AS public_ip,
       CASE WHEN b.endpoint_ipv4 <<= '198.18.0.0/15' THEN 'V' ELSE 'X' END AS seat,
       host(b.endpoint_ipv4) AS slot_ip, b.main, coalesce(b.domain_name, '') AS domain,
       coalesce(bs.total_users_count, 0) AS users, coalesce(bs.active_users_count, 0) AS active_users,
       bs.last_seen, er.latest_verdict AS monitor_verdict
FROM brigades.brigades b
JOIN pairs.pairs p ON p.pair_id = b.pair_id
LEFT JOIN pairs.shared_seats ss ON ss.identity_ipv4 = b.endpoint_ipv4
LEFT JOIN stats.brigades_stats bs ON bs.brigade_id = b.brigade_id AND bs.instance_id IS NOT DISTINCT FROM b.instance_id
LEFT JOIN stats.endpoint_reachability_recent er ON er.endpoint_ipv4 = coalesce(ss.public_ipv4, b.endpoint_ipv4)
WHERE p.control_ip <<= '10.30.17.0/24' OR p.control_ip <<= '10.30.21.0/24'
ORDER BY 1, 2, 3;" ) > "$D/addresses.csv" || { echo "[-] address map failed"; bad=1; }
echo "    $(($(wc -l < "$D/addresses.csv") - 1)) rows"

cat > "$D/README.txt" <<EOF
Capture for Kostya, $(cat "$D/capture-times.txt" | paste -sd' ') (UTC)

kostya-17-$TS.pcap.zst   server 17 (tulyev-es-1, host 94.131.0.18), uplink eno1, FULL packets,
                         filter: $(bpf $N17)
                         banned 08.11 ~18:00 UTC: uplink 650 -> ~40 Mbit/s since then
kostya-21-$TS.pcap.zst   server 21 (tulyev-es-2, host 94.131.0.19), the control: same provider
                         (AS205248 Netassist), alive, HEADERS ONLY (snaplen 160),
                         filter: $(bpf $N21)
tcpdump-*.txt            packets captured / dropped by kernel
analysis-*.txt           our summary (pcap-shaping.sh): handshakes, bytes delivered per connection,
                         stalls, retransmissions, TTL of client SYNs vs RSTs
addresses.csv            every brigade row on 17 and 21: public ip, seat (X = own address, V = second
                         brigade behind the same public ip), main/parked, domain, users, last_seen,
                         monitor verdict
decompress: zstd -d *.zst (Wireshark >= 4.2 opens .zst directly)

How a brigade answers:
- tcp/443: nginx stream SNI router -> listed decoy names go to xray VLESS+Reality, the brigade
  domain to its nginx; per connection proxy_download_rate 768k / proxy_upload_rate 384k.
  17: unchanged: unknown SNI -> brigade nginx (TLS alert 80); Reality dest per slot, the local
  nginx on slots restarted after their certificate was issued (decoy names then get the brigade cert).
  21: since 09.11 ~16:00 UTC unknown SNI -> Reality -> www.google.com (fix F36), dest www.google.com.
- Shadowsocks on a per-brigade high tcp/udp port: outline-ss-server on 17; on 21 xray serves SS
  (one process per brigade, since 09.11).
- WireGuard on udp.
- 17 runs two brigades on many public ips (X + V seat); 21 one brigade per ip.
EOF

chown -R door:door "$D"; tar -C /home/door -cf "/home/door/kostya-$TS.tar" "kostya-$TS" && chown door:door "/home/door/kostya-$TS.tar"
echo "[i] bundle: /home/door/kostya-$TS.tar ($(du -h "/home/door/kostya-$TS.tar" | cut -f1)); on the Mac:"
echo "    scp vg-hz-head:kostya-$TS.tar ~/Downloads/"
exit $bad

