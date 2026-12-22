#!/bin/sh
# lab-shared-ip-t4.sh - test T4 of the shared-IP design (Oleg-shared-ip-consolidation.md):
# two brigades, ONE purchased IPv4. Needs patches 0001+0002 installed (lab-patch-deploy.sh).
# Run as root on the endpoint node; test brigades only.
#
#   sh lab-shared-ip-t4.sh map-add <brigade ip> <public ip>   line in /etc/wg-front.map
#   sh lab-shared-ip-t4.sh map-del <brigade ip>
#   sh lab-shared-ip-t4.sh fdcc-add <identity>   control link fdcc:<hex>::3/126 on ens4
#   sh lab-shared-ip-t4.sh fdcc-del <identity>   (the control node needs ::2/126, printed)
#   sh lab-shared-ip-t4.sh primary-on  wgN       put an EXISTING slot behind its own front,
#                                                as wg_add does for a two-seat address
#   sh lab-shared-ip-t4.sh primary-off wgN       back to a dedicated NIC (no secondary allowed)
#   sh lab-shared-ip-t4.sh status
#
# primary-on/off restart the slot (about 10 s). Backups: /root/shared-ip-t4/<wgN>/.
# fdcc addresses added here are runtime only and vanish on reboot; in production they
# belong in the VM's network configuration (Oleg's VM build).

set -u

ST=/root/shared-ip-t4
MAP=/etc/wg-front.map
CTL_DEV=${CTL_DEV:-ens4}

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "[i] $*"; }

[ "$(id -u)" = 0 ] || die "run as root"

envval() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1; }

# fdcc:<a><b>:<c><d>:: for a.b.c.d, the way wg-mng.sh and the control node derive it
fdcc_of() {
	echo "$1" | awk -F. '{printf "fdcc:%02x%02x:%02x%02x::", $1, $2, $3, $4}'
}

check_slot() {
	s="$1"
	for u in wg-quick-ns nginx-ns xray-ns outline-ss-ns; do
		printf '    %-14s %s\n' "$u" "$(systemctl is-active "$u@$s")"
	done
	echo "    addr:    $(ip -n "ns$s" -4 -br addr 2>/dev/null | awk '$1 != "lo" && $3 !~ /^100\./ {print $1, $3}' | head -1)"
	echo "    egress:  $(ip netns exec "ns$s" curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://1.1.1.1/ 2>/dev/null) (301 = ok)"
	kd=$(jq -r '.outbounds[] | select(.tag=="keydesk80") | .settings.redirect' "/opt/xray-$s/config.json" 2>/dev/null)
	h=${kd%:*}; h=${h#[}; h=${h%]}
	if [ -n "$h" ]; then
		echo "    veth:    $(ip -6 -br addr show dev "${s}veth0" 2>&1 | awk '{print $1, $2}')"
		echo "    keydesk: $(ip netns exec "ns$s" curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://[$h]/" 2>/dev/null) (200 = ok)"
	fi
	echo "    dest:    $(jq -r '.inbounds[] | select(.tag == "vless_tls") | .streamSettings.realitySettings.dest' "/opt/xray-$s/config.json" 2>/dev/null)"
}

primary_on() {
	s="$1"; e="/etc/wg-quick-ns.env.$s"
	[ -f "$e" ] || die "no slot $s"
	[ -z "$(envval "$e" FRONT_DEV)" ] || die "$s is already behind a front"
	systemctl is-active --quiet "wg-quick-ns@$s" || die "wg-quick-ns@$s is not active"
	dev=$(envval "$e" EXT_DEV); ip=$(envval "$e" EXT_IP); cidr=$(envval "$e" EXT_CIDR)
	gw=$(envval "$e" EXT_GW); oss=$(envval "$e" OUTLINE_SS_PORT)
	wgp=$(sed -n 's/^ListenPort *= *//p' "/etc/wireguard/$s.conf" | head -1)
	n=${s#wg}
	[ -n "$dev" ] && [ -n "$ip" ] && [ -n "$gw" ] && [ -n "$wgp" ] || die "incomplete env/conf for $s"
	grep -qs "^$ip $ip\$" "$MAP" || die "$ip is not a two-seat address in $MAP (run map-add $ip $ip first)"

	mkdir -p "$ST/$s"
	[ -e "$ST/$s/env" ] && die "$ST/$s already holds a backup"
	cp -a "$e" "$ST/$s/env"; cp -a "/etc/wireguard/$s.conf" "$ST/$s/conf"
	info "backup in $ST/$s"

	# exactly what patched wg_add writes for the first brigade of a two-seat address
	{
		echo "EXT_DEV=${s}f1"
		echo "EXT_IP=172.31.$n.2"
		echo "EXT_CIDR=30"
		echo "EXT_GW=172.31.$n.1"
		[ -n "$oss" ] && echo "OUTLINE_SS_PORT=$oss"
		echo "WG_PORT=$wgp"
		echo "PUBLIC_IP=$ip"
		echo "PUBLIC_CIDR=$cidr"
		echo "PUBLIC_GW=$gw"
		echo "FRONT_DEV=$dev"
		echo "FRONT_ROLE=primary"
		echo "BRIGADE_IP=$ip"
	} > "$e"
	esc=$(echo "$ip" | sed 's/\./\\./g')
	sed -i "s/\b$esc\b/172.31.$n.2/g; s/\b$dev\b/${s}f1/g" "/etc/wireguard/$s.conf"
	grep -q "$esc" "/etc/wireguard/$s.conf" && die "$ip still in $s.conf - run primary-off $s"

	info "restarting wg-quick-ns@$s (its NIC moves to the front nsf-$dev)"
	start=$(date +%s); systemctl restart "wg-quick-ns@$s"; info "restart rc=$? in $(( $(date +%s) - start )) s"
	sleep 3
	check_slot "$s"
}

primary_off() {
	s="$1"; e="/etc/wg-quick-ns.env.$s"
	[ -f "$ST/$s/env" ] || die "no backup for $s in $ST"
	pub=$(envval "$e" PUBLIC_IP)
	others=$(grep -lx "PUBLIC_IP=$pub" /etc/wg-quick-ns.env.wg* 2>/dev/null | grep -v "env.$s\$")
	[ -z "$others" ] || die "other slots still use $pub: $others - move them off first"
	systemctl stop "wg-quick-ns@$s"
	cp -a "$ST/$s/env" "$e"; cp -a "$ST/$s/conf" "/etc/wireguard/$s.conf"
	start=$(date +%s); systemctl start "wg-quick-ns@$s"; info "start rc=$? in $(( $(date +%s) - start )) s"
	mv "$ST/$s" "$ST/$s.done-$(date +%Y%m%d-%H%M%S)"
	sleep 3
	check_slot "$s"
}

status() {
	echo "== $MAP"
	cat "$MAP" 2>/dev/null | sed 's/^/  /'
	echo "== control links on $CTL_DEV (198.18 identities)"
	ip -6 -br addr show dev "$CTL_DEV" | tr ' ' '\n' | grep -i '^fdcc:c612' | sed 's/^/  /'
	for e in $(grep -l '^FRONT_DEV=' /etc/wg-quick-ns.env.wg* 2>/dev/null); do
		s=${e##*.}
		echo "== $s: $(envval "$e" FRONT_ROLE) via $(envval "$e" PUBLIC_IP), own address $(envval "$e" BRIGADE_IP), dest override $(envval "$e" XRAY_DEST)"
		check_slot "$s"
	done
	for f in $(ip netns list | awk '{print $1}' | grep '^nsf-'); do
		echo "== front $f"
		ip -n "$f" -4 -br addr | sed 's/^/  /'
		ip netns exec "$f" iptables -t nat -L PREROUTING -n -v -x | sed -n '3,$p' | cut -c1-170 | sed 's/^/  /'
	done
}

case "${1:-}" in
	map-add)
		[ -n "${2:-}" ] && [ -n "${3:-}" ] || die "usage: map-add <brigade ip> <public ip>"
		touch "$MAP"; grep -q "^$2 " "$MAP" && die "$2 already in $MAP"
		echo "$2 $3" >> "$MAP"; cat "$MAP" ;;
	map-del)
		[ -n "${2:-}" ] || die "usage: map-del <brigade ip>"
		sed -i "/^$(echo "$2" | sed 's/\./\\./g') /d" "$MAP"; cat "$MAP" ;;
	fdcc-add)
		[ -n "${2:-}" ] || die "usage: fdcc-add <identity>"
		p=$(fdcc_of "$2")
		ip -6 addr add "${p}3/126" dev "$CTL_DEV" && info "added ${p}3/126 on $CTL_DEV"
		echo "control node needs:  ip -6 addr add ${p}2/126 dev $CTL_DEV" ;;
	fdcc-del)
		[ -n "${2:-}" ] || die "usage: fdcc-del <identity>"
		p=$(fdcc_of "$2")
		ip -6 addr del "${p}3/126" dev "$CTL_DEV" && info "removed ${p}3/126"
		echo "control node:  ip -6 addr del ${p}2/126 dev $CTL_DEV" ;;
	primary-on)  primary_on "${2:-}" ;;
	primary-off) primary_off "${2:-}" ;;
	status)      status ;;
	*) die "usage: $0 map-add|map-del|fdcc-add|fdcc-del|primary-on|primary-off|status ..." ;;
esac
