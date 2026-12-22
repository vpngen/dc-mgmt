#!/bin/sh
# node-tls-check.sh -- the simple faults of one endpoint node that break keys while the monitor stays green.
#
# Read-only: no restarts, no reloads, no file writes; everything goes to stdout. Per slot (wgN = every
# /etc/wg-quick-ns.env.wgN):
#   units   wg-quick-ns / xray-ns / nginx-ns / outline-ss-ns @wgN active
#   json    /opt/xray-wgN/config.json parses (a broken one = xray never starts, VLESS dead)
#   dest    Reality dest. A site name: a prober gets that site, fine. An address = the slot's own nginx
#           (dehydrated symlink defect): the slot asks its own nginx for the first decoy serverName, the
#           same way Reality would forward a prober (inside the namespace, nothing leaves the node), and
#           look= shows which certificate came back. The brigade's own domain = disguise=OWN_CERT
#           (a VPN certificate where a big site's should be, the fingerprint RKN looks for)
#   open    ports reachable from outside: listening on 0.0.0.0 / the slot's address AND let through by the
#           namespace INPUT chain; anything besides 80, 443, the SS port and WireGuard's port is reported
#   ssrp    Shadowsocks replay protection (replayed handshakes are how active probing spots SS): xray-only
#           slots = settings.ivCheck of the xray SS inbound, classic = --replay_history of Outline's unit
#   renew   dehydrated-ns@wgN.timer active (without it the certificate silently runs out)
#   l443    something listens on :443 inside the slot's namespace
#   sni     a name repeated in /etc/nginx.wgN.sni_list (nginx-ns refuses to start, 80/443 closed)
#   cert    /etc/dehydrated/certs/wgN: fullchain.pem present, days left, key matches the certificate
#           (no cert = keydesk link gives ERR_SSL_PROTOCOL_ERROR; a mismatched key = no HTTPS at all)
# and for the node: failed units, clock sync (Reality and TLS both fail on a wrong clock), disk, memory.
# Verdict per slot: OK, or the list of what is wrong.
#
# Run as vgadmin on the head node, one node at a time:
#   ssh -i ~/.ssh/id_ecdsa.preprod ubuntu@10.30.68.67 'sudo sh -s' < node-tls-check.sh
# CERT_WARN_DAYS (default 14): fewer days left than this is reported.
CERT_WARN_DAYS=${CERT_WARN_DAYS:-14}
R=${R:-}   # file-tree prefix, for the stub test only

echo "== node $(hostname) $(date -u +%FT%TZ)"
echo "   uptime:$(uptime | sed 's/.*up/ up/; s/,  *load average/; load/')"
echo "   clock synced: $(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo unknown)"
echo "   disk /: $(df -h / | awk 'NR == 2 {print $5 " used, " $4 " free"}')"
echo "   memory: $(free -m | awk '/^Mem/ {print $7 " MB available of " $2}')"
f=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
echo "   failed units: ${f:-none}"

ok=0; bad=0
for e in "$R"/etc/wg-quick-ns.env.wg*; do
	[ -e "$e" ] || { echo "   no slots (no /etc/wg-quick-ns.env.wg*)"; break; }
	s=${e##*.}; p=""
	if [ ! -f "$R/opt/xray-$s/config.json" ]; then
		printf '   %-5s EMPTY (no xray config: free slot or pre-VLESS)\n' "$s"; continue
	fi
	xo=0; [ -f "$R/opt/xray-$s/xray-only" ] && xo=1
	for u in wg-quick-ns xray-ns nginx-ns outline-ss-ns; do
		a=$(systemctl is-active "$u@$s" 2>/dev/null)
		if [ "$u" = outline-ss-ns ] && [ $xo = 1 ]; then
			# xray serves SS on an xray-only slot; a running Outline would fight it for the port
			[ "$a" = active ] && p="$p outline=active_on_xray-only"
			continue
		fi
		[ "$a" = active ] || p="$p $u=$a"
	done
	c="$R/opt/xray-$s/config.json"; dest=-; look=-; ssrp=-
	ssport=$(sed -n 's/^OUTLINE_SS_PORT=//p' "$e" | head -n 1)
	if jq empty "$c" 2>/dev/null; then
		dest=$(jq -r '[.inbounds[]? | .streamSettings.realitySettings.dest // empty] | first // "-"' "$c")
		sn=$(jq -r '[.inbounds[]? | .streamSettings.realitySettings.serverNames // empty | .[]] | first // empty' "$c")
		case $dest in [0-9]* | localhost*)
			da=${dest%:*}; dp=${dest##*:}; [ "$dp" = "$dest" ] && dp=443
			cn=$(timeout 5 ip netns exec "ns$s" openssl s_client -connect "$da:$dp" -servername "${sn:-www.microsoft.com}" < /dev/null 2> /dev/null |
				openssl x509 -noout -subject 2> /dev/null | sed -n 's/.*CN *= *//p')
			look="${sn:-?}->${cn:-nothing}"
			if [ -z "$cn" ]; then p="$p disguise=NO_ANSWER"
			elif [ "$cn" != "$sn" ]; then p="$p disguise=OWN_CERT"; fi ;;
		esac
		if [ $xo = 1 ]; then
			ssrp=$(jq -r '[.inbounds[]? | select(.protocol == "shadowsocks") | .settings.ivCheck == true] | if length == 0 then "none" elif .[0] then "on" else "off" end' "$c")
		else
			h=$(systemctl cat "outline-ss-ns@$s" 2> /dev/null | grep -o 'replay_history[= ][0-9]*' | grep -o '[0-9]*$' | head -n 1)
			[ "${h:-0}" -gt 0 ] && ssrp=on || ssrp=off
		fi
		[ "$ssrp" = off ] && p="$p ss_replay=off"
	else
		p="$p json=BROKEN"
	fi
	ip netns exec "ns$s" ss -Hltn 2>/dev/null | awk '{print $4}' | grep -q ':443$' || p="$p l443=none"
	# outside view: wildcard / own-address listeners that the namespace INPUT chain lets in
	xip=$(sed -n 's/^EXT_IP=//p' "$e" | head -n 1)
	rules=$(ip netns exec "ns$s" iptables -S INPUT 2> /dev/null)
	pol=$(echo "$rules" | awk '$1 == "-P" {print $3}')
	xdev=$(ip -n "ns$s" -o -4 addr show 2> /dev/null | awk -v a="$xip/" 'index($4, a) == 1 { sub(/@.*/, "", $2); print $2; exit }')
	# an ACCEPT counts only when it can match outside traffic: no -s, -i absent or the outside device,
	# -d absent or the slot's own address (rules for -i wg0 / -d 100.124.255.255 are internal)
	acc=" $(echo "$rules" | awk -v xd="${xdev:-none}" -v xa="$xip/32" '/-j ACCEPT/ && / --dports? / && !/ -s / {
		ok = 1; for (i = 1; i <= NF; i++) { if ($i == "-i" && $(i + 1) != xd) ok = 0; if ($i == "-d" && $(i + 1) != xa) ok = 0 }
		if (ok) for (i = 1; i <= NF; i++) if ($i == "--dport" || $i == "--dports") { n = split($(i + 1), q, ","); for (j = 1; j <= n; j++) print q[j] } }' | tr '\n' ' ') "
	# WireGuard's port is open by design (it answers nothing without a key)
	wgport=$(ip netns exec "ns$s" wg show all listen-port 2> /dev/null | awk '{print $2}' | tr '\n' ' ')
	ext=""
	for lp in $(ip netns exec "ns$s" ss -Hlntu 2> /dev/null | awk -v x="$xip" '{a = $5; pt = a; sub(/.*:/, "", pt); sub(/:[0-9]+$/, "", a); gsub(/[][]/, "", a); sub(/%.*/, "", a)
		if (a == "0.0.0.0" || a == "*" || a == "::" || a == x) print $1 "/" pt}' | sort -u); do
		pt=${lp#*/}
		case " 80 443 $ssport $wgport " in *" $pt "*) continue ;; esac
		if [ "$pol" = ACCEPT ] || case $acc in *" $pt "*) true ;; *) false ;; esac; then ext="$ext $lp"; fi
	done
	[ -n "$ext" ] && p="$p open=[${ext# }]"
	[ -n "$pol" ] && [ "$pol" != DROP ] && p="$p fw_policy=$pol"
	a=$(systemctl is-active "dehydrated-ns@$s.timer" 2> /dev/null)
	[ "$a" = active ] || p="$p renew=$a"
	l="$R/etc/nginx.$s.sni_list"
	if [ -f "$l" ]; then
		d=$(awk '{print $1}' "$l" | sort | uniq -d | tr '\n' ' ')
		[ -n "$d" ] && p="$p sni_dup=[${d% }]"
	fi
	k="$R/etc/dehydrated/certs/$s"; cert=-
	if [ -s "$k/fullchain.pem" ]; then
		end=$(openssl x509 -noout -enddate -in "$k/fullchain.pem" 2>/dev/null | cut -d= -f2)
		left=$(( ($(date -d "$end" +%s 2>/dev/null || echo 0) - $(date +%s)) / 86400 ))
		cert="${left}d"
		[ "$left" -lt "$CERT_WARN_DAYS" ] && p="$p cert=${left}d_left"
		if [ -s "$k/privkey.pem" ]; then
			a=$(openssl x509 -noout -pubkey -in "$k/fullchain.pem" 2>/dev/null | sha256sum)
			b=$(openssl pkey -pubout -in "$k/privkey.pem" 2>/dev/null | sha256sum)
			[ "$a" = "$b" ] || p="$p cert=KEY_MISMATCH"
		else
			p="$p cert=no_privkey"
		fi
	else
		p="$p cert=none"
	fi
	if [ -z "$p" ]; then ok=$((ok + 1)); v=OK; else bad=$((bad + 1)); v="BAD:$p"; fi
	printf '   %-5s %-3s dest=%-22s look=%-40s ssrp=%-4s cert=%-5s %s\n' "$s" "$([ $xo = 1 ] && echo xo || echo cl)" "$dest" "$look" "$ssrp" "$cert" "$v"
done
echo "== slots OK $ok, with problems $bad (EMPTY slots not counted)"
