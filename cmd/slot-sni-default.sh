#!/bin/sh
# slot-sni-default.sh -- an unknown TLS name on :443 gets a real site's answer, not alert 80 (F36).
#
# The stream SNI router (/etc/nginx.wgN.sni_list) sends every name it does not list ("default") to
# the brigade's own nginx, which loads its certificate from /etc/dehydrated/certs/$ssl_server_name/.
# A random name has no such directory and the handshake dies with TLS alert 80 (internal_error): the
# answer of a home-made proxy, which a probe notices. Real sites answer with a default certificate or
# a refusal. This tool:
#   1. sni_list: "default" -> xray Reality (:10444); the brigade's own domain is listed -> its nginx
#      (:443). Reality hands a handshake it cannot authenticate to its dest, so a stranger gets the
#      real site's answer; our users (authenticated) and the domain (vgc links, cert) are unaffected.
#      A Cloak name (:10443) with nothing listening there goes to :10444 too (a refused port is a tell).
#   2. dest: xray-ns@ recomputes Reality's dest at every start and, once the domain has a certificate
#      (link /etc/dehydrated/certs/wgN), points it at the local nginx ("branch A"). Strangers would then
#      land in the same nginx again (alert 80 stays) and a decoy name gets the brigade's certificate.
#      A drop-in hook runs after that step and puts dest back to www.google.com:443 (what the unit
#      picks itself when there is no link).
#
# Only for a brigade alone on its address: no XRAY_DEST, no wg-front lines, not a secondary seat.
# Every change is a new file or a saved copy:
#   /etc/nginx.wgN.sni_list.pre-sni-default      the list before the first apply (rollback)
#   /etc/nginx.wgN.sni_list.bak-<UTC stamp>      the list before each apply
#   /etc/systemd/system/xray-ns@wgN.service.d/60-sni-default.conf   ExecStartPre=-<self> fixdest %i
# wg-mng writes a fresh sni_list when a brigade is created on the slot: apply again after a move in,
# or let the timer do it (prep). prep installs, once per endpoint:
#   /etc/systemd/system/xray-ns@.service.d/60-sni-default.conf      the same hook for EVERY slot, so a
#                                     brigade that arrives later starts with an external dest
#   /etc/systemd/system/slot-sni-default.{service,timer}           every 10 min: auto
#
# Install once per endpoint (root):  install -m 0755 slot-sni-default.sh /usr/local/sbin/slot-sni-default
#   slot-sni-default status [wgN]     per slot: domain, default route, Cloak, dest, hook, verdict
#   slot-sni-default apply wgN [-n]   the list (nginx reloads, connections stay); if dest is the local
#                                     nginx, the hook + an xray restart (VLESS reconnects for seconds)
#   slot-sni-default apply-all -n     what apply would do on every slot of this endpoint
#   slot-sni-default check wgN        from inside the slot: a random name through xray, the domain
#                                     through nginx
#   slot-sni-default rollback wgN     the saved list back, hook removed, xray restarted if it had one
#   slot-sni-default fixdest wgN      (the hook) dest 100.124.255.255:443 -> www.google.com:443
#   slot-sni-default auto             (the timer) every slot that NEEDS it gets its list fixed (nginx
#                                     reload only); xray is never restarted here: dest follows at the
#                                     slot's next start through the hook
#   slot-sni-default prep | unprep    install / remove the endpoint-wide hook and the timer
SELF=/usr/local/sbin/slot-sni-default
LOCAL=100.124.255.255
DEST=www.google.com:443
die() { echo "slot-sni-default: $*" >&2; exit 1; }

paths() { # $1 = wgN
	n=$1; L=/etc/nginx.$n.sni_list; PRE=$L.pre-sni-default; E=/etc/wg-quick-ns.env.$n
	C=/opt/xray-$n/config.json; H=/etc/systemd/system/xray-ns@$n.service.d/60-sni-default.conf
	NC=/etc/nginx/nginx.$n.conf; PID=/run/nginx.$n.pid
}
TH=/etc/systemd/system/xray-ns@.service.d/60-sni-default.conf
hooked() { [ -f "$H" ] || [ -f "$TH" ]; }
envval() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1; }
domain() { readlink "/etc/dehydrated/certs/$n" 2>/dev/null; } # dehydrated-ns links certs/wgN -> <domain>
dest() { jq -r '.inbounds[] | select(.tag == "vless_tls") | .streamSettings.realitySettings.dest // empty' "$C" 2>/dev/null | head -n 1; }
route() { awk -v k="$1" '$1 == k {sub(/;.*/, "", $2); print $2; exit}' "$L" 2>/dev/null; }
cloak() { awk '$2 ~ /:10443;/ {print $1; exit}' "$L" 2>/dev/null; }
listening() { ip netns exec "ns$n" ss -Hltn "sport = :$1" 2>/dev/null | grep -q .; }
slots() { ls /etc/wg-quick-ns.env.wg* 2>/dev/null | sed 's#.*/wg-quick-ns.env.##' | sort -V; }

why_not() { # prints the reason the slot is left alone, or nothing
	[ -f "$L" ] || { echo "no sni_list"; return; }
	[ -f "$C" ] || { echo "no xray config"; return; }
	[ "$(envval "$E" FRONT_ROLE)" = secondary ] && { echo "secondary seat"; return; }
	[ -n "$(envval "$E" XRAY_DEST)" ] && { echo "shared address (XRAY_DEST)"; return; }
	grep -q 'wg-front:' "$L" && { echo "shared address (wg-front lines)"; return; }
	d=$(domain); [ -n "$d" ] || { echo "no certificate link, domain unknown"; return; }
	case "$d" in */*|*' '*|*';'*) echo "odd certificate link: $d"; return ;; esac
	systemctl is-active -q "nginx-ns@$n" || { echo "nginx-ns not active"; return; }
}

render() { # the new list on stdout; refuses a live list without a default route (empty or damaged file)
	grep -q '^default ' "$L" || return 1
	d=$(domain); cl=$(cloak); fixcl=""
	[ -n "$cl" ] && ! listening 10443 && fixcl=1
	awk -v d="$d" -v cl="$cl" -v fixcl="$fixcl" -v lo="$LOCAL" '
		$1 == "default" { print "default " lo ":10444;"; next }
		$1 == d || $2 == lo ":443;" { next }   # also a previous brigade'"'"'s domain on a reused slot
		fixcl && $1 == cl { print cl " " lo ":10444;"; next }
		{ print }
		END { print d " " lo ":443;" }' "$L"
}

reload_nginx() {
	if [ -n "$(systemctl show -p ExecReload --value "nginx-ns@$n" 2>/dev/null)" ]; then
		systemctl reload "nginx-ns@$n"
	else
		kill -HUP "$(cat "$PID")" # graceful: old workers finish their connections
	fi
	sleep 1; systemctl is-active -q "nginx-ns@$n"
}

status_one() {
	paths "$1"; r=$(why_not); d=$(domain); de=$(dest); cl=$(cloak)
	cls="-"; [ -n "$cl" ] && { listening 10443 && cls="$cl:up" || cls="$cl:dead"; }
	hook=no; hooked && hook=yes
	if [ -n "$r" ]; then v="SKIP($r)"
	elif [ "$(route default)" = "$LOCAL:10444" ] && [ "$(route "$d")" = "$LOCAL:443" ] && [ "$de" != "$LOCAL:443" ] \
	     && { [ -z "$cl" ] || [ "$cls" = "$cl:up" ] || [ "$(route "$cl")" = "$LOCAL:10444" ]; }; then v=OK
	else v=NEEDS; fi
	echo "$n domain=${d:--} default=$(route default) domain_line=$(route "$d" | grep -q . && echo yes || echo no) cloak=$cls dest=${de:--} hook=$hook $v"
}

put_list() { # $1 = source file -> $L atomically: a full disk or an empty source never truncates the live list
	t=$L.sni-new
	cp "$1" "$t" 2>/dev/null && [ -s "$t" ] && cmp -s "$1" "$t" && chmod 0644 "$t" && mv -f "$t" "$L" && return 0
	rm -f "$t"; return 1
}

sane() { # $1 = candidate list: has the default route, the domain, and every Reality name xray serves
	grep -q "^default $LOCAL:10444;" "$1" || return 1
	grep -q "^$(domain) $LOCAL:443;" "$1" || return 1
	for sn in $(jq -r '.inbounds[] | select(.tag == "vless_tls") | .streamSettings.realitySettings.serverNames[]?' "$C" 2>/dev/null); do
		grep -q "^$sn " "$1" || { grep -q "^$sn " "$L" || continue; return 1; }
	done
	return 0
}

apply_list() { # the new list in place (nginx reload); 0 = changed or nothing to do
	new=$(mktemp) || { echo "$n: mktemp failed (disk full?), nothing changed" >&2; return 1; }
	render > "$new" || { rm -f "$new"; echo "$n: render refused (live list empty or without a default route, or disk full), nothing changed" >&2; return 1; }
	if cmp -s "$new" "$L"; then rm -f "$new"; return 0; fi
	sane "$new" || { rm -f "$new"; echo "$n: new list incomplete (no default, domain or a Reality name), nothing changed" >&2; return 1; }
	[ -f "$PRE" ] || cp -p "$L" "$PRE" || { rm -f "$new"; echo "$n: cannot save $PRE (disk full?), nothing changed" >&2; return 1; }
	bak=$L.bak-$(date -u +%Y%m%d-%H%M%S)
	cp -p "$L" "$bak" && cmp -s "$L" "$bak" || { rm -f "$new" "$bak"; echo "$n: cannot save $bak (disk full?), nothing changed" >&2; return 1; }
	put_list "$new" || { rm -f "$new"; echo "$n: cannot write the new list (disk full?), nothing changed" >&2; return 1; }
	rm -f "$new"
	# tested inside the slot, as nginx-ns@ does: outside it the slot addresses cannot be bound
	if ! ip netns exec "ns$n" /usr/sbin/nginx -t -q -c "$NC" 2>/dev/null; then put_list "$bak"; echo "$n: nginx -t failed, list restored" >&2; return 1; fi
	reload_nginx || { put_list "$bak"; systemctl start "nginx-ns@$n"; echo "$n: nginx-ns not active after reload, list restored" >&2; return 1; }
	echo "$n: sni_list changed, nginx reloaded (before: $bak)"
}

add_hook() {
	hooked && return 0
	mkdir -p "${H%/*}"
	printf '[Service]\n# slot-sni-default: keep Reality dest external (F36)\nExecStartPre=-%s fixdest %%i\n' "$SELF" > "$H"
	systemctl daemon-reload
}

apply_one() { # $1 = wgN, $2 = -n
	paths "$1"; r=$(why_not); [ -z "$r" ] || { echo "$n: skip ($r)"; return 0; }
	fixd=""; [ "$(dest)" = "$LOCAL:443" ] && fixd=1
	if [ "$2" = -n ]; then
		new=$(mktemp); render > "$new" || { rm -f "$new"; echo "$n: the live list has no default route (empty or damaged): restore it first, nothing to plan"; return 0; }
		if cmp -s "$new" "$L" && [ -z "$fixd" ]; then echo "$n: nothing to do"; rm -f "$new"; return 0; fi
		echo "== $n (would change)"; diff -u "$L" "$new" | tail -n +3; rm -f "$new"
		[ -n "$fixd" ] && echo "   + hook (if missing), restart xray-ns@$n: dest $LOCAL:443 -> $DEST"
		return 0
	fi
	apply_list || die "$n: stopped"
	if [ -n "$fixd" ]; then
		add_hook; systemctl restart "xray-ns@$n"; sleep 2
		echo "$n: xray restarted with the hook: $(systemctl is-active "xray-ns@$n") dest=$(dest)"
	fi
	status_one "$n"
}

auto_all() { # the timer: lists only, never an xray restart
	for s in $(slots); do
		paths "$s"; [ -z "$(why_not)" ] || continue
		apply_list
		[ "$(dest)" = "$LOCAL:443" ] && { add_hook; echo "$n: dest is the local nginx, fixed at the next xray start"; }
	done
	return 0
}

prep() {
	mkdir -p "${TH%/*}"
	printf '[Service]\n# slot-sni-default: keep Reality dest external (F36), every slot\nExecStartPre=-%s fixdest %%i\n' "$SELF" > "$TH"
	cat > /etc/systemd/system/slot-sni-default.service <<UNIT
[Unit]
Description=slot-sni-default: unknown SNI -> Reality, own domain -> nginx (F36)

[Service]
Type=oneshot
ExecStart=$SELF auto
UNIT
	cat > /etc/systemd/system/slot-sni-default.timer <<UNIT
[Unit]
Description=slot-sni-default every 10 minutes

[Timer]
OnActiveSec=10min
OnUnitActiveSec=10min

[Install]
WantedBy=timers.target
UNIT
	systemctl daemon-reload; systemctl enable --now slot-sni-default.timer >/dev/null 2>&1
	echo "prep: hook $TH, timer $(systemctl is-active slot-sni-default.timer)"
}

unprep() {
	systemctl disable --now slot-sni-default.timer >/dev/null 2>&1
	rm -f "$TH" /etc/systemd/system/slot-sni-default.service /etc/systemd/system/slot-sni-default.timer
	rmdir "${TH%/*}" 2>/dev/null; systemctl daemon-reload; echo "unprep: hook and timer removed"
}

check_one() {
	paths "$1"; d=$(domain); r=qz$(date +%s).com
	printf '%s random name via xray (dest answers, not alert 80): ' "$n"
	echo | ip netns exec "ns$n" timeout 8 openssl s_client -connect "$LOCAL:10444" -servername "$r" 2>&1 | grep -oE 'alert number [0-9]+|subject=.*' | head -n 1
	printf '%s %s via nginx (its own certificate): ' "$n" "$d"
	echo | ip netns exec "ns$n" timeout 8 openssl s_client -connect "$LOCAL:443" -servername "$d" 2>&1 | grep -oE 'alert number [0-9]+|subject=.*' | head -n 1
}

rollback_one() {
	paths "$1"
	if [ -f "$PRE" ]; then
		bak=$L.bak-$(date -u +%Y%m%d-%H%M%S); cp -p "$L" "$bak"; put_list "$PRE" || die "$n: cannot write the list (disk full?), nothing changed"
		reload_nginx && echo "$n: list restored from $PRE, nginx reloaded" || echo "$n: list restored, nginx-ns NOT active -- start it"
		rm -f "$PRE"
	fi
	if [ -f "$H" ]; then
		rm -f "$H"; rmdir "${H%/*}" 2>/dev/null; systemctl daemon-reload; systemctl restart "xray-ns@$n"; sleep 2
		echo "$n: hook removed, xray restarted: $(systemctl is-active "xray-ns@$n") dest=$(dest)"
	fi
	status_one "$n"
}

fixdest_one() { # the ExecStartPre hook; never fails the unit
	paths "$1"
	[ -n "$(envval "$E" XRAY_DEST)" ] && return 0
	[ "$(dest)" = "$LOCAL:443" ] || return 0
	jq --arg d "$DEST" '(.inbounds[] | select(.tag == "vless_tls")).streamSettings.realitySettings.dest |= $d' "$C" > "$C.sni-new" \
		&& mv -f "$C.sni-new" "$C" || rm -f "$C.sni-new"
	return 0
}

[ "$(id -u)" = 0 ] || die "run as root"
# One writer per endpoint: the timer (auto) fired at once by `enable --now` raced a manual apply on 10.11 and
# read a list another run had just truncated. Writes are atomic now; the lock keeps runs from overlapping.
case "$1" in
	apply|auto|rollback|prep|unprep)
		if [ "$1 $3" != "apply -n" ]; then exec 9>/run/slot-sni-default.lock; flock -w 300 9 || die "another slot-sni-default run holds the lock"; fi ;;
esac
case "$1" in
	status) if [ -n "$2" ]; then status_one "$2"; else for s in $(slots); do status_one "$s"; done; fi ;;
	apply) [ -n "$2" ] || die "apply wgN [-n]"; apply_one "$2" "$3" ;;
	apply-all) [ "$2" = -n ] || die "apply-all -n only: apply slot by slot"; for s in $(slots); do apply_one "$s" -n; done ;;
	check) [ -n "$2" ] || die "check wgN"; check_one "$2" ;;
	rollback) [ -n "$2" ] || die "rollback wgN"; rollback_one "$2" ;;
	fixdest) [ -n "$2" ] || exit 0; fixdest_one "$2" ;;
	auto) auto_all ;;
	prep) prep ;;
	unprep) unprep ;;
	*) sed -n '2,/^SELF=/p' "$0" | sed '$d'; exit 2 ;;
esac
