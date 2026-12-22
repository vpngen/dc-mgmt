#!/bin/sh
# pcap-shaping.sh -- is a host's public traffic dropped, frozen or shaped? Headers only, read-only.
#
# Captures T seconds of TCP/UDP headers (96 bytes per packet, no payload) to and from the brigade
# ranges on the uplink, then prints aggregates only -- no client address leaves the host:
#   handshakes  client SYNs seen / answered by us / completed by the client. Blocking by drop shows
#               as SYNs that never complete, or as no SYNs at all.
#   delivered   for connections opened during the capture: bytes the client acknowledged, bucketed.
#               The censor's "freeze" cuts a TLS stream after ~15-20 KB, so frozen connections pile
#               up in the 14-24K bucket while we keep retransmitting. Shaping shows as a steady low
#               rate: connections deliver, slowly, with few retransmissions.
#   stalled     connections where we kept sending for 5 s+ after the client's last ACK progress.
#   resets      RSTs arriving "from clients", with their TTLs next to the TTLs of the clients' own
#               SYNs: an injected reset comes from a box closer than the client, so its TTL differs.
#
# Run on the host as root (needs tcpdump), e.g. from the head node:
#   ssh root@<host> 'sh -s -- -net 94.131.124.0/24,94.131.127.0/24 -t 300' < pcap-shaping.sh
# -net takes /24s only. -i defaults to the interface of the default route. -max caps the packets
# (default 3000000, ~330 MB). The capture is deleted after the report unless -keep is given: it
# holds client addresses and is never shared raw. -r FILE reports on an existing capture (any snap
# length) and leaves it in place.
NETS=""; T=300; IF=""; MAX=3000000; KEEP=""; PCAP=""
while [ $# -gt 0 ]; do
	case "$1" in
		-net) NETS="$2"; shift 2 ;;
		-t) T="$2"; shift 2 ;;
		-i) IF="$2"; shift 2 ;;
		-max) MAX="$2"; shift 2 ;;
		-keep) KEEP=1; shift ;;
		-r) PCAP="$2"; KEEP=1; shift 2 ;;
		*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done
[ -n "$NETS" ] || { echo "-net is required, e.g. -net 94.131.124.0/24,94.131.127.0/24" >&2; exit 2; }
command -v tcpdump >/dev/null || { echo "tcpdump is not installed" >&2; exit 1; }
[ -n "$IF" ] || IF=$(ip route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')

# "94.131.124.0/24,..." -> BPF "net a or net b", "dst net ..." and the awk prefixes "94.131.124."
any=""; dst=""; pfx=""
for n in $(echo "$NETS" | tr ',' ' '); do
	case "$n" in */24) ;; *) echo "not a /24: $n" >&2; exit 2 ;; esac
	any="${any:+$any or }net $n"; dst="${dst:+$dst or }dst net $n"
	pfx="${pfx:+$pfx }${n%.*/24}."
done

if [ -z "$PCAP" ]; then
	PCAP=/root/pcap-shaping-$(hostname -s)-$(date -u +%Y%m%d-%H%M).pcap
	echo "capturing ${T}s on $IF ($NETS), headers only -> $PCAP"
	timeout "$T" tcpdump -i "$IF" -s 96 -nn -U -c "$MAX" -w "$PCAP" "(tcp or udp) and ($any)" 2>/dev/null
fi
echo "captured $(tcpdump -r "$PCAP" -nn 2>/dev/null | wc -l) packets"

tcpdump -r "$PCAP" -nn -tt 2>/dev/null | awk -v pfx="$pfx" '
function ours(ip,   i) { for (i = 1; i <= np; i++) if (index(ip, p[i]) == 1) return 1; return 0 }
function num(re,   s) { if (!match($0, re)) return -1; s = substr($0, RSTART, RLENGTH); sub(/^[a-z]+ /, "", s); return s + 0 }
BEGIN { np = split(pfx, p, " ") }
$2 != "IP" { next }
{
	ts = $1 + 0; if (!t0) t0 = ts; t1 = ts
	split($3, a, "."); sip = a[1] "." a[2] "." a[3] "." a[4]; sp = a[5]
	d = $5; sub(/:$/, "", d); split(d, b, "."); dip = b[1] "." b[2] "." b[3] "." b[4]; dp = b[5]
	if (ours(dip)) { dir = "in"; k = $3 ">" d } else if (ours(sip)) { dir = "out"; k = d ">" $3; sub(/:$/, "", k) } else next
	len = num("length [0-9]+"); if (len < 0) len = 0
	fl = ""; for (i = 6; i < NF; i++) if ($i == "Flags") { fl = $(i + 1); break }
	if (fl == "") { if (dir == "in") { ui++; uib += len } else { uo++; uob += len }; next }
	if (dir == "in") {
		ib += len
		if (fl == "[S],") { syn[k] = 1; sport[k] = dp; next }
		if (fl ~ /R/) rin++
		if (synack[k] && fl !~ /S/) est[k] = 1
		ack = num("ack [0-9]+"); if (ack > mack[k]) { mack[k] = ack; prog[k] = ts }
	} else {
		ob += len
		if (fl == "[S.],") { synack[k] = 1; next }
		if (fl ~ /R/) rout++
		if (len > 0) {
			od++; lout[k] = ts; obk[k] += len
			if (match($0, /seq [0-9]+:[0-9]+/)) {
				s = substr($0, RSTART + 4, RLENGTH - 4); split(s, q, ":")
				if (q[2] + 0 <= mend[k]) { rtx++; rk[k]++ } else mend[k] = q[2] + 0
			}
		}
	}
}
function bucket(x) { return x <= 0 ? "0" : x < 4096 ? "1-4K" : x < 14336 ? "4-14K" : x < 24576 ? "14-24K" : x < 65536 ? "24-64K" : x < 1048576 ? "64K-1M" : ">1M" }
END {
	dur = t1 - t0; if (dur <= 0) { print "no packets"; exit }
	printf "duration %.0fs  tcp in %.1f Mbit/s  out %.1f Mbit/s  udp pkts in %d out %d (%.1f/%.1f Mbit/s)\n", dur, ib * 8 / dur / 1e6, ob * 8 / dur / 1e6, ui, uo, uib * 8 / dur / 1e6, uob * 8 / dur / 1e6
	for (k in syn) {
		ns++; c = (sport[k] == 443) ? "443" : "other"
		if (!synack[k]) continue; na++
		if (!est[k]) continue; ne++; cls[c]++
		if (obk[k] <= 0) continue
		dl = mack[k] - 1; h[bucket(dl)]++; if (rk[k] >= 3) hr[bucket(dl)]++
		if (lout[k] - prog[k] >= 5) { st++; stc[c]++ }
	}
	printf "handshakes  syn %d  answered %d  completed %d (%.0f%%)\n", ns, na, ne, ns ? 100 * ne / ns : 0
	printf "  by port   443: completed %d stalled %d   other (SS): completed %d stalled %d\n", cls["443"], stc["443"], cls["other"], stc["other"]
	printf "retrans     %d of %d data packets out (%.1f%%)   rst in %d  rst out %d   stalled %d\n", rtx, od, od ? 100 * rtx / od : 0, rin, rout, st
	split("0 1-4K 4-14K 14-24K 24-64K 64K-1M >1M", o, " ")
	printf "delivered   "; for (i = 1; i <= 7; i++) printf "%s=%d ", o[i], h[o[i]]; print ""
	printf "  rtx>=3    "; for (i = 1; i <= 7; i++) printf "%s=%d ", o[i], hr[o[i]]; print ""
}'

ttl () { tcpdump -r "$PCAP" -nn -v "$1" 2>/dev/null | grep -o 'ttl [0-9]*' | awk '{print $2}' | sort | uniq -c | sort -rn | head -5 | awk '{printf "%s x ttl %s   ", $1, $2} END {print ""}'; }
printf 'ttl of client SYNs   '; ttl "tcp[tcpflags] == tcp-syn and ($dst)"
printf 'ttl of RSTs to us    '; ttl "tcp[tcpflags] & tcp-rst != 0 and ($dst)"

if [ -n "$KEEP" ]; then echo "kept $PCAP (client addresses inside: do not share raw)"; else rm -f "$PCAP"; fi
