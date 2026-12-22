#!/bin/sh
# slot-one-xray.sh -- one xray process per shared address, serving BOTH brigades' VLESS and Shadowsocks.
#
# For a two-seat address (wg-front.sh): A = FRONT_ROLE=primary, B = FRONT_ROLE=secondary, same PUBLIC_IP.
# After `apply A B` the primary's xray carries:
#   vless_tls       A's Reality inbound as before; dest = 127.0.0.1:443 (XRAY_DEST) with PROXY protocol
#   ox_vless_b      B's Reality inbound on 127.0.0.1:443 (B's key, shortIds, clients), dest www.google.com
#   shadowsocks_aead  A's SS port, clients from A's Outline YAML (as slot-xray-only does)
#   ox_ss_b         B's SS port, clients from B's Outline YAML; the front DNATs B's SS port to A's corridor
# B's xray and both Outline servers stop. Emails are the users' WG public keys (standard base64), so the
# per-user rules and the stats of both protocols stay per brigade.
#
# Sources of truth do not move: wg-mng keeps editing A's config.json in place (A's VLESS goes live through
# the API at once), B's config.json and both Outline YAMLs. A path unit per member and a 5-min timer
# re-render the merged config from them and push what changed through the API (sync).
#
# wg-mng (cmd/one-xray/wg-mng.sh, server07 only) calls two modes: `stat wgN` (the shared counters cut to
# this slot's peers) and `leave wgN` (before wg_del removes the slot's files).
#
# Files (all new; markers live under /opt/xray-wgN, which wg_del removes with the slot):
#   /opt/xray-A/one-xray            host marker; content = the member slot (B) or empty (solo host)
#   /opt/xray-B/one-xray-in         member marker; content = the host slot (A)
#   /opt/xray-A/config.json.bak-one-xray, /etc/wg-quick-ns.env.A.bak-one-xray   before the first apply
#   /opt/xray-A/ratelimit-one-xray.json    per-user SS limits of both brigades (our xray build reads it)
#   /etc/systemd/system/xray-ns@A.service.d/60-one-xray.conf      our build, limits file, prestart hook
#   /etc/systemd/system/{xray-ns,outline-ss-ns}@B.service.d/60-one-xray.conf   do not start while merged
#   /etc/systemd/system/outline-ss-ns@A.service.d/60-one-xray.conf             the same for A's Outline
#   /etc/systemd/system/wg-quick-ns@B.service.d/60-one-xray.conf  after B's front attach: DNAT back to A
#   /etc/systemd/system/one-xray-sync@.path/.service, one-xray-sync.timer/.service, one-xray-auto.timer/.service
#   /opt/xray-A/one-xray.off        left by rollback: `auto` never merges this address again
#
# Install once per endpoint (root):  install -m 0755 slot-one-xray.sh /usr/local/sbin/slot-one-xray
#                                    slot-one-xray setup
#   slot-one-xray plan A B       build + validate the merged config, print a summary; changes nothing
#   slot-one-xray apply A B      merge (A's xray restarts: both brigades reconnect for a few seconds)
#   slot-one-xray sync A         re-render from the sources, push changed inbounds via the API
#   slot-one-xray sync-all       the same for every host of this endpoint (timer)
#   slot-one-xray auto           (timer) merge every two-seat address whose brigades have settled;
#                                at most AUTO_MAX (2) per run; needs /etc/one-xray.auto to exist
#   slot-one-xray status [A]     hosts, members, inbounds and client counts, listeners, units
#   slot-one-xray rollback A     split: both brigades back to their own processes; leaves one-xray.off
#   slot-one-xray leave wgN      (wg-mng wg_del) take wgN out of its group; the neighbour keeps working
#   slot-one-xray stat wgN       (wg-mng stat) /stats of the shared process cut to wgN's peers
#   slot-one-xray prestart A     (A's xray ExecStartPre) render, firewall, front DNAT; never fails the unit
#   slot-one-xray front B        (B's wg-quick ExecStartPost) B's SS port DNAT -> A's corridor
#
# B's keydesk: B's keydesk outbounds dial from cv6B+2, an address on A's control link, with root DNAT to B's
# control host (kd_b_up, see there). Built from the 10.30.3 sample (09.12); to be proven on server07.
XP=${XP:-/opt/xray-p0/xray}
R=${ONE_XRAY_ROOT:-}    # tests only: a fake root for /opt and /etc
API=127.0.0.1:10444
SELF=/usr/local/sbin/slot-one-xray
SD=/etc/systemd/system
die() { echo "slot-one-xray: $*" >&2; exit 1; }
say() { echo "[$1] $2"; }
envval() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1; }
slots() { ls $R/etc/wg-quick-ns.env.wg* 2>/dev/null | sed 's#.*/wg-quick-ns.env.##' | sort -V; }

paths() { # $1 = A (host), $2 = B (member, may be empty)
	A=$1; B=$2
	CA=$R/opt/xray-$A/config.json; EA=$R/etc/wg-quick-ns.env.$A; YA=$R/opt/outline-ss-$A/outline-ss-server.config
	CB=$R/opt/xray-$B/config.json; EB=$R/etc/wg-quick-ns.env.$B; YB=$R/opt/outline-ss-$B/outline-ss-server.config
	MA=$R/opt/xray-$A/one-xray; MB=$R/opt/xray-$B/one-xray-in; RL=$R/opt/xray-$A/ratelimit-one-xray.json
	T=$R/opt/xray-$A/config.ox.json; OFF=$R/opt/xray-$A/one-xray.off
	SSPA=$(envval "$EA" OUTLINE_SS_PORT); SSPB=$( [ -n "$B" ] && envval "$EB" OUTLINE_SS_PORT )
	na=${A#wg}; nb=${B#wg}
}
host_of() { # prints the host slot serving $1 (itself for a host), nothing if not grouped
	if [ -f "$R/opt/xray-$1/one-xray-in" ]; then cat "$R/opt/xray-$1/one-xray-in"
	elif [ -f "$R/opt/xray-$1/one-xray" ]; then echo "$1"; fi
}
member_of() { [ -f "$R/opt/xray-$1/one-xray" ] && cat "$R/opt/xray-$1/one-xray"; }
partner() { # the other seat on $1's public address
	_p=$(envval "$R/etc/wg-quick-ns.env.$1" PUBLIC_IP); [ -n "$_p" ] || return 0
	grep -lx "PUBLIC_IP=$_p" $R/etc/wg-quick-ns.env.wg* 2>/dev/null | sed 's#.*/wg-quick-ns.env.##' | grep -vx "$1" | head -n 1
}

# Outline YAML -> JSON clients[] (email = standard base64 of the id, the user's WG public key)
ss_clients() {
	[ -f "$1" ] || { echo '[]'; return; }
	awk 'function flush() { if (id != "" && secret != "") { gsub(/-/, "+", id); gsub(/_/, "/", id); while (length(id) % 4) id = id "="; printf "%s{\"method\":\"chacha20-ietf-poly1305\",\"password\":\"%s\",\"email\":\"%s\"}", (n++ ? "," : ""), secret, id }; id = ""; secret = "" }
	     BEGIN { printf "[" } /^  - id:/ { flush(); id = $3; next } /^    secret:/ { secret = $2; next } END { flush(); printf "]" }' "$1"
}
ss_brigadier() { # the Outline key that carries the keydesk "redirect:" block
	[ -f "$1" ] || return 0
	awk '/^  - id:/ { id = $3; next } /^    redirect:/ && id != "" { gsub(/-/, "+", id); gsub(/_/, "/", id); while (length(id) % 4) id = id "="; print id; exit }' "$1"
}
ss_users() { # Outline YAML -> "email": {limits} lines (recv = up, send = down; bytes/s / 128 = kbit)
	[ -f "$1" ] || return 0
	awk 'function flush() { if (id != "") { gsub(/-/, "+", id); gsub(/_/, "/", id); while (length(id) % 4) id = id "="; printf "    \"%s\": {\"up_kbit\": %d, \"down_kbit\": %d}\n", id, int(rl / 128), int(sl / 128) }; id = ""; rl = 1310720; sl = 1310720 }
	     BEGIN { rl = 1310720; sl = 1310720 } /^  - id:/ { flush(); id = $3; next } /^    recv_limit:/ { rl = $2; next } /^    send_limit:/ { sl = $2; next } END { flush() }' "$1"
}
limits() { # both YAMLs -> ratelimit file for both SS inbounds
	printf '{\n  "inbounds": ["shadowsocks_aead", "ox_ss_b"],\n  "default": {"up_kbit": 10240, "down_kbit": 10240},\n  "users": {\n'
	{ ss_users "$YA"; [ -n "$B" ] && ss_users "$YB"; } | sed '$!s/$/,/'
	printf '  }\n}\n'
}
kdip() { grep -h -o '"[0-9.]*:80 to 100.125.255.255:8080"' "$@" 2>/dev/null | head -n 1 | tr -d '"' | cut -d: -f1; }

# A's base = A's config.json without anything a render added (wg-mng keeps editing A's own parts in place)
STRIP='
  .inbounds = [.inbounds[] | select((.tag | test("^(ox_|shadowsocks_aead$)")) | not)
               | if .tag == "vless_tls" then .streamSettings.realitySettings.xver = 0 else . end]
  | .outbounds = [.outbounds[] | select((.tag // "") | test("^(ox-|kdproxy)") | not)]
  | .routing.rules = [.routing.rules[] | select((.ruleTag // "") | test("^(ox-|xo-)") | not)
                      | select(((.inboundTag // []) | map(test("^ox_")) | any) | not)
                      | if .inboundTag then .inboundTag = [.inboundTag[] | select(. != "shadowsocks_aead")] else . end]'

render() { # -> $T; A alone when B is empty (solo host)
	SSA=$(ss_clients "$YA"); SBA=$(ss_brigadier "$YA")
	if [ -n "$B" ]; then SSB=$(ss_clients "$YB"); SBB=$(ss_brigadier "$YB"); SRCB=$CB; else SSB='[]'; SBB=; SRCB=/dev/null; fi
	KD=$(kdip "$YA" "$YB"); KD=${KD:-167.235.19.231}; KS=$( [ -n "$B" ] && kdb_src && echo "$KDB_SRC" )
	{ [ -n "$B" ] && cat "$SRCB" || echo null; } | jq -n --slurpfile a "$CA" --slurpfile b /dev/stdin \
	    --argjson ssa "$SSA" --argjson ssb "$SSB" --arg porta "${SSPA:-0}" --arg portb "${SSPB:-0}" \
	    --arg sba "$SBA" --arg sbb "$SBB" --arg kdip "$KD" --arg kdbsrc "$KS" "
	(\$a[0] | $STRIP) as \$A | \$b[0] as \$B
	| (\$A.inbounds[] | select(.tag == \"vless_tls\")) as \$va
	| def ssin(\$tag; \$port; \$clients): {tag: \$tag, listen: \"0.0.0.0\", port: (\$port | tonumber), protocol: \"shadowsocks\",
	      settings: {clients: \$clients, network: \"tcp,udp\", ivCheck: true}, sniffing: (\$va.sniffing // {enabled: true, destOverride: [\"http\", \"tls\"]})};
	  def f38: if (.domain // []) == [\"vpn.works\"] then .domain = [\"full:vpn.works\"] else . end;
	  def kd(\$in; \$user; \$sfx): if \$user == \"\" then [] else
	      [ {port: \"80\", out: (\"ox-kd80-\" + \$sfx)}, {port: \"443\", out: (\"ox-kd443-\" + \$sfx)} ]
	      | map({type: \"field\", ruleTag: (.out), inboundTag: [\$in], user: [\$user], ip: [\$kdip], port: .port, network: \"tcp\", outboundTag: .out}) end;
	(\$B != null) as \$two
	| \$A
	| .inbounds = ([\$A.inbounds[] | select(.tag != \"vless_tls\")]
	    + [ \$va | if \$two then .streamSettings.realitySettings.xver = 1 else . end ]
	    + (if \$two then [ \$B.inbounds[] | select(.tag == \"vless_tls\") | .tag = \"ox_vless_b\" | .listen = \"127.0.0.1\" | .port = 443
	           | .streamSettings.tcpSettings = ((.streamSettings.tcpSettings // {}) + {acceptProxyProtocol: true})
	           | .streamSettings.realitySettings.dest = \"www.google.com:443\" | .streamSettings.realitySettings.xver = 0 ] else [] end)
	    + (if (\$ssa | length) > 0 and (\$porta | tonumber) > 0 then [ssin(\"shadowsocks_aead\"; \$porta; \$ssa)] else [] end)
	    + (if \$two and (\$ssb | length) > 0 and (\$portb | tonumber) > 0 then [ssin(\"ox_ss_b\"; \$portb; \$ssb)] else [] end))
	| .outbounds = (\$A.outbounds
	    + [ {tag: \"ox-kd80-a\",  protocol: \"freedom\", sendThrough: \"100.124.255.255\", settings: {redirect: \"100.124.255.255:8080\"}},
	        {tag: \"ox-kd443-a\", protocol: \"freedom\", sendThrough: \"100.124.255.255\", settings: {redirect: \"100.124.255.255:8443\"}} ]
	    + (if \$two then ([ \$B.outbounds[] | select(.tag == \"keydesk80\" or .tag == \"keydesk443\") | .tag = (\"ox-\" + .tag + \"-b\") ]
	         + [ {tag: \"ox-kd80-b\",  protocol: \"freedom\", settings: {domainStrategy: \"UseIPv6\", redirect: (\$B.outbounds[] | select(.tag == \"keydesk80\")  | .settings.redirect)}},
	             {tag: \"ox-kd443-b\", protocol: \"freedom\", settings: {domainStrategy: \"UseIPv6\", redirect: (\$B.outbounds[] | select(.tag == \"keydesk443\") | .settings.redirect)}} ]
	         | map(if \$kdbsrc != \"\" then .sendThrough = \$kdbsrc else . end))
	       else [] end))
	# A's rules keep their order; B's user rules and the SS keydesk rules go in right before A's first user rule
	| ([\$A.routing.rules[] | has(\"user\")] | index(true) // (\$A.routing.rules | length)) as \$i
	| .routing.rules = (
	      \$A.routing.rules[0:\$i]
	    + (if \$two then [ \$B.routing.rules[] | select(has(\"user\")) | f38 | .inboundTag = [\"ox_vless_b\", \"ox_ss_b\"]
	          | .ruleTag = (\"ox-b-\" + ((.ruleTag // .tag // .outboundTag) | tostring)) | del(.tag)
	          | if (.outboundTag == \"keydesk80\" or .outboundTag == \"keydesk443\") then .outboundTag = (\"ox-\" + .outboundTag + \"-b\") else . end ] else [] end)
	    + kd(\"shadowsocks_aead\"; \$sba; \"a\")
	    + (if \$two then kd(\"ox_ss_b\"; \$sbb; \"b\") else [] end)
	    + [ \$A.routing.rules[\$i:][] | if has(\"user\") then f38
	          | if ((.inboundTag // []) | index(\"vless_tls\")) then .inboundTag = ((.inboundTag + [\"shadowsocks_aead\"]) | unique) else . end else . end ])
	" > "$T.tmp" || { rm -f "$T.tmp"; return 1; }
	mv -f "$T.tmp" "$T"
}
validate() { "$XP" run -test -config "$1" >/dev/null 2>&1 || { "$XP" run -test -config "$1" 2>&1 | tail -n 3; return 1; }; }

# Keydesk of B from A's namespace. wg-mng gives every slot a control link: <wgN>veth1 in the slot (cv6+1)
# and <wgN>veth0 in the root namespace (cv6), plus root DNAT keyed by the SOURCE cv6+1 -> [fdcc:<brigade>::2].
# The shared process lives in A's namespace, so B's keydesk traffic gets a source of its own there,
# cv6B+2 on A's control link, and the same kind of root rules toward B's control host. Rules carry the
# comment one-xray:<B>. A brigadier peer_add of A recreates A's control link (and drops the address):
# it rewrites A's config.json, the path unit runs sync, sync runs kd_b_up again.
kdb_src() { # B's keydesk address as users see it (from B's config) and our source next to it
	KDB_CV6=$(jq -r '.outbounds[] | select(.tag == "keydesk443") | .settings.redirect' "$CB" 2>/dev/null | sed -n 's/^\[\(.*\)\]:443$/\1/p')
	KDB_SRC=; case "$KDB_CV6" in ""|::1|*::) return 1 ;; esac
	_l=${KDB_CV6##*:}; [ $((0x$_l)) -le 65533 ] || return 1
	KDB_NS="${KDB_CV6%:*}:$(printf '%x' $((0x$_l + 1)))"; KDB_SRC="${KDB_CV6%:*}:$(printf '%x' $((0x$_l + 2)))"
}
kd_b_up() {
	[ -n "$B" ] && kdb_src || return 0
	KDB_CH=$(ip6tables -t nat -S PREROUTING 2>/dev/null | grep -- "-s $KDB_NS/128 " | grep -- '--dport 443 ' \
	  | sed -n 's/.*--to-destination \[\([^]]*\)\]:443.*/\1/p' | head -n 1)
	[ -n "$KDB_CH" ] || return 0                                   # B's brigadier has no control link yet
	ip -n "ns$A" link show "${A}veth1" >/dev/null 2>&1 || return 0 # A's control link not up yet
	c="one-xray:$B"; r6() { ip6tables "$@" 2>/dev/null; }; n6() { ip netns exec "ns$A" ip6tables "$@" 2>/dev/null; }
	ip -n "ns$A" -6 -o addr show dev "${A}veth1" | grep -q " $KDB_SRC/" || ip -n "ns$A" -6 addr add "$KDB_SRC/128" dev "${A}veth1" nodad
	# next hop = A's own address on the root side of the link: that side answers neighbour discovery
	# only for its own address, and cv6B lives on B's link (10.12: a plain dev route stayed FAILED)
	KDB_VIA=$(ip -6 -o addr show dev "${A}veth0" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1)
	[ -n "$KDB_VIA" ] || return 0
	ip -n "ns$A" -6 route replace "$KDB_CV6/128" via "$KDB_VIA" dev "${A}veth1"
	ip -6 route replace "$KDB_SRC/128" dev "${A}veth0"
	for p in 80 443; do
		r6 -t nat -C PREROUTING -s "$KDB_SRC" -p tcp -m tcp --dport $p -m comment --comment "$c" -j DNAT --to-destination "[$KDB_CH]:$p" \
		  || r6 -t nat -I PREROUTING -s "$KDB_SRC" -p tcp -m tcp --dport $p -m comment --comment "$c" -j DNAT --to-destination "[$KDB_CH]:$p"
		r6 -C FORWARD -s "$KDB_SRC" -d "$KDB_CH" -p tcp -m tcp --dport $p -m comment --comment "$c" -j ACCEPT \
		  || r6 -I FORWARD -s "$KDB_SRC" -d "$KDB_CH" -p tcp -m tcp --dport $p -m comment --comment "$c" -j ACCEPT
	done
	r6 -t nat -C POSTROUTING -s "$KDB_SRC" -d "$KDB_CH" -p tcp -m tcp -m comment --comment "$c" -j SNAT --to-source "${KDB_CH%:*}:3" \
	  || r6 -t nat -I POSTROUTING -s "$KDB_SRC" -d "$KDB_CH" -p tcp -m tcp -m comment --comment "$c" -j SNAT --to-source "${KDB_CH%:*}:3"
	r6 -C FORWARD -s "$KDB_CH" -d "$KDB_SRC" -p tcp -m comment --comment "$c" -j ACCEPT || r6 -I FORWARD -s "$KDB_CH" -d "$KDB_SRC" -p tcp -m comment --comment "$c" -j ACCEPT
	n6 -C INPUT -s "$KDB_CV6" -d "$KDB_SRC" -p tcp -m multiport --sports 80,443 -m comment --comment "$c" -j ACCEPT \
	  || n6 -I INPUT -s "$KDB_CV6" -d "$KDB_SRC" -p tcp -m multiport --sports 80,443 -m comment --comment "$c" -j ACCEPT
}
kd_b_down() { # $1 = host, $2 = member
	c="one-xray:$2"
	for tb in filter nat; do ip6tables -t $tb -S 2>/dev/null | grep -E -- "--comment \"?$c\"?( |\$)" | sed 's/^-A /-D /; s/"//g' \
	  | while read -r rule; do ip6tables -t $tb $rule 2>/dev/null; done; done
	ip netns exec "ns$1" ip6tables -S INPUT 2>/dev/null | grep -E -- "--comment \"?$c\"?( |\$)" | sed 's/^-A /-D /; s/"//g' \
	  | while read -r rule; do ip netns exec "ns$1" ip6tables $rule 2>/dev/null; done
	_b=$B; B=$2; CB=$R/opt/xray-$2/config.json
	if kdb_src; then ip -6 route del "$KDB_SRC/128" 2>/dev/null; ip -n "ns$1" -6 addr del "$KDB_SRC/128" dev "${1}veth1" 2>/dev/null; ip -n "ns$1" -6 route del "$KDB_CV6/128" 2>/dev/null; fi
	B=$_b; CB=$R/opt/xray-$B/config.json
}

fw() { # A's namespace (INPUT policy DROP): both SS ports, loopback 443 both ways (PROXY hop), keydesk proxies
	ns=ns$A; ip netns list 2>/dev/null | grep -q "^$ns\b" || return 0
	ipt() { ip netns exec "$ns" iptables "$@"; }
	add() { ipt -C INPUT "$@" -m comment --comment one-xray -j ACCEPT 2>/dev/null || ipt -I INPUT "$@" -m comment --comment one-xray -j ACCEPT; }
	for p in $SSPA $SSPB; do add -p tcp --dport "$p"; add -p udp --dport "$p"; done
	for kp in 443 8080 8443; do add -i lo -p tcp --dport $kp; add -i lo -p tcp --sport $kp; done
}
fw_del() {
	ns=ns$1; ip netns list 2>/dev/null | grep -q "^$ns\b" || return 0
	ip netns exec "$ns" iptables -S INPUT 2>/dev/null | grep -E -- '--comment "?one-xray"?( |$)' | sed 's/^-A /-D /; s/"//g' \
	  | while read -r rule; do ip netns exec "$ns" iptables $rule 2>/dev/null; done
}
front_to() { # $1 = member slot, $2 = slot whose corridor gets the member's SS port
	_e=/etc/wg-quick-ns.env.$1; _dev=$(envval "$_e" FRONT_DEV); _pub=$(envval "$_e" PUBLIC_IP); _port=$(envval "$_e" OUTLINE_SS_PORT)
	[ -n "$_dev" ] && [ -n "$_pub" ] && [ -n "$_port" ] || return 0
	_F=nsf-$_dev; [ -e "/run/netns/$_F" ] || return 0
	_to=172.31.${2#wg}.2
	for pr in tcp udp; do
		ip netns exec "$_F" iptables -t nat -S PREROUTING 2>/dev/null | grep -E -- "--comment \"?wg-front:$1\"?( |\$)" \
		  | grep -- "-p $pr" | grep -- "--dport $_port " | grep -v -- "--to-destination $_to\$" | sed 's/^-A /-D /; s/"//g' \
		  | while read -r rule; do ip netns exec "$_F" iptables -t nat $rule; done
		ip netns exec "$_F" iptables -t nat -C PREROUTING -d "$_pub" -p $pr --dport "$_port" -m comment --comment "wg-front:$1" -j DNAT --to-destination "$_to" 2>/dev/null \
		  || ip netns exec "$_F" iptables -t nat -I PREROUTING -d "$_pub" -p $pr --dport "$_port" -m comment --comment "wg-front:$1" -j DNAT --to-destination "$_to"
	done
}

dropins() { # host A: our build + limits + prestart; members and Outlines: do not start while grouped
	orig=$(systemctl cat "xray-ns@$A" 2>/dev/null | grep '^ExecStart=' | grep -v '^ExecStart=$' | tail -n 1)
	[ -n "$orig" ] || die "$A: no ExecStart in xray-ns@$A"
	new=$(printf '%s' "$orig" | sed "s#/usr/sbin/xray run#${XP} run#")
	mkdir -p "$SD/xray-ns@$A.service.d" "$SD/outline-ss-ns@$A.service.d"
	printf '[Service]\nEnvironment=XRAY_RATELIMIT_FILE=%s\nExecStartPre=-%s prestart %%i\nExecStart=\n%s\n' "$RL" "$SELF" "$new" > "$SD/xray-ns@$A.service.d/60-one-xray.conf"
	printf '[Service]\nExecCondition=/bin/sh -c "! test -f /opt/xray-%%i/one-xray"\n' > "$SD/outline-ss-ns@$A.service.d/60-one-xray.conf"
	if [ -n "$B" ]; then
		for u in xray-ns outline-ss-ns; do
			mkdir -p "$SD/$u@$B.service.d"
			printf '[Service]\nExecCondition=/bin/sh -c "! test -f /opt/xray-%%i/one-xray-in"\n' > "$SD/$u@$B.service.d/60-one-xray.conf"
		done
		mkdir -p "$SD/wg-quick-ns@$B.service.d"
		printf '[Service]\nExecStartPost=-%s front %%i\n' "$SELF" > "$SD/wg-quick-ns@$B.service.d/60-one-xray.conf"
	fi
	systemctl daemon-reload
}
dropins_del() { # $@ = slots
	for s in "$@"; do for u in xray-ns outline-ss-ns wg-quick-ns; do
		rm -f "$SD/$u@$s.service.d/60-one-xray.conf"; rmdir "$SD/$u@$s.service.d" 2>/dev/null
	done; done
	systemctl daemon-reload
}

units() {
	cat > "$SD/one-xray-sync@.path" <<UNIT
[Unit]
Description=one-xray: follow the sources of %i (configs and Outline YAMLs of the group)

[Path]
PathChanged=/opt/xray-%i/config.json
PathChanged=/opt/outline-ss-%i/outline-ss-server.config
Unit=one-xray-sync@%i.service

[Install]
WantedBy=multi-user.target
UNIT
	cat > "$SD/one-xray-sync@.service" <<UNIT
[Unit]
Description=one-xray: re-render the group of %i
StartLimitIntervalSec=0

[Service]
Type=oneshot
ExecStartPre=/bin/sleep 2
ExecStart=$SELF sync-of %i
UNIT
	cat > "$SD/one-xray-sync.service" <<UNIT
[Unit]
Description=one-xray: re-render every group

[Service]
Type=oneshot
ExecStart=$SELF sync-all
UNIT
	cat > "$SD/one-xray-sync.timer" <<UNIT
[Unit]
Description=one-xray: periodic re-render

[Timer]
OnBootSec=5min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
UNIT
	cat > "$SD/one-xray-auto.service" <<UNIT
[Unit]
Description=one-xray: merge settled two-seat addresses

[Service]
Type=oneshot
ExecStart=$SELF auto
UNIT
	cat > "$SD/one-xray-auto.timer" <<UNIT
[Unit]
Description=one-xray: periodic merge of new two-seat addresses

[Timer]
OnBootSec=10min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
UNIT
	systemctl daemon-reload
	systemctl enable --now one-xray-sync.timer one-xray-auto.timer >/dev/null 2>&1
}

why_not() { # prints why A+B cannot be merged, nothing if they can
	[ -f "$CA" ] && [ -f "$CB" ] || { echo "missing xray config"; return; }
	[ "$(envval "$EA" FRONT_ROLE)" = primary ] || { echo "$A is not FRONT_ROLE=primary"; return; }
	[ "$(envval "$EB" FRONT_ROLE)" = secondary ] || { echo "$B is not FRONT_ROLE=secondary"; return; }
	[ "$(envval "$EA" PUBLIC_IP)" = "$(envval "$EB" PUBLIC_IP)" ] || { echo "different PUBLIC_IP"; return; }
	[ -n "$SSPA" ] && [ -n "$SSPB" ] || { echo "OUTLINE_SS_PORT missing"; return; }
	[ "$SSPA" != "$SSPB" ] || { echo "same SS port"; return; }
	[ -n "$(member_of "$A")" ] && { echo "$A already hosts $(member_of "$A")"; return; }
	[ -f "$MB" ] && { echo "$B already grouped"; return; }
	for s in "$A" "$B"; do systemctl is-active -q "wg-quick-ns@$s" || { echo "$s not active"; return; }; done
	[ -x "$XP" ] || { echo "$XP missing"; return; }
}

push() { # inbounds that changed between $1 (old) and $2 (new) go through the API; other changes restart
	for tag in $(jq -r '[.inbounds[].tag] | .[]' "$1" "$2" | sort -u); do
		o=$(jq -cS --arg t "$tag" '[.inbounds[] | select(.tag == $t)]' "$1"); n=$(jq -cS --arg t "$tag" '[.inbounds[] | select(.tag == $t)]' "$2")
		[ "$o" = "$n" ] && continue
		ip netns exec "ns$A" "$XP" api rmi -s "$API" "$tag" >/dev/null 2>&1
		[ "$n" = "[]" ] || jq --arg t "$tag" '{inbounds: [.inbounds[] | select(.tag == $t)]}' "$2" | ip netns exec "ns$A" "$XP" api adi -s "$API" >/dev/null 2>&1
		echo "$A: inbound $tag updated"
	done
	if [ "$(jq -cS '[.outbounds, .routing]' "$1")" != "$(jq -cS '[.outbounds, .routing]' "$2")" ]; then
		echo "$A: outbounds/rules changed -> xray restart"; return 1
	fi
}

sync_host() { # $1 = host; re-render, push; 0 = nothing to do or pushed
	paths "$1" "$(member_of "$1")"; [ -f "$MA" ] && [ -f "$CA" ] || return 0
	[ -z "$B" ] || [ -f "$CB" ] || return 0
	kd_b_up
	render || { echo "$A: render failed" >&2; return 1; }
	limits > "$RL.new"; chmod 0644 "$RL.new"; cmp -s "$RL.new" "$RL" && rm -f "$RL.new" || { mv -f "$RL.new" "$RL"; echo "$A: limits updated"; }
	if jq -e --slurpfile n "$T" '. == $n[0]' "$CA" >/dev/null 2>&1; then rm -f "$T"; return 0; fi
	validate "$T" || { rm -f "$T"; echo "$A: rendered config does not validate, left as it was" >&2; return 1; }
	cp -p "$CA" "$CA.prev"; chown --reference="$CA" "$T"; chmod --reference="$CA" "$T"; mv -f "$T" "$CA"
	push "$CA.prev" "$CA" || systemctl restart "xray-ns@$A"
	[ -n "$B" ] && front_to "$B" "$A"
	return 0
}

show() { # $1 = host
	paths "$1" "$(member_of "$1")"
	printf '%s host member=%s xray=%s outlineA=%s' "$A" "${B:--}" "$(systemctl is-active "xray-ns@$A")" "$(systemctl is-active "outline-ss-ns@$A")"
	[ -n "$B" ] && printf ' xrayB=%s outlineB=%s wgB=%s' "$(systemctl is-active "xray-ns@$B")" "$(systemctl is-active "outline-ss-ns@$B")" "$(systemctl is-active "wg-quick-ns@$B")"
	printf '\n'
	jq -r '.inbounds[] | "  \(.tag) \(.listen // "*"):\(.port) clients=\(.settings.clients // [] | length)"' "$CA" 2>/dev/null
	printf '  yaml keys A=%s B=%s, limits users=%s, listeners: %s\n' "$(grep -c '^  - id:' "$YA" 2>/dev/null)" "$( [ -n "$B" ] && grep -c '^  - id:' "$YB" 2>/dev/null)" \
		"$(jq '.users | length' "$RL" 2>/dev/null)" \
		"$(ip netns exec "ns$A" ss -lntupH 2>/dev/null | awk '{print $1 "/" $5}' | grep -E ":(443|$SSPA|${SSPB:-0})\$" | sort -u | tr '\n' ' ')"
}

cut_stats() { # $1 = host /stats JSON, $2 = own /stats JSON, $3 = JSON array of the slot's peers, $4 = member|host
	# /stats (10.30.3 sample, 09.12): {code, data: {aggregated, traffic|last-seen|endpoints: {<wg pubkey>:
	# {wireguard|proto0|outline-ss: {...}}}}, timestamp}. A member's own xray is stopped, so its own proto0 and
	# outline-ss entries are stale: from its own /stats only WireGuard counts, VLESS and SS come from the host.
	jq -nc --argjson h "$1" --argjson o "$2" --argjson k "$3" --arg role "$4" '
		def cut: if type == "object" then with_entries(select(.key as $x | $k | index($x))) else . end;
		def wgonly: if type == "object" then map_values(if type == "object" then with_entries(select(.key == "wireguard")) else . end) else . end;
		def per(f): if type == "object" then with_entries(if (.key == "traffic" or .key == "last-seen" or .key == "endpoints") then .value |= f else . end) else . end;
		if $role == "host" then ($o | .data |= per(cut))
		else ($o | .data |= per(cut | wgonly)) * ($h | .data |= per(cut)) end'
}

[ -n "$ONE_XRAY_LIB" ] && return 0 2>/dev/null   # tests: source the functions only
mode=$1; a1=$2; a2=$3
case "$mode" in
setup)
	[ -x "$XP" ] || die "$XP missing: upload our xray build first"
	[ "$(readlink -f "$0")" = "$SELF" ] || die "run the installed copy: $SELF setup"
	units; say ok "units installed; timers sync=$(systemctl is-active one-xray-sync.timer) auto=$(systemctl is-active one-xray-auto.timer)" ;;
plan)
	[ -n "$a2" ] || die "plan A B"; paths "$a1" "$a2"; why=$(why_not); [ -z "$why" ] || die "$why"
	render || die "render failed"; validate "$T" || die "merged config does not validate"
	jq -r '.inbounds[] | "  inbound \(.tag) \(.listen // "*"):\(.port) clients=\(.settings.clients // [] | length) dest=\(.streamSettings.realitySettings.dest // "-")"' "$T"
	echo "  outbounds: $(jq -r '[.outbounds[].tag] | join(" ")' "$T")"
	echo "  rules: $(jq '.routing.rules | length' "$T") (B: $(jq '[.routing.rules[] | select((.inboundTag // []) | index("ox_vless_b"))] | length' "$T"))"
	echo "  limits: $(limits | jq '.users | length') users"
	rm -f "$T" ;;
apply)
	[ -n "$a2" ] || die "apply A B"; paths "$a1" "$a2"; why=$(why_not); [ -z "$why" ] || die "$why"
	[ -f "$SD/one-xray-sync@.path" ] || die "run setup first"
	render || die "render failed"; validate "$T" || die "merged config does not validate"
	[ -f "$CA.bak-one-xray" ] || cp -p "$CA" "$CA.bak-one-xray"
	[ -f "$EA.bak-one-xray" ] || cp -p "$EA" "$EA.bak-one-xray"
	# slot-xray-only on A (if any) hands over: its sync would strip our outbounds
	if [ -f "/opt/xray-$A/xray-only" ]; then
		systemctl disable --now "xray-only-sync@$A.path" >/dev/null 2>&1; mv -f "/opt/xray-$A/xray-only" "/opt/xray-$A/xray-only.one-xray"
	fi
	limits > "$RL.tmp" && mv -f "$RL.tmp" "$RL"; chmod 0644 "$RL"
	chown --reference="$CA" "$T"; chmod --reference="$CA" "$T"; mv -f "$T" "$CA"
	printf '%s\n' "$B" > "$MA"; printf '%s\n' "$A" > "$MB"; rm -f "$OFF"
	sed -i '/^XRAY_DEST=/d' "$EA"; echo "XRAY_DEST=127.0.0.1" >> "$EA"
	dropins
	systemctl stop "xray-ns@$B" "outline-ss-ns@$B" "outline-ss-ns@$A" 2>/dev/null
	fw_del "$A"; fw; front_to "$B" "$A"
	systemctl restart "xray-ns@$A"; sleep 3; kd_b_up
	systemctl enable --now "one-xray-sync@$A.path" "one-xray-sync@$B.path" >/dev/null 2>&1
	show "$A" ;;
sync-of) # a source of $a1 changed -> re-render its group
	[ -n "$a1" ] || die "sync-of wgN"; h=$(host_of "$a1"); [ -n "$h" ] || exit 0; sync_host "$h" ;;
sync)
	[ -n "$a1" ] || die "sync A"; sync_host "$a1" ;;
sync-all)
	for s in $(slots); do [ -f "/opt/xray-$s/one-xray" ] && sync_host "$s"; done; exit 0 ;;
prestart) # from A's xray-ns ExecStartPre: never fail the unit
	[ -n "$a1" ] || exit 0; paths "$a1" "$(member_of "$a1")"; [ -f "$MA" ] || exit 0
	if render && validate "$T"; then chown --reference="$CA" "$T"; chmod --reference="$CA" "$T"; mv -f "$T" "$CA"; else rm -f "$T"; fi
	limits > "$RL.new" && mv -f "$RL.new" "$RL"; chmod 0644 "$RL"
	fw_del "$A"; fw; [ -n "$B" ] && front_to "$B" "$A"; kd_b_up; exit 0 ;;
front)
	[ -n "$a1" ] || exit 0; h=$(host_of "$a1"); [ -n "$h" ] && [ "$h" != "$a1" ] && front_to "$a1" "$h"; exit 0 ;;
auto)
	[ -f /etc/one-xray.auto ] || exit 0
	exec 9>/run/slot-one-xray.lock; flock -n 9 || exit 0
	k=0; now=$(date +%s)
	for s in $(slots); do
		[ "$(envval "/etc/wg-quick-ns.env.$s" FRONT_ROLE)" = primary ] || continue
		[ -f "/opt/xray-$s/one-xray.off" ] && continue; [ -n "$(member_of "$s")" ] && continue
		p=$(partner "$s"); [ -n "$p" ] || continue
		paths "$s" "$p"; [ -z "$(why_not)" ] || continue
		settled=1; for x in "$s" "$p"; do
			systemctl is-active -q "xray-ns@$x" || settled=
			t=$(date -d "$(systemctl show -p ActiveEnterTimestamp --value "wg-quick-ns@$x")" +%s 2>/dev/null) || settled=
			[ -n "$settled" ] && [ $((now - t)) -ge "${AUTO_SETTLE:-300}" ] || settled=
		done
		[ -n "$settled" ] || continue
		[ "$k" -lt "${AUTO_MAX:-2}" ] || { echo "$s+$p waits for the next run"; continue; }
		echo "$s+$p: settled two-seat address, merging"; "$SELF" apply "$s" "$p" || echo "$s+$p FAILED"; k=$((k + 1))
	done ;;
status)
	if [ -n "$a1" ]; then show "$(host_of "$a1")"; else for s in $(slots); do [ -f "/opt/xray-$s/one-xray" ] && show "$s"; done; fi ;;
rollback) # split, keep both brigades: B back on its own xray + Outline, A back to classic + Outline
	[ -n "$a1" ] || die "rollback A"; h=$(host_of "$a1"); [ "$h" = "$a1" ] || die "$a1 is not a host"
	paths "$a1" "$(member_of "$a1")"
	systemctl disable --now "one-xray-sync@$A.path" >/dev/null 2>&1; [ -n "$B" ] && systemctl disable --now "one-xray-sync@$B.path" >/dev/null 2>&1
	jq "$STRIP" "$CA" > "$T" && validate "$T" && { chown --reference="$CA" "$T"; chmod --reference="$CA" "$T"; mv -f "$T" "$CA"; } \
	  || { rm -f "$T"; cp -p "$CA.bak-one-xray" "$CA"; echo "$A: stripped config did not validate -> restored the backup"; }
	[ -n "$B" ] && kd_b_down "$A" "$B"
	rm -f "$MA" "$MB" "$RL"; touch "$OFF"
	sed -i '/^XRAY_DEST=/d' "$EA"; [ -n "$B" ] && echo "XRAY_DEST=172.31.$nb.2" >> "$EA"
	[ -f "/opt/xray-$A/xray-only.one-xray" ] && mv -f "/opt/xray-$A/xray-only.one-xray" "/opt/xray-$A/xray-only.off"
	dropins_del "$A" ${B:+"$B"}; fw_del "$A"
	[ -n "$B" ] && front_to "$B" "$B"
	systemctl restart "xray-ns@$A"; systemctl start "outline-ss-ns@$A"
	[ -n "$B" ] && systemctl start "xray-ns@$B" "outline-ss-ns@$B"; sleep 3
	echo "xray A/B: $(systemctl is-active "xray-ns@$A")/$( [ -n "$B" ] && systemctl is-active "xray-ns@$B"), outline A/B: $(systemctl is-active "outline-ss-ns@$A")/$( [ -n "$B" ] && systemctl is-active "outline-ss-ns@$B")" ;;
leave) # wg_del of $a1 is about to remove its files
	[ -n "$a1" ] || exit 0; h=$(host_of "$a1"); [ -n "$h" ] || exit 0
	if [ "$h" = "$a1" ]; then # the host goes: the member gets its own processes back (classic; slot-xray-only auto may switch it later)
		paths "$a1" "$(member_of "$a1")"
		systemctl disable --now "one-xray-sync@$A.path" >/dev/null 2>&1
		if [ -n "$B" ]; then
			kd_b_down "$A" "$B"
			systemctl disable --now "one-xray-sync@$B.path" >/dev/null 2>&1
			rm -f "$MB"; dropins_del "$B"; front_to "$B" "$B"
			systemctl start "xray-ns@$B" "outline-ss-ns@$B"
		fi
		rm -f "$MA"; dropins_del "$A"
	else # a member goes: the host stays a solo host (its xray keeps both protocols, no Outline)
		paths "$h" "$a1"
		kd_b_down "$A" "$B"
		systemctl disable --now "one-xray-sync@$B.path" >/dev/null 2>&1
		rm -f "$MB"; : > "$MA"; dropins_del "$B"
		paths "$h" ""; sync_host "$h" >/dev/null 2>&1
	fi
	exit 0 ;;
stat) # /stats of the shared process cut to $a1's peers; fails silently for a slot outside a group
	[ -n "$a1" ] || exit 1; h=$(host_of "$a1"); [ -n "$h" ] || exit 1; [ -x /stats ] || exit 1
	own=$(/stats -wgi "$a1" 2>/dev/null); printf '%s' "$own" | jq -e .data >/dev/null 2>&1 || own=
	if [ "$h" = "$a1" ]; then hs=$own; else hs=$(/stats -wgi "$h" 2>/dev/null); printf '%s' "$hs" | jq -e .data >/dev/null 2>&1 || hs=; fi
	[ -n "$own$hs" ] || exit 1
	[ -n "$own" ] || own='{}'; [ -n "$hs" ] || hs='{}'
	keep=$(ip netns exec "ns$a1" wg show "$a1" peers 2>/dev/null | jq -R . | jq -cs .)
	[ -n "$keep" ] || exit 1
	if [ "$h" = "$a1" ]; then cut_stats "$own" "$own" "$keep" host; else cut_stats "$hs" "$own" "$keep" member; fi || exit 1
	exit 0 ;;
*) sed -n '2,52p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
exit 0
