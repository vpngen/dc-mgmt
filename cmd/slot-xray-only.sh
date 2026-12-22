#!/bin/sh
# slot-xray-only.sh -- one xray per brigade: the slot's xray serves VLESS AND Shadowsocks, Outline stops.
#
# For a brigade ALONE on its address (no second seat, no XRAY_DEST). Users keep their keys: the ss://
# key reaches the same port with the same password and method (chacha20-ietf-poly1305), now answered
# by an xray shadowsocks inbound; email = the user's WG public key (standard base64), the same id as
# their VLESS client, so per-user rules, stats and the keydesk rules cover both protocols.
#
# What stays as it is: wg-mng (peer_add/peer_del/bw_set still write the Outline YAML), the Outline
# package and units, the xray unit file. Everything this tool adds is a NEW file:
#   /opt/xray-wgN/xray-only                marker; wg_del removes /opt/xray-wgN, so a brigade created
#                                          later on the same slot is a classic one again
#   /opt/xray-wgN/ratelimit.json           per-user SS limits (from the YAML), read by our xray build
#   /opt/xray-wgN/config.json.bak-xray-only  the config before the first apply
#   /etc/systemd/system/outline-ss-ns@wgN.service.d/50-xray-only.conf   Outline does not start while
#                                          the marker exists (ExecCondition)
#   /etc/systemd/system/xray-ns@wgN.service.d/50-xray-only.conf  our build /opt/xray-p0/xray
#                                          (25.5.16 + p0-ratelimit), XRAY_RATELIMIT_FILE, firewall
#   /etc/systemd/system/xray-only-sync@.path/.service   the YAML changed (new user, deleted user,
#                                          new limit) → SS clients and limits follow, no restart
#   /etc/systemd/system/xray-only-sync.timer/.service   every 5 min: the same for every slot, in case
#                                          an inotify event was missed
#   /etc/systemd/system/xray-only-auto.timer/.service   every 5 min: `auto` (below)
#   /opt/xray-wgN/xray-only.off            left by rollback: `auto` never switches this slot again;
#                                          an explicit `apply` removes it
#   /etc/slot-xray-only.ramp               (optional, per endpoint) RAMP for arriving brigades: every slot
#                                          switched by `apply` while this file exists gets
#   /opt/xray-wgN/ramp.start               (epoch of the switch) and its per-user limit grows from STEP_KBIT
#                                          by STEP_KBIT every STEP_MIN minutes up to MAX_KBIT, then the file is
#                                          removed and the standard limits return. During the ramp the limit
#                                          covers VLESS (vless_tls) too, not only SS. File content (17.12,
#                                          server07, 68 -> 07 moves): STEP_KBIT=1024 STEP_MIN=20 MAX_KBIT=10240
#   /etc/systemd/system/xray-only-ramp.timer/.service   every 2 min: `ramp-tick` (installed by `ramp-setup`)
#
# Install once per endpoint (root):  install -m 0755 slot-xray-only.sh /usr/local/sbin/slot-xray-only
#                                    slot-xray-only setup        (units; needs /opt/xray-p0/xray)
#   slot-xray-only plan wgN          builds and validates the config, prints it; changes nothing
#   slot-xray-only apply wgN         switch the slot (xray restarts: VLESS reconnects for a few seconds)
#   slot-xray-only apply-all [-n]    every slot of this endpoint that can be switched (-n: list only)
#   slot-xray-only auto              (the timer) switch every classic slot whose brigade has settled:
#                                    wg-quick-ns active for AUTO_SETTLE s (300), xray active, no .off
#                                    marker; at most AUTO_MAX (4) per run, so a mass move does not restart
#                                    every xray at once. Until wg-mng builds slots xray-only itself ("0003")
#                                    this replaces the manual apply-all after every arrival.
#   slot-xray-only sync wgN          SS clients + limits from the YAML into the running xray (rmi/adi)
#   slot-xray-only sync-all          the same for every switched slot
#   slot-xray-only status [wgN]      per slot: mode, units, SS clients in xray vs YAML, listeners
#   slot-xray-only rollback wgN      back to xray + Outline (config restored, Outline started); leaves
#                                    xray-only.off so `auto` does not switch it back
#   slot-xray-only which <ip>        the slot whose env carries this address (public or own)
#   slot-xray-only ssstats wgN [n]   the last n (3) SS keys of the YAML: xray's own counters and what
#                                    /stats (keydesk statistics) reports for them -- SS traffic must show up
#   slot-xray-only fw wgN            (units) INPUT rules in the slot namespace; no-op without marker
#   slot-xray-only ramp-setup        install the ramp timer (the ramp itself needs /etc/slot-xray-only.ramp)
#   slot-xray-only ramp-tick         (the timer) recompute the limits of every ramping slot, end finished ramps
#   slot-xray-only ramp-start wgN    start a ramp on an already switched slot by hand
XP=${XP:-/opt/xray-p0/xray}
API=127.0.0.1:10444
SELF=/usr/local/sbin/slot-xray-only
die() { echo "slot-xray-only: $*" >&2; exit 1; }
say() { echo "[$1] $2"; }

paths() { # $1 = wgN
	n=$1; C=/opt/xray-$n/config.json; E=/etc/wg-quick-ns.env.$n; Y=/opt/outline-ss-$n/outline-ss-server.config
	MK=/opt/xray-$n/xray-only; RL=/opt/xray-$n/ratelimit.json; BAK=$C.bak-xray-only; T=/opt/xray-$n/config.xo.json
	DX=/etc/systemd/system/xray-ns@$n.service.d; DO=/etc/systemd/system/outline-ss-ns@$n.service.d
	PORT=$(sed -n 's/^OUTLINE_SS_PORT=//p' "$E" 2>/dev/null | head -n 1)
}
envval() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1; }
RAMPCF=/etc/slot-xray-only.ramp
ramp_cap() { # current ramp cap (kbit) of slot $n, 0 = no ramp or finished
	_s=/opt/xray-$n/ramp.start; [ -f "$_s" ] && [ -f "$RAMPCF" ] || { echo 0; return; }
	_st=$(envval "$RAMPCF" STEP_KBIT); _sm=$(envval "$RAMPCF" STEP_MIN); _mx=$(envval "$RAMPCF" MAX_KBIT)
	_el=$(( ($(date +%s) - $(cat "$_s")) / 60 ))
	_c=$(( (_el / ${_sm:-20} + 1) * ${_st:-1024} ))
	[ "$_c" -lt "${_mx:-10240}" ] && echo "$_c" || echo 0
}

ss_clients() { # outline YAML -> JSON clients[], email = standard base64 of the id (padded)
	[ -f "$1" ] || { echo '[]'; return; }
	awk 'function flush() { if (id != "" && secret != "") { gsub(/-/, "+", id); gsub(/_/, "/", id); while (length(id) % 4) id = id "="; printf "%s{\"method\":\"chacha20-ietf-poly1305\",\"password\":\"%s\",\"email\":\"%s\"}", (n++ ? "," : ""), secret, id }; id = ""; secret = "" }
	     BEGIN { printf "[" } /^  - id:/ { flush(); id = $3; next } /^    secret:/ { secret = $2; next } END { flush(); printf "]" }' "$1"
}
ss_brigadier() { # the Outline key that carries the keydesk "redirect:" block = the brigadier (std base64)
	[ -f "$1" ] || return 0
	awk '/^  - id:/ { id = $3; next } /^    redirect:/ && id != "" { gsub(/-/, "+", id); gsub(/_/, "/", id); while (length(id) % 4) id = id "="; print id; exit }' "$1"
}
ss_limits() { # outline YAML -> ratelimit.json (recv = from the client = up, send = down; bytes/s / 128 = kbit)
	# $2 = ramp cap in kbit (0 = none): every limit capped to it and VLESS limited too
	awk -v cap="${2:-0}" 'function lim(x) { x = int(x / 128); return (cap > 0 && (x == 0 || x > cap)) ? cap : x }
	     function flush() { if (id != "") { gsub(/-/, "+", id); gsub(/_/, "/", id); while (length(id) % 4) id = id "="; printf "%s\n    \"%s\": {\"up_kbit\": %d, \"down_kbit\": %d}", (n++ ? "," : ""), id, lim(rl), lim(sl) }; id = ""; rl = 1310720; sl = 1310720 }
	     BEGIN { d = (cap > 0) ? cap : 10240; printf "{\n  \"inbounds\": [%s],\n  \"default\": {\"up_kbit\": %d, \"down_kbit\": %d},\n  \"users\": {", (cap > 0) ? "\"shadowsocks_aead\", \"vless_tls\"" : "\"shadowsocks_aead\"", d, d; rl = 1310720; sl = 1310720 }
	     /^  - id:/ { flush(); id = $3; next } /^    recv_limit:/ { rl = $2; next } /^    send_limit:/ { sl = $2; next }
	     END { flush(); printf "\n  }\n}\n" }' "$1"
}
kdip() { grep -h -o '"[0-9.]*:80 to 100.125.255.255:8080"' "$1" 2>/dev/null | head -n 1 | tr -d '"' | cut -d: -f1; }

# The slot's config.json stays the source of truth for VLESS (wg-mng edits it in place); render takes it,
# drops what an earlier render added (inbound shadowsocks_aead, outbounds kdproxy*, rules xo-*) and adds
# them again from the YAML, and turns wg-mng's "vpn.works" keydesk rules into "full:vpn.works" (F38), so a
# newly switched VIP slot shows the VIP key. ivCheck: a replayed SS handshake is refused (a prober that
# replays a recorded connection gets nothing; Outline had this as --replay_history). `sync` swaps the SS
# inbound through the API, so already switched slots pick it up within 5 min without an xray restart.
# /opt/xray-wgN/ivcheck.off (15.12): ivCheck false for this slot. xray builds one replay bloom filter PER SS USER
# at load (~3.6 MB each, idle or not; measured 2.5 MB RSS per key = ~70 % of xray memory on server 5), so on a
# memory-tight host the replay protection is traded for RAM until our xray build allocates it lazily.
# Remove the file and `sync wgN` to get it back.
# Idempotent.
render() { # $1 = source config, $2 = output
	SSC=$(ss_clients "$Y"); SSB=$(ss_brigadier "$Y"); KD=$(kdip "$Y"); KD=${KD:-167.235.19.231}
	IVC=1; [ -f "/opt/xray-$n/ivcheck.off" ] && IVC=0
	jq --argjson ss "$SSC" --arg port "${PORT:-0}" --arg brig "$SSB" --arg kdip "$KD" --arg ivc "$IVC" '
	(.inbounds[] | select(.tag == "vless_tls")) as $va
	| .inbounds = ([.inbounds[] | select(.tag != "shadowsocks_aead")]
	    + (if ($ss | length) > 0 and ($port | tonumber) > 0 then [{tag: "shadowsocks_aead", listen: "0.0.0.0", port: ($port | tonumber),
	         protocol: "shadowsocks", settings: {clients: $ss, network: "tcp,udp", ivCheck: ($ivc == "1")},
	         sniffing: ($va.sniffing // {enabled: true, destOverride: ["http", "tls"]})}] else [] end))
	# keydesk for the SS brigadier the way Outline did it: vpn.works by IP, ports 80/443, to the slot
	# keydesk proxies (socat 0.0.0.0:8080/8443, range 100.64.0.0/10 -> dial from 100.124.255.255)
	| .outbounds = ([.outbounds[] | select((.tag // "") | startswith("kdproxy") | not)]
	    + [ {tag: "kdproxy80",  protocol: "freedom", sendThrough: "100.124.255.255", settings: {redirect: "100.124.255.255:8080"}},
	        {tag: "kdproxy443", protocol: "freedom", sendThrough: "100.124.255.255", settings: {redirect: "100.124.255.255:8443"}} ])
	# F38: a plain "vpn.works" is a substring match and sends vip.vpn.works (the VIP key) into the keydesk
	| ([.routing.rules[] | select((.ruleTag // "") | startswith("xo-") | not)]
	   | map(if (.domain // []) == ["vpn.works"] then .domain = ["full:vpn.works"] else . end)
	   | map(if has("user") and ((.inboundTag // []) | index("vless_tls")) and (.outboundTag != "keydesk80" and .outboundTag != "keydesk443")
	         then .inboundTag = ((.inboundTag + ["shadowsocks_aead"]) | unique) else . end)) as $r
	| .routing.rules = ([$r[] | select(has("user") | not)]
	    + (if $brig != "" then [ {type: "field", ruleTag: "xo-kd80",  inboundTag: ["shadowsocks_aead"], user: [$brig], ip: [$kdip], port: "80",  network: "tcp", outboundTag: "kdproxy80"},
	                             {type: "field", ruleTag: "xo-kd443", inboundTag: ["shadowsocks_aead"], user: [$brig], ip: [$kdip], port: "443", network: "tcp", outboundTag: "kdproxy443"} ] else [] end)
	    + [$r[] | select(has("user"))])
	' "$1" > "$2.tmp" || { rm -f "$2.tmp"; return 1; }
	mv -f "$2.tmp" "$2"
}

fw() { # INPUT policy in the slot is DROP: the SS port, and loopback to the keydesk proxies both ways
	ns=ns$n; ip netns list 2>/dev/null | grep -q "^$ns\b" || return 0
	ipt() { ip netns exec "$ns" iptables "$@"; }
	if [ -n "$PORT" ]; then for pr in tcp udp; do
		ipt -C INPUT -p $pr --dport "$PORT" -m comment --comment xray-only -j ACCEPT 2>/dev/null \
		  || ipt -I INPUT -p $pr --dport "$PORT" -m comment --comment xray-only -j ACCEPT; done; fi
	for kp in 8080 8443; do
		ipt -C INPUT -i lo -p tcp --dport $kp -m comment --comment xray-only -j ACCEPT 2>/dev/null || ipt -I INPUT -i lo -p tcp --dport $kp -m comment --comment xray-only -j ACCEPT
		ipt -C INPUT -i lo -p tcp --sport $kp -m comment --comment xray-only -j ACCEPT 2>/dev/null || ipt -I INPUT -i lo -p tcp --sport $kp -m comment --comment xray-only -j ACCEPT
	done
}
fw_del() {
	ns=ns$n; ip netns list 2>/dev/null | grep -q "^$ns\b" || return 0
	ip netns exec "$ns" iptables -S INPUT 2>/dev/null | grep -- '--comment xray-only' | sed 's/^-A /-D /' \
	  | while read -r rule; do eval "ip netns exec $ns iptables $rule" 2>/dev/null; done
}

can_switch() { # prints the reason it cannot, or nothing
	[ -f "$C" ] || { echo "no xray config"; return; }
	[ -f "$E" ] || { echo "no env"; return; }
	[ "$(envval "$E" FRONT_ROLE)" = secondary ] && { echo "secondary seat"; return; }
	[ -n "$(envval "$E" XRAY_DEST)" ] && { echo "shared address (XRAY_DEST set): two brigades, not this tool"; return; }
	[ -n "$PORT" ] || { echo "no OUTLINE_SS_PORT"; return; }
	[ -f "$Y" ] || { echo "no Outline YAML"; return; }
	systemctl is-active -q "wg-quick-ns@$n" || { echo "slot not active"; return; }
}

units() { # the shared units, once per endpoint
	cat > /etc/systemd/system/xray-only-sync@.path <<UNIT
[Unit]
Description=xray-only: follow the Outline YAML of %i

[Path]
PathChanged=/opt/outline-ss-%i/outline-ss-server.config
Unit=xray-only-sync@%i.service

[Install]
WantedBy=multi-user.target
UNIT
	cat > /etc/systemd/system/xray-only-sync@.service <<UNIT
[Unit]
Description=xray-only: SS clients and limits of %i from the Outline YAML
StartLimitIntervalSec=0

[Service]
Type=oneshot
ExecStartPre=/bin/sleep 2
ExecStart=$SELF sync %i
UNIT
	cat > /etc/systemd/system/xray-only-sync.service <<UNIT
[Unit]
Description=xray-only: SS clients and limits of every switched slot

[Service]
Type=oneshot
ExecStart=$SELF sync-all
UNIT
	cat > /etc/systemd/system/xray-only-sync.timer <<UNIT
[Unit]
Description=xray-only: periodic sync of every switched slot

[Timer]
OnBootSec=5min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
UNIT
	cat > /etc/systemd/system/xray-only-auto.service <<UNIT
[Unit]
Description=xray-only: switch classic slots whose brigade has settled

[Service]
Type=oneshot
ExecStart=$SELF auto
UNIT
	cat > /etc/systemd/system/xray-only-auto.timer <<UNIT
[Unit]
Description=xray-only: periodic switch of newly arrived brigades

[Timer]
OnBootSec=10min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
UNIT
	systemctl daemon-reload
	systemctl enable --now xray-only-sync.timer xray-only-auto.timer >/dev/null 2>&1
}

dropins() {
	orig=$(systemctl cat "xray-ns@$n" 2>/dev/null | grep '^ExecStart=' | grep -v '^ExecStart=$' | tail -n 1)
	new=$(printf '%s' "$orig" | sed "s#/usr/sbin/xray run#${XP} run#")
	[ -n "$orig" ] && [ "$new" != "$orig" ] || die "$n: cannot rewrite the unit's ExecStart (already overridden by another drop-in?)"
	mkdir -p "$DX" "$DO"
	printf '[Service]\nEnvironment=XRAY_RATELIMIT_FILE=%s\nExecStartPre=-%s fw %%i\nExecStart=\n%s\n' "$RL" "$SELF" "$new" > "$DX/50-xray-only.conf"
	printf '[Service]\nExecCondition=/bin/sh -c "! test -f /opt/xray-%%i/xray-only"\n' > "$DO/50-xray-only.conf"
	systemctl daemon-reload
}

api_push_ss() { # replace the running SS inbound with the one in $C
	ip netns exec "ns$n" /usr/sbin/xray api rmi -s "$API" shadowsocks_aead >/dev/null 2>&1
	jq '{inbounds: [.inbounds[] | select(.tag == "shadowsocks_aead")]}' "$C" \
	  | ip netns exec "ns$n" /usr/sbin/xray api adi -s "$API" >/dev/null 2>&1
}
api_push_rules() { # our two keydesk rules (appended; they match only the SS brigadier -> order is harmless)
	ip netns exec "ns$n" /usr/sbin/xray api rmrules -s "$API" xo-kd80 xo-kd443 >/dev/null 2>&1
	jq '{routing: {rules: [.routing.rules[] | select((.ruleTag // "") | startswith("xo-"))]}}' "$C" \
	  | ip netns exec "ns$n" /usr/sbin/xray api adrules -s "$API" >/dev/null 2>&1
}

xpid() { pgrep -x xray -a | grep -- "/opt/xray-$n/" | cut -d' ' -f1 | head -n 1; }
show() {
	_p=$(xpid)
	printf '%s mode=%s wg=%s xray=%s outline=%s sync=%s exe=%s ss_xray=%s ss_yaml=%s port=%s ramp=%s listen=%s\n' "$n" \
		"$( [ -f "$MK" ] && echo xray-only || echo classic )" "$(systemctl is-active "wg-quick-ns@$n")" \
		"$(systemctl is-active "xray-ns@$n")" "$(systemctl is-active "outline-ss-ns@$n")" \
		"$(systemctl is-active "xray-only-sync@$n.path")" "$( [ -n "$_p" ] && readlink "/proc/$_p/exe" || echo -)" \
		"$(jq '[.inbounds[] | select(.tag == "shadowsocks_aead") | .settings.clients[]] | length' "$C" 2>/dev/null)" \
		"$(grep -c '^  - id:' "$Y" 2>/dev/null)" "${PORT:--}" "$( [ -f "/opt/xray-$n/ramp.start" ] && echo "$(ramp_cap)k" || echo -)" \
		"$(ip netns exec "ns$n" ss -lntupH 2>/dev/null | awk -v p=":$PORT" '$5 ~ p"$" {split($NF, a, "\""); print $1 "/" a[2]}' | sort -u | tr '\n' ' ')"
}

slots() { ls /etc/wg-quick-ns.env.wg* 2>/dev/null | sed 's#.*/wg-quick-ns.env.##' | sort -V; }

mode=$1; n=$2
case "$mode" in
setup)
	[ -x "$XP" ] || die "$XP missing: upload our xray build first"
	[ "$(readlink -f "$0")" = "$SELF" ] || die "run the installed copy: $SELF setup"
	"$XP" version | head -n 1; setcap CAP_NET_BIND_SERVICE=+eip "$XP"; units
	say ok "units installed; timers sync=$(systemctl is-active xray-only-sync.timer) auto=$(systemctl is-active xray-only-auto.timer)" ;;
plan)
	[ -n "$n" ] || die "plan wgN"; paths "$n"; why=$(can_switch); [ -z "$why" ] || die "$n: $why"
	render "$C" "$T" || die "$n: render failed"
	"$XP" run -test -config "$T" 2>&1 | tail -n 1
	jq -r '.inbounds[] | "  inbound \(.tag) \(.listen // "*"):\(.port) clients=\(.settings.clients // [] | length)"' "$T"
	jq -r '"  rules: \(.routing.rules | length), keydesk-for-SS: \([.routing.rules[] | select((.ruleTag // "") | startswith("xo-")) | .user[0]] | unique | join(","))"' "$T"
	echo "  yaml keys: $(grep -c '^  - id:' "$Y"), limits: $(ss_limits "$Y" | grep -c kbit) entries"
	rm -f "$T" ;;
apply)
	[ -n "$n" ] || die "apply wgN"; paths "$n"; why=$(can_switch); [ -z "$why" ] || die "$n: $why"
	[ -x "$XP" ] || die "$XP missing"; [ -f /etc/systemd/system/xray-only-sync@.path ] || die "run setup first"
	render "$C" "$T" || die "$n: render failed"
	"$XP" run -test -config "$T" >/dev/null 2>&1 || { "$XP" run -test -config "$T" 2>&1 | tail -n 3; die "$n: config does not validate"; }
	[ -f "$BAK" ] || cp -p "$C" "$BAK"
	[ -f "$RAMPCF" ] && [ ! -f "/opt/xray-$n/ramp.start" ] && date +%s > "/opt/xray-$n/ramp.start"
	ss_limits "$Y" "$(ramp_cap)" > "$RL.tmp" && mv -f "$RL.tmp" "$RL"; chmod 0644 "$RL"
	chown --reference="$C" "$T"; chmod --reference="$C" "$T"; mv -f "$T" "$C"
	rm -f "/opt/xray-$n/xray-only.off"; touch "$MK"
	dropins
	systemctl stop "outline-ss-ns@$n"
	fw
	systemctl restart "xray-ns@$n"; sleep 3
	systemctl enable --now "xray-only-sync@$n.path" >/dev/null 2>&1
	show ;;
apply-all)
	for s in $(slots); do
		paths "$s"; [ -f "$MK" ] && { echo "$s already xray-only"; continue; }
		why=$(can_switch); if [ -n "$why" ]; then echo "$s skip: $why"; continue; fi
		if [ "$3" = "-n" ] || [ "$2" = "-n" ]; then echo "$s would switch (port $PORT, $(grep -c '^  - id:' "$Y") keys)"; continue; fi
		"$SELF" apply "$s" || echo "$s FAILED"
	done ;;
auto)
	exec 9>/run/slot-xray-only.lock; flock -n 9 || exit 0
	k=0; now=$(date +%s)
	for s in $(slots); do
		paths "$s"; [ -f "$MK" ] && continue; [ -f "/opt/xray-$s/xray-only.off" ] && continue
		[ -z "$(can_switch)" ] || continue
		systemctl is-active -q "xray-ns@$s" || continue
		t=$(date -d "$(systemctl show -p ActiveEnterTimestamp --value "wg-quick-ns@$s")" +%s 2>/dev/null) || continue
		[ $((now - t)) -ge "${AUTO_SETTLE:-300}" ] || continue
		[ "$k" -lt "${AUTO_MAX:-4}" ] || { echo "$s waits for the next run (AUTO_MAX ${AUTO_MAX:-4})"; continue; }
		echo "$s: classic slot with a settled brigade, switching"
		"$SELF" apply "$s" || echo "$s FAILED"
		k=$((k + 1))
	done ;;
sync)
	[ -n "$n" ] || die "sync wgN"; paths "$n"; [ -f "$MK" ] || exit 0; [ -f "$C" ] && [ -f "$Y" ] || exit 0
	render "$C" "$T" || die "$n: render failed"
	old_ss=$(jq -cS '[.inbounds[] | select(.tag == "shadowsocks_aead")]' "$C"); new_ss=$(jq -cS '[.inbounds[] | select(.tag == "shadowsocks_aead")]' "$T")
	old_r=$(jq -cS '[.routing.rules[] | select((.ruleTag // "") | startswith("xo-"))]' "$C"); new_r=$(jq -cS '[.routing.rules[] | select((.ruleTag // "") | startswith("xo-"))]' "$T")
	ss_limits "$Y" "$(ramp_cap)" > "$RL.new"; chmod 0644 "$RL.new"
	if cmp -s "$RL.new" "$RL"; then rm -f "$RL.new"; else mv -f "$RL.new" "$RL"; echo "$n: limits updated"; fi
	if [ "$old_ss" = "$new_ss" ] && [ "$old_r" = "$new_r" ]; then rm -f "$T"; exit 0; fi
	"$XP" run -test -config "$T" >/dev/null 2>&1 || { rm -f "$T"; die "$n: rendered config does not validate, left as it was"; }
	chown --reference="$C" "$T"; chmod --reference="$C" "$T"; mv -f "$T" "$C"
	[ "$old_ss" = "$new_ss" ] || { api_push_ss; echo "$n: SS clients $(echo "$old_ss" | jq '.[0].settings.clients | length // 0') -> $(echo "$new_ss" | jq '.[0].settings.clients | length // 0')"; }
	[ "$old_r" = "$new_r" ] || { api_push_rules; echo "$n: keydesk rules for the SS brigadier updated"; } ;;
sync-all)
	for s in $(slots); do [ -f "/opt/xray-$s/xray-only" ] && "$SELF" sync "$s"; done; exit 0 ;;
status)
	if [ -n "$n" ]; then paths "$n"; show; else for s in $(slots); do paths "$s"; show; done; fi ;;
fw)
	[ -n "$n" ] || die "fw wgN"; paths "$n"; [ -f "$MK" ] || exit 0; fw ;;
which)
	[ -n "$n" ] || die "which <ip>"; grep -l "=$n\$" /etc/wg-quick-ns.env.wg* 2>/dev/null | sed 's#.*/wg-quick-ns.env.##' ;;
ssstats)
	[ -n "$n" ] || die "ssstats wgN [n]"; paths "$n"; k=${3:-3}
	st=$( [ -x /stats ] && /stats -wgi "$n" 2>/dev/null )
	jq -r '[.inbounds[] | select(.tag == "shadowsocks_aead") | .settings.clients[].email] | .[]' "$C" | tail -n "$k" | while read -r e; do
		echo "== $e"
		echo "   xray:  $(ip netns exec "ns$n" /usr/sbin/xray api statsquery -s "$API" -pattern "user>>>$e>>>" 2>/dev/null | jq -c '[.stat[]? | {(.name | split(">>>")[3]): (.value // 0)}] | add // {}')"
		echo "   /stats traffic:   $(printf '%s' "$st" | jq -c --arg e "$e" '.data.traffic[$e] // "none"' 2>/dev/null)"
		echo "   /stats last-seen: $(printf '%s' "$st" | jq -c --arg e "$e" '.data["last-seen"][$e] // "none"' 2>/dev/null)"
	done ;;
rollback)
	[ -n "$n" ] || die "rollback wgN"; paths "$n"; [ -f "$MK" ] || die "$n is not xray-only"
	systemctl disable --now "xray-only-sync@$n.path" >/dev/null 2>&1
	rm -f "$MK"; touch "/opt/xray-$n/xray-only.off"
	# the VLESS part may have changed since the switch (wg-mng): keep the current config, drop only ours
	jq '.inbounds = [.inbounds[] | select(.tag != "shadowsocks_aead")]
	    | .outbounds = [.outbounds[] | select((.tag // "") | startswith("kdproxy") | not)]
	    | .routing.rules = [.routing.rules[] | select((.ruleTag // "") | startswith("xo-") | not)
	        | if .inboundTag then .inboundTag = [.inboundTag[] | select(. != "shadowsocks_aead")] else . end]' "$C" > "$T" \
	  && /usr/sbin/xray run -test -config "$T" >/dev/null 2>&1 \
	  && { chown --reference="$C" "$T"; chmod --reference="$C" "$T"; mv -f "$T" "$C"; } \
	  || { rm -f "$T"; cp -p "$BAK" "$C"; echo "$n: cleaned config did not validate -> restored $BAK"; }
	rm -f "$DX/50-xray-only.conf" "$DO/50-xray-only.conf"; rmdir "$DX" "$DO" 2>/dev/null
	systemctl daemon-reload
	fw_del
	systemctl restart "xray-ns@$n"; systemctl start "outline-ss-ns@$n"; sleep 3
	show ;;
ramp-setup)
	[ "$(readlink -f "$0")" = "$SELF" ] || die "run the installed copy: $SELF ramp-setup"
	printf '[Unit]\nDescription=xray-only: limits of ramping slots\n\n[Service]\nType=oneshot\nExecStart=%s ramp-tick\n' "$SELF" > /etc/systemd/system/xray-only-ramp.service
	printf '[Unit]\nDescription=xray-only: ramp tick\n\n[Timer]\nOnBootSec=2min\nOnUnitActiveSec=2min\n\n[Install]\nWantedBy=timers.target\n' > /etc/systemd/system/xray-only-ramp.timer
	systemctl daemon-reload; systemctl enable --now xray-only-ramp.timer >/dev/null 2>&1
	say ok "ramp timer $(systemctl is-active xray-only-ramp.timer); config: $(cat "$RAMPCF" 2>/dev/null | tr '\n' ' ' || echo "none ($RAMPCF absent: no ramps start)")" ;;
ramp-tick)
	for s in $(slots); do
		[ -f "/opt/xray-$s/ramp.start" ] || continue; paths "$s"
		if [ "$(ramp_cap)" = 0 ]; then rm -f "/opt/xray-$s/ramp.start"; echo "$s: ramp finished, standard limits"; fi
		"$SELF" sync "$s"
	done ;;
ramp-start)
	[ -n "$n" ] || die "ramp-start wgN"; paths "$n"; [ -f "$MK" ] || die "$n is not xray-only"; [ -f "$RAMPCF" ] || die "$RAMPCF missing"
	date +%s > "/opt/xray-$n/ramp.start"; "$SELF" sync "$n"; show ;;
*) sed -n '2,56p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
exit 0
