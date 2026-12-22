#!/bin/sh
# lab-one-xray.sh -- LAB ONLY: one xray process on a shared address serving both brigades' VLESS and SS.
#
# Stock xray, no patch. The primary's xray (A) gets: its own Reality inbound with dest = a second Reality
# inbound in the same process (B's key, shortIds and clients, on 127.0.0.1:443, PROXY protocol between
# them so B sees real client addresses); two shadowsocks inbounds (A's and B's ports, clients from the
# two outline configs, email = the user's WG pubkey in standard base64, i.e. the same id as VLESS, so
# every user-keyed rule and the stats cover both protocols); B's keydesk outbounds and user rules
# retagged; IP rules so the brigadiers reach the keydesk through SS (Outline-style, by vpn.works' A
# record). The front's DNAT of B's SS port is moved to A's corridor; B's xray and outline units stop.
#
# Run ON THE ENDPOINT as root:   ssh ... 'sudo sh -s -- plan|apply|rollback wgA wgB' < lab-one-xray.sh
#   plan      builds /opt/xray-<A>/config.onexray.json from the ORIGINAL configs, validates it, prints
#             a summary; changes nothing else
#   apply     plan + install: backup A's config/env once (.bak-onexray), XRAY_DEST=127.0.0.1, lo:443 and
#             B's SS port accepted in A's namespace, DNAT moved, B units stopped, A's xray restarted
#   rollback  restore config/env, DNAT back, A's xray restarted, B's xray + outline started
# XBIN (env) = the xray used for validation and expected under xray-ns@ (default /opt/xray-test/xray if
# present, else /usr/sbin/xray). Everything is confined to the two named slots.
mode=${1:?plan|apply|rollback wgA wgB}; A=${2:?wgA}; B=${3:?wgB}
XBIN=${XBIN:-$( [ -x /opt/xray-test/xray ] && echo /opt/xray-test/xray || echo /usr/sbin/xray )}
CA=/opt/xray-$A/config.json; CB=/opt/xray-$B/config.json; M=/opt/xray-$A/config.onexray.json   # .json: xray picks the format by extension
EA=/etc/wg-quick-ns.env.$A; EB=/etc/wg-quick-ns.env.$B
YA=/opt/outline-ss-$A/outline-ss-server.config; YB=/opt/outline-ss-$B/outline-ss-server.config
na=${A#wg}; nb=${B#wg}
die() { echo "lab-one-xray: $*" >&2; exit 1; }
[ -f "$CA" ] && [ -f "$CB" ] && [ -f "$EA" ] && [ -f "$EB" ] || die "missing config/env for $A or $B"
. "$EA"; FRONT=${FRONT_DEV:?"$A has no FRONT_DEV (not a shared address)"}; PUB=${PUBLIC_IP:?}; SSPA=${OUTLINE_SS_PORT:-}
SSPB=$(sed -n 's/^OUTLINE_SS_PORT=//p' "$EB"); ORIG_DEST=$(sed -n 's/^XRAY_DEST=//p' "$EA")
nat() { ip netns exec "nsf-$FRONT" iptables -t nat "$@"; }
ipt() { ip netns exec "ns$A" iptables "$@"; }

ss_clients() { # outline YAML -> JSON clients[], email = standard base64 of the id (padded)
	[ -f "$1" ] || { echo '[]'; return; }
	awk 'function flush() { if (id != "") { gsub(/-/, "+", id); gsub(/_/, "/", id); while (length(id) % 4) id = id "="; printf "%s{\"method\":\"chacha20-ietf-poly1305\",\"password\":\"%s\",\"email\":\"%s\"}", (n++ ? "," : ""), secret, id }; id = "" }
	     BEGIN { printf "[" } /^  - id:/ { flush(); id = $3; next } /^    secret:/ { secret = $2; next } END { flush(); printf "]" }' "$1"
}
ss_brigadier() { # the Outline key that carries the keydesk "redirect:" block = the brigadier (std base64)
	[ -f "$1" ] || return 0
	awk '/^  - id:/ { id = $3; next } /^    redirect:/ && id != "" { gsub(/-/, "+", id); gsub(/_/, "/", id); while (length(id) % 4) id = id "="; print id; exit }' "$1"
}
SSBA=$(ss_brigadier "$YA"); SSBB=$(ss_brigadier "$YB")
KDIP=$(grep -h -o '"[0-9.]*:80 to 100.125.255.255:8080"' "$YA" "$YB" 2>/dev/null | head -n 1 | tr -d '"' | cut -d: -f1); KDIP=${KDIP:-167.235.19.231}

build() {
	src=$CA; [ -f "$CA.bak-onexray" ] && src="$CA.bak-onexray"
	SSA=$(ss_clients "$YA"); SSB=$(ss_clients "$YB")
	jq -n --slurpfile a "$src" --slurpfile b "$CB" --argjson ssa "$SSA" --argjson ssb "$SSB" \
	      --arg porta "${SSPA:-0}" --arg portb "${SSPB:-0}" --arg ssba "$SSBA" --arg ssbb "$SSBB" --arg kdip "$KDIP" '
	($a[0]) as $A | ($b[0]) as $B
	| ($A.inbounds[] | select(.tag == "vless_tls")) as $va
	| ($B.inbounds[] | select(.tag == "vless_tls")) as $vb
	# the keydesk80 user list starts with a template placeholder ("***dummy…"); the real brigadier
	# email(s) follow it -- take every entry that is not the placeholder (06.11: .user[0] was the dummy,
	# so the SS keydesk rules matched nobody and vpn.works went direct to the public site)
	| ([$A.routing.rules[] | select(.outboundTag == "keydesk80") | .user[]? | select(startswith("***") | not)] | unique) as $briga
	| ([$B.routing.rules[] | select(.outboundTag == "keydesk80") | .user[]? | select(startswith("***") | not)] | unique) as $brigb0
	# SS brigadier = the Outline key with the keydesk redirect (works even when the brigadier has no
	# VLESS client, F10); the VLESS keydesk rule is the fallback
	| (if $ssba != "" then [$ssba] else $briga end) as $briga
	| (if $ssbb != "" then [$ssbb] else $brigb0 end) as $brigb
	| def ssin($tag; $port; $clients): {tag: $tag, listen: "0.0.0.0", port: ($port | tonumber), protocol: "shadowsocks",
	      settings: {clients: $clients, network: "tcp,udp"}, sniffing: ($va.sniffing // {enabled: true, destOverride: ["http", "tls"]})};
	def kdrules($in; $user; $suffix): [ {port: "80", out: ("kdproxy80" + $suffix)}, {port: "443", out: ("kdproxy443" + $suffix)} ]
	      | map({type: "field", inboundTag: [$in], user: $user, ip: [$kdip], port: .port, network: "tcp", outboundTag: .out});
	$A
	| .inbounds = ([$A.inbounds[] | select(.tag != "vless_tls" and (.tag | test("^(shadowsocks_aead|vless_tls_b|shadowsocks_aead_b)$") | not))]
	    + [ $va | .streamSettings.realitySettings.dest = "127.0.0.1:443" | .streamSettings.realitySettings.xver = 1 ]
	    + [ $vb | .tag = "vless_tls_b" | .listen = "127.0.0.1" | .port = 443
	           | .streamSettings.tcpSettings = ((.streamSettings.tcpSettings // {}) + {acceptProxyProtocol: true})
	           | .streamSettings.realitySettings.dest = "www.google.com:443" | .streamSettings.realitySettings.xver = 0 ]
	    + (if ($ssa | length) > 0 and ($porta | tonumber) > 0 then [ssin("shadowsocks_aead"; $porta; $ssa)] else [] end)
	    + (if ($ssb | length) > 0 and ($portb | tonumber) > 0 then [ssin("shadowsocks_aead_b"; $portb; $ssb)] else [] end))
	| .outbounds = ([$A.outbounds[] | select((.tag | test("_b$") | not) and (.tag | test("^kdproxy") | not))]
	    + [ $B.outbounds[] | select(.tag == "keydesk80" or .tag == "keydesk443") | .tag += "_b" ]
	    # Outline-style keydesk for SS clients: the slot-local socat proxies (0.0.0.0:8080/8443, what Outline
	    # reached as 100.125.255.255) serve the brigade keydesk under vpn.works without the redirect to the
	    # IPv6-only hash host SS clients cannot resolve. For B that would be the proxy of A, so B keeps the
	    # (unreachable) control path and fails cleanly until wg-mng learns about seats.
	    # socat accepts only sources in 100.64.0.0/10 (range=) -> dial from the slot address 100.124.255.255
	    + [ {tag: "kdproxy80",  protocol: "freedom", sendThrough: "100.124.255.255", settings: {redirect: "100.124.255.255:8080"}},
	        {tag: "kdproxy443", protocol: "freedom", sendThrough: "100.124.255.255", settings: {redirect: "100.124.255.255:8443"}},
	        {tag: "kdproxy80_b",  protocol: "freedom", settings: {redirect: ($B.outbounds[] | select(.tag == "keydesk80")  | .settings.redirect)}},
	        {tag: "kdproxy443_b", protocol: "freedom", settings: {redirect: ($B.outbounds[] | select(.tag == "keydesk443") | .settings.redirect)}} ])
	| ([ $A.routing.rules[] | select(((.inboundTag // []) | index("vless_tls_b")) | not) | select(.ip != [$kdip]) ]) as $arules
	| .routing.rules = (
	      [ $arules[] | select(has("user") | not) ]                                   # A: blocks first (private nets, ports)
	    + [ $B.routing.rules[] | select(has("user")) | .inboundTag = ["vless_tls_b", "shadowsocks_aead_b"]
	          | if (.outboundTag == "keydesk80" or .outboundTag == "keydesk443") then .outboundTag += "_b" else . end ]
	    + (if ($briga | length) > 0 then kdrules("shadowsocks_aead"; $briga; "") else [] end)
	    + (if ($brigb | length) > 0 then kdrules("shadowsocks_aead_b"; $brigb; "_b") else [] end)
	    + [ $arules[] | select(has("user"))
	          | if ((.inboundTag // []) | index("vless_tls")) then .inboundTag = ((.inboundTag + ["shadowsocks_aead"]) | unique) else . end ])
	' > "$M.tmp" || die "jq merge failed"
	mv "$M.tmp" "$M"; chown --reference="$CA" "$M"; chmod --reference="$CA" "$M"
}
summary() {
	echo "== merged config $M (validated with $XBIN):"
	"$XBIN" run -test -config "$M" 2>&1 | tail -n 1
	jq -r '.inbounds[] | "  inbound \(.tag) \(.listen // "*"):\(.port) clients=\(.settings.clients | length) dest=\(.streamSettings.realitySettings.dest // "-") xver=\(.streamSettings.realitySettings.xver // "-")"' "$M"
	echo "  outbounds: $(jq -r '[.outbounds[].tag] | join(" ")' "$M")"
	echo "  rules: $(jq '.routing.rules | length' "$M") (B-specific: $(jq '[.routing.rules[] | select((.inboundTag // []) | index("vless_tls_b"))] | length' "$M"), keydesk-by-ip: $(jq --arg ip "$KDIP" '[.routing.rules[] | select(.ip == [$ip])] | length' "$M"))"
	echo "  B keydesk target: $(jq -r '.outbounds[] | select(.tag == "keydesk443_b") | .settings.redirect' "$M") reachable from ns$A: $(ip netns exec "ns$A" ping6 -c 1 -W 2 "$(jq -r '.outbounds[] | select(.tag == "keydesk443_b") | .settings.redirect' "$M" | sed 's/^\[//; s/\]:.*//')" >/dev/null 2>&1 && echo yes || echo NO)"
	echo "  keydesk proxy in ns$A (socat, SS clients go here): $(ip netns exec "ns$A" ss -lntpH 2>/dev/null | awk '$4 ~ /:(8080|8443)$/ {print $4}' | tr '\n' ' ')"
	echo "  front DNAT for B ss port $SSPB:"; nat -S PREROUTING | grep -- "--dport $SSPB " | sed 's/^/    /'
}
case "$mode" in
plan) build; summary ;;
apply)
	build; "$XBIN" run -test -config "$M" >/dev/null 2>&1 || die "merged config does not validate"
	[ -f "$CA.bak-onexray" ] || cp -p "$CA" "$CA.bak-onexray"
	[ -f "$EA.bak-onexray" ] || cp -p "$EA" "$EA.bak-onexray"
	sed -i 's/^XRAY_DEST=.*/XRAY_DEST=127.0.0.1/' "$EA"; grep -q '^XRAY_DEST=' "$EA" || echo "XRAY_DEST=127.0.0.1" >> "$EA"
	cp -p "$M" "$CA"
	# INPUT policy in the slot is DROP: loopback needs BOTH directions (as the unit does for 10444)
	ipt -C INPUT -i lo -p tcp --dport 443 -j ACCEPT 2>/dev/null || ipt -I INPUT -i lo -p tcp --dport 443 -j ACCEPT
	ipt -C INPUT -i lo -p tcp --sport 443 -j ACCEPT 2>/dev/null || ipt -I INPUT -i lo -p tcp --sport 443 -j ACCEPT
	# SS brigadier -> slot keydesk proxies (socat 8080/8443) over loopback, both directions
	for kp in 8080 8443; do
		ipt -C INPUT -i lo -p tcp --dport $kp -j ACCEPT 2>/dev/null || ipt -I INPUT -i lo -p tcp --dport $kp -j ACCEPT
		ipt -C INPUT -i lo -p tcp --sport $kp -j ACCEPT 2>/dev/null || ipt -I INPUT -i lo -p tcp --sport $kp -j ACCEPT
	done
	for pr in tcp udp; do ipt -C INPUT -p $pr --dport "$SSPB" -m comment --comment onexray -j ACCEPT 2>/dev/null || ipt -I INPUT -p $pr --dport "$SSPB" -m comment --comment onexray -j ACCEPT; done
	for pr in tcp udp; do
		nat -D PREROUTING -d "$PUB" -p $pr --dport "$SSPB" -m comment --comment "wg-front:$B" -j DNAT --to-destination "172.31.$nb.2" 2>/dev/null
		nat -C PREROUTING -d "$PUB" -p $pr --dport "$SSPB" -m comment --comment "wg-front:$B" -j DNAT --to-destination "172.31.$na.2" 2>/dev/null \
		  || nat -I PREROUTING -d "$PUB" -p $pr --dport "$SSPB" -m comment --comment "wg-front:$B" -j DNAT --to-destination "172.31.$na.2"
	done
	systemctl stop "outline-ss-ns@$B" "xray-ns@$B" "outline-ss-ns@$A" 2>/dev/null
	systemctl restart "xray-ns@$A"; sleep 3
	echo "xray-ns@$A: $(systemctl is-active xray-ns@$A); xray-ns@$B: $(systemctl is-active xray-ns@$B); outline $A/$B: $(systemctl is-active outline-ss-ns@$A)/$(systemctl is-active outline-ss-ns@$B)"
	echo "== listeners in ns$A:"; ip netns exec "ns$A" ss -lntup | grep -E ":(443|10444|$SSPA|$SSPB) " | sed 's/^/  /'
	echo "== dest in the running config: $(jq -r '.inbounds[] | select(.tag == "vless_tls") | .streamSettings.realitySettings.dest' "$CA")"
	summary ;;
rollback)
	[ -f "$CA.bak-onexray" ] && mv -f "$CA.bak-onexray" "$CA"
	[ -f "$EA.bak-onexray" ] && mv -f "$EA.bak-onexray" "$EA"
	for pr in tcp udp; do
		nat -D PREROUTING -d "$PUB" -p $pr --dport "$SSPB" -m comment --comment "wg-front:$B" -j DNAT --to-destination "172.31.$na.2" 2>/dev/null
		nat -C PREROUTING -d "$PUB" -p $pr --dport "$SSPB" -m comment --comment "wg-front:$B" -j DNAT --to-destination "172.31.$nb.2" 2>/dev/null \
		  || nat -A PREROUTING -d "$PUB" -p $pr --dport "$SSPB" -m comment --comment "wg-front:$B" -j DNAT --to-destination "172.31.$nb.2"
		ipt -D INPUT -p $pr --dport "$SSPB" -m comment --comment onexray -j ACCEPT 2>/dev/null
	done
	ipt -D INPUT -i lo -p tcp --dport 443 -j ACCEPT 2>/dev/null; ipt -D INPUT -i lo -p tcp --sport 443 -j ACCEPT 2>/dev/null
	for kp in 8080 8443; do ipt -D INPUT -i lo -p tcp --dport $kp -j ACCEPT 2>/dev/null; ipt -D INPUT -i lo -p tcp --sport $kp -j ACCEPT 2>/dev/null; done
	systemctl restart "xray-ns@$A"; systemctl start "xray-ns@$B" "outline-ss-ns@$B" "outline-ss-ns@$A"; sleep 3
	echo "xray-ns@$A: $(systemctl is-active xray-ns@$A); xray-ns@$B: $(systemctl is-active xray-ns@$B); outline $A/$B: $(systemctl is-active outline-ss-ns@$A)/$(systemctl is-active outline-ss-ns@$B)"
	echo "dest: $(jq -r '.inbounds[] | select(.tag == "vless_tls") | .streamSettings.realitySettings.dest' "$CA"); XRAY_DEST=$(sed -n 's/^XRAY_DEST=//p' "$EA")" ;;
*) die "mode plan|apply|rollback" ;;
esac
exit 0
