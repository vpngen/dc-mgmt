# ss-listen-sweep.sh -- find and cure xray-only slots whose xray runs but whose Shadowsocks port is not listening.
# Run it with sh. The file carries no exclamation mark at all, so it can be pasted into bash as a heredoc.
# Seen 15.12 on 14 VIP brigades of server 5: xray restarted during the out-of-memory night of 12.12 (06:44-06:49 UTC),
# came back "active" without the SS inbound (`slot-xray-only status` shows `listen=` empty), and for half of them
# without VLESS too. Nothing flags it: the unit is active, the monitor probes 443. A plain `systemctl restart
# xray-ns@wgN` brings the listener back (proven on relay.sootypelao.click, 10.30.5.17 wg2).
#
# Run as root on the head node:
#   sh ss-listen-sweep.sh -n "10.30.5.0/24 10.30.69.0/24"   check only, every endpoint of these control networks,
#                                                            one after another; writes $OUT/hits.txt
#   sh ss-listen-sweep.sh -y $OUT/hits.txt                  restart xray on every RESTART and STALE line, one after another
# Check verdicts (only xray-only slots with a brigade port are judged; empty slots are skipped):
#   RESTART   xray active, config one JSON document, SS port not listening  -> cured by -y
#   REPLAY    config not one JSON document                                  -> cmd/fix-empty-xray-slot.sh, not here
#   XRAYDOWN  xray unit not active                                          -> look by hand (journal), not here
#   CLASSIC   classic slot (Outline) with nothing on the SS port            -> look by hand, not here
#   STALE     the RUNNING xray does not hold the users of config.json (VLESS: email+id, SS: email; compared as hashes of
#             the sorted lists via `xray api inbounduser`), or has no vless_tls handler at all -> cured by -y (restart).
#             15.12 VG-2958: brigadier re-created after the OOM night, file right, running xray old -> his VLESS 0 B and
#             https://vpn.works/ over SS redirected to the long name. Checked on every slot, also where the host has
#             no slot-xray-only (classic servers 69/67).
# -y stops when a restart changes the Reality dest to anything but www.google.com:443 (the slot-sni-default hook resets
# branch-A dest 100.124.255.255 to it on every start; anything else may break keys: see the dest symlink rule) or when 3 restarts in a
# row do not bring the listener back. Network: one ssh per endpoint, internal 10.30.x only.
set -u
MODE=${1:?-n "nets" or -y hits.txt}; ARG=${2:?second argument}
P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
OUT=${OUT:-/root/ss-sweep/$(date -u +%m%d-%H%M)}

if [ "$MODE" = -n ]; then
	mkdir -p "$OUT"; : > "$OUT/raw.txt"; : > "$OUT/hits.txt"
	cat > "$OUT/probe.sh" <<'PROBE'
T=0; command -v slot-xray-only >/dev/null 2>&1 && T=1
for E in /etc/wg-quick-ns.env.wg*; do
	[ -e "$E" ] || continue
	n=${E##*.}; C=/opt/xray-$n/config.json
	a=$(grep -E '^(BRIGADE_IP|EXT_IP|PUBLIC_IP)=' "$E" | head -n 1 | cut -d= -f2)
	if [ "$T" = 1 ]; then
		st=$(slot-xray-only status "$n" 2>/dev/null | head -n 1)
		m=$(echo "$st" | grep -oE 'mode=[a-z-]+' | cut -d= -f2); x=$(echo "$st" | grep -oE 'xray=[a-z]+' | cut -d= -f2)
		p=$(echo "$st" | grep -oE 'port=[^ ]+' | cut -d= -f2); l=$(echo "$st" | sed 's/.*listen=//' | wc -w)
	else
		m=notool; x=$(systemctl is-active "xray-ns@$n" 2>/dev/null); p=$(sed -n 's/^OUTLINE_SS_PORT=//p' "$E" | head -n 1); l=-1
	fi
	d=$(jq -s length "$C" 2>/dev/null || echo 0)
	s=-
	if [ "$x" = active ] && [ "$d" = 1 ]; then
		A=$(jq -r '[.inbounds[] | select(.tag == "api") | "\(.listen // "127.0.0.1"):\(.port)"][0] // empty' "$C")
		if [ -n "$A" ]; then
			s=ok
			fv=$(jq -r '.inbounds[] | select(.tag == "vless_tls") | .settings.clients[] | "\(.email) \(.id)"' "$C" | sort | md5sum | cut -c1-12)
			av=$(ip netns exec "ns$n" /usr/sbin/xray api inbounduser -s "$A" -tag vless_tls 2>/dev/null | jq -r '.users[]? | "\(.email) \(.account.id)"' 2>/dev/null | sort | md5sum | cut -c1-12)
			[ "$fv" = "$av" ] || s=STALE
			if [ "$m" = xray-only ]; then
				fs=$(jq -r '.inbounds[] | select(.tag == "shadowsocks_aead") | .settings.clients[] | .email' "$C" | sort | md5sum | cut -c1-12)
				as=$(ip netns exec "ns$n" /usr/sbin/xray api inbounduser -s "$A" -tag shadowsocks_aead 2>/dev/null | jq -r '.users[]? | .email' 2>/dev/null | sort | md5sum | cut -c1-12)
				[ "$fs" = "$as" ] || s=STALE
			fi
		fi
	fi
	echo "SLOT $n ${a:--} ${m:--} ${x:--} ${p:--} $l $d $s"
done
echo "DONE"
PROBE
	for NET in $ARG; do
		sudo -u vgmigr psql -d vgrealm -X -At -c "SELECT host(control_ip + 1) FROM pairs.pairs WHERE control_ip <<= '$NET' ORDER BY control_ip" < /dev/null
	done > "$OUT/eps.txt"
	echo "$(wc -l < "$OUT/eps.txt") endpoints; output in $OUT"
	while read -r EP; do
		R=$(ssh $P "ubuntu@$EP" "sudo sh -s" < "$OUT/probe.sh" 2>/dev/null)
		echo "$R" | grep -q '^DONE' || { echo "UNREACHABLE $EP" | tee -a "$OUT/raw.txt"; continue; }
		echo "$R" | grep '^SLOT ' | sed "s/^SLOT /$EP /" >> "$OUT/raw.txt"
		printf '.'
	done < "$OUT/eps.txt"
	echo
	# raw: ep slot addr mode xray port listeners docs stale
	awk '$1 == "UNREACHABLE" {next} $6 == "-" {next}
	     $4 == "xray-only" && $8 == 1 && $5 == "active" && $7 == 0 {print "RESTART", $1, $2, $3; next}
	     $4 == "xray-only" && $8 == 1 && $5 == "active" && $9 == "STALE" {print "STALE", $1, $2, $3; next}
	     $4 == "xray-only" && $8 == 1 && $5 == "active" {next}
	     $4 == "xray-only" && $8 == 1 {print "XRAYDOWN", $1, $2, $3; next}
	     $4 == "xray-only" {print "REPLAY", $1, $2, $3; next}
	     $4 == "classic" && $7 == 0 {print "CLASSIC", $1, $2, $3; next}
	     $9 == "STALE" {print "STALE", $1, $2, $3}' "$OUT/raw.txt" > "$OUT/hits0.txt"
	A=$(awk '{printf "%s%c%s%c", (NR > 1 ? "," : ""), 39, $4, 39}' "$OUT/hits0.txt")
	[ -n "$A" ] && sudo -u vgmigr psql -d vgrealm -X -At -F' ' -c "SELECT host(endpoint_ipv4), domain_name, CASE WHEN main THEN 'main' ELSE 'parked' END FROM brigades.brigades WHERE host(endpoint_ipv4) IN ($A)" < /dev/null > "$OUT/names.txt"
	awk 'NR == FNR {d[$1] = $2 " " $3; next} {print $0, (($4 in d) ? d[$4] : "- -")}' "$OUT/names.txt" "$OUT/hits0.txt" 2>/dev/null > "$OUT/hits.txt"
	echo "slots judged: $(awk '$1 == "UNREACHABLE" || $6 == "-" {next} {k++} END {print k + 0}' "$OUT/raw.txt"), unreachable endpoints: $(grep -c '^UNREACHABLE' "$OUT/raw.txt"), slots on hosts without slot-xray-only (STALE check only): $(awk '$6 == "-" {next} $4 == "notool"' "$OUT/raw.txt" | wc -l)"
	for V in RESTART STALE REPLAY XRAYDOWN CLASSIC; do echo "$V: $(grep -c "^$V " "$OUT/hits.txt")"; done
	echo "--- hits (verdict endpoint slot address domain main/parked)"; cat "$OUT/hits.txt"
	exit 0
fi

[ "$MODE" = -y ] || { echo "-n or -y"; exit 1; }
[ -s "$ARG" ] || { echo "$ARG empty or missing"; exit 1; }
bad=0
grep -E '^(RESTART|STALE) ' "$ARG" | while read -r V EP N A DOM MAIN; do
	R=$(ssh $P "ubuntu@$EP" "sudo sh -s -- $N $V" 2>/dev/null <<'EOS'
n=$1; V=$2; C=/opt/xray-$n/config.json
dest() { jq -r '[.inbounds[] | select(.protocol == "vless") | .streamSettings.realitySettings.dest][0] // "-"' "$C" 2>/dev/null; }
# STALE on a slot without slot-xray-only or not xray-only: nothing of ours listens on the SS port, count it as 1
XO=0; [ -f "/opt/xray-$n/xray-only" ] && command -v slot-xray-only >/dev/null 2>&1 && XO=1
lis() { if [ "$V" = STALE ] && [ "$XO" = 0 ]; then echo 1; else slot-xray-only status "$n" 2>/dev/null | head -n 1 | sed 's/.*listen=//' | wc -w; fi; }
[ "$V" = STALE ] || [ "$(lis)" = 0 ] || { echo "SKIP already listening"; exit 0; }
d0=$(dest); sl=$(readlink "/etc/dehydrated/certs/$n" || echo none)
systemctl restart "xray-ns@$n"
i=0; while [ "$i" -lt 15 ]; do [ "$(lis)" -gt 0 ] && systemctl is-active -q "xray-ns@$n" && break; sleep 1; i=$((i + 1)); done
d1=$(dest)
if [ "$d0" = "$d1" ] || [ "$d1" = www.google.com:443 ]; then if [ "$(lis)" = 0 ]; then v=STILL; else v=OK; fi; else v=DEST; fi
[ "$(systemctl is-active "xray-ns@$n")" = active ] || v=STILL
echo "$v $V xray=$(systemctl is-active "xray-ns@$n") listen=$(slot-xray-only status "$n" 2>/dev/null | head -n 1 | sed 's/.*listen=//' | tr -s ' ' ',') dest=$d0->$d1 symlink=$sl after=${i}s"
EOS
) || R="UNREACHABLE"
	echo "$(date -u +%T) $DOM $EP $N: $R"
	case "$R" in
	OK*|SKIP*) bad=0 ;;
	DEST*) echo "STOP: Reality dest changed on $DOM - its VLESS keys may break; look before going on"; exit 1 ;;
	*) bad=$((bad + 1)); [ "$bad" -lt 3 ] || { echo "STOP: 3 in a row not cured"; exit 1; } ;;
	esac
done
