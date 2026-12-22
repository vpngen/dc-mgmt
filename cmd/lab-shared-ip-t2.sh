#!/bin/sh
# lab-shared-ip-t2.sh - test T2 of the shared-IP design (Oleg-shared-ip-consolidation.md,
# sections 3 and 9): two REAL brigade slots on one endpoint VM are put behind one
# public IP. Brigade A (primary) keeps its address; brigade B is served through it.
#
#   WireGuard, Outline  -> DNAT by port, per brigade
#   tcp 80, tcp 443     -> A
#   VLESS of B          -> A's nginx -> A's xray, which fails Reality auth and relays
#                          to its dest, set here to B's nginx -> B's xray (option A,
#                          "Reality fallback chain", the hypothesis under test)
#
# Run as root on the endpoint node. For TEST brigades only: both slots restart.
#
#   sh lab-shared-ip-t2.sh plan     <A_IP> <B_IP>   show what would change, change nothing
#   sh lab-shared-ip-t2.sh apply    <A_IP> <B_IP>   do it
#   sh lab-shared-ip-t2.sh status                   state, units, counters, egress
#   sh lab-shared-ip-t2.sh rollback                 put both slots back exactly as before
#
# Backups and state live in /root/shared-ip-t2 so that rollback survives a reboot.
# NOTE: while applied, a reboot leaves both slots unable to start (their EXT_DEV is a
# veth that no longer exists); rollback then restores and starts them.

set -u

ST=/root/shared-ip-t2
F=nsft2
NET_A=192.168.250.2
GW_A=192.168.250.1
NET_B=192.168.250.6
GW_B=192.168.250.5

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "[i] $*"; }

need_root() { [ "$(id -u)" = 0 ] || die "run as root"; }

envval() { sed -n "s/^$2=//p" "$1" 2>/dev/null | tr -d "\"'" | head -1; }

slot_of() { grep -l "^EXT_IP=$1\$" /etc/wg-quick-ns.env.wg* 2>/dev/null | head -1 | sed 's#.*/wg-quick-ns.env.##'; }

wgport_of() { sed -n 's/^ListenPort *= *//p' "/etc/wireguard/$1.conf" | head -1; }

esc() { printf '%s' "$1" | sed 's/\./\\./g'; }

# A stopped slot's NIC returns to the root namespace only once the last process in
# its namespace is gone; on kvm-ep-31 that took more than 60 s (2026-10-24).
NIC_WAIT=${NIC_WAIT:-180}
wait_root_nic() {
	i=0
	while ! ip link show dev "$1" >/dev/null 2>&1; do
		i=$((i + 1))
		[ $i -gt "$NIC_WAIT" ] && { echo "WARNING: $1 did not come back to the root namespace in $NIC_WAIT s"; return 1; }
		sleep 1
	done
	info "$1 is back in the root namespace after ${i} s"
	return 0
}

# Read-only: where the given NICs are, and which processes still sit in network
# namespaces other than the root one. "ip netns del" only removes the name; the
# namespace (and any NIC inside it) lives on while a process remains in it. wg-mng.sh
# wg_del handles that by kill -9 after 30 s; this only shows it, it kills nothing.
holders() {
	R=$(readlink /proc/1/ns/net)
	named=""
	for n in $(ip netns list | awk '{print $1}'); do
		named="$named net:[$(stat -L -c %i "/run/netns/$n")]=$n"
	done
	for d in "$@"; do
		if ip link show dev "$d" >/dev/null 2>&1; then
			echo "$d: in the root namespace"
		else
			echo "$d: NOT in the root namespace"
		fi
	done
	echo "processes in network namespaces other than root:"
	tmp=$(mktemp)
	for pp in /proc/[0-9]*; do
		n=$(readlink "$pp/ns/net" 2>/dev/null) || continue
		[ "$n" = "$R" ] && continue
		echo "$n ${pp#/proc/} $(tr '\0' ' ' < "$pp/cmdline" 2>/dev/null | cut -c1-120)"
	done | sort > "$tmp"
	for n in $(awk '{print $1}' "$tmp" | sort -u); do
		name=$(echo "$named" | tr ' ' '\n' | grep -F "$n=" | cut -d= -f2)
		pid=$(awk -v n="$n" '$1 == n {print $2; exit}' "$tmp")
		links=$(nsenter -t "$pid" -n ip -br link 2>/dev/null | awk '$1 != "lo" {sub(/@.*/, "", $1); print $1}' | tr '\n' ' ')
		echo "== $n ${name:-UNNAMED: deleted, kept alive by the processes below}"
		echo "   links: $links"
		echo "   pids:  $(awk -v n="$n" '$1 == n {printf "%s ", $2}' "$tmp")"
		awk -v n="$n" '$1 == n {c = $0; sub(/^[^ ]+ [^ ]+ /, "", c); print "     " $2 "  " c}' "$tmp"
	done
	rm -f "$tmp"
}

# Fill A_*, B_* from the two public addresses.
resolve() {
	A_IP="$1"; B_IP="$2"
	[ -n "$A_IP" ] && [ -n "$B_IP" ] || die "usage: $0 plan|apply <A_IP> <B_IP>"
	A=$(slot_of "$A_IP"); B=$(slot_of "$B_IP")
	[ -n "$A" ] || die "no slot has EXT_IP=$A_IP"
	[ -n "$B" ] || die "no slot has EXT_IP=$B_IP"
	for x in A B; do
		eval "s=\$$x"
		e=/etc/wg-quick-ns.env.$s
		eval "${x}_DEV=\$(envval $e EXT_DEV)"
		eval "${x}_CIDR=\$(envval $e EXT_CIDR)"
		eval "${x}_GW=\$(envval $e EXT_GW)"
		eval "${x}_OSS=\$(envval $e OUTLINE_SS_PORT)"
		eval "${x}_WG=\$(wgport_of $s)"
	done
}

show() {
	cat <<EOF
A (primary, keeps $A_IP): slot $A  dev $A_DEV  /$A_CIDR gw $A_GW  wg udp/$A_WG  outline $A_OSS
B (served via $A_IP):     slot $B  dev $B_DEV  ip $B_IP  wg udp/$B_WG  outline $B_OSS
front $F owns $A_DEV with $A_IP/$A_CIDR, default via $A_GW
  udp/$A_WG, tcp+udp/$A_OSS, tcp/80, tcp/443 -> A $NET_A (corridor ft2a0/ft2a1)
  udp/$B_WG, tcp+udp/$B_OSS                  -> B $NET_B (corridor ft2b0/ft2b1)
  SNAT 192.168.250.0/29 -> $A_IP
A: env -> EXT_DEV=ft2a1 EXT_IP=$NET_A EXT_CIDR=30 EXT_GW=$GW_A, $A_IP/$A_DEV rewritten in /etc/wireguard/$A.conf
B: env -> EXT_DEV=ft2b1 EXT_IP=$NET_B EXT_CIDR=30 EXT_GW=$GW_B, $B_IP/$B_DEV rewritten in /etc/wireguard/$B.conf
A: xray dest forced to $NET_B:443 (drop-in xray-ns@$A.service.d/shared-ip-t2.conf)
A: B's Reality names added to /etc/nginx.$A.sni_list -> A's xray
B's own address $B_IP stays idle on $B_DEV in the root namespace during the test
EOF
}

preflight() {
	[ "$A" != "$B" ] || die "A and B are the same slot"
	[ -n "$A_WG" ] && [ -n "$B_WG" ] || die "WireGuard ListenPort not found"
	[ -n "$A_OSS" ] && [ -n "$B_OSS" ] || die "OUTLINE_SS_PORT not found"
	[ "$A_WG" != "$B_WG" ] || die "WireGuard port collision: $A_WG"
	[ "$A_OSS" != "$B_OSS" ] || die "Outline port collision: $A_OSS"
	for p in "$B_WG" "$B_OSS"; do
		case "$p" in 80|443) die "B uses port $p, which goes to A" ;; esac
	done
	for s in "$A" "$B"; do
		systemctl is-active --quiet "wg-quick-ns@$s" || die "wg-quick-ns@$s is not active"
		[ -f "/opt/xray-$s/config.json" ] || die "$s has no xray config"
	done
	ip netns list | grep -q "^$F" && die "namespace $F exists"
	for d in ft2a0 ft2a1 ft2b0 ft2b1; do
		ip link show dev "$d" >/dev/null 2>&1 && die "interface $d exists"
	done
	command -v jq >/dev/null || die "jq missing"
	return 0
}

apply() {
	[ -e "$ST" ] && die "$ST exists - run rollback (or remove a finished test) first"
	resolve "$1" "$2"
	preflight
	show

	mkdir -p "$ST/backup"
	for v in A B A_IP B_IP A_DEV B_DEV A_CIDR B_CIDR A_GW B_GW A_OSS B_OSS A_WG B_WG; do
		eval "printf '%s=%s\n' $v \"\$$v\""
	done > "$ST/state"
	cp -a "/etc/wg-quick-ns.env.$A" "/etc/wg-quick-ns.env.$B" \
	      "/etc/wireguard/$A.conf" "/etc/wireguard/$B.conf" \
	      "/etc/nginx.$A.sni_list" "$ST/backup/" || die "backup failed"
	info "backups in $ST/backup"

	info "stopping wg-quick-ns@$B and wg-quick-ns@$A (both brigades go offline)"
	systemctl stop "wg-quick-ns@$B" "wg-quick-ns@$A"
	if ! wait_root_nic "$A_DEV" || ! wait_root_nic "$B_DEV"; then
		holders "$A_DEV" "$B_DEV"
		die "a NIC is still held by a deleted namespace (see above); nothing was changed yet - free it, then run: $0 rollback"
	fi

	# Any failure from here on leaves a half-built state: say how to undo it.
	trap 'rc=$?; [ $rc -ne 0 ] && echo "APPLY FAILED (rc=$rc) - run: sh $0 rollback" >&2' EXIT
	set -e
	info "front namespace $F"
	ip netns add $F
	ip -n $F link set lo up
	ip link set dev "$A_DEV" netns $F
	ip -n $F addr add "$A_IP/$A_CIDR" dev "$A_DEV"
	ip -n $F link set "$A_DEV" up
	ip -n $F route add default via "$A_GW" dev "$A_DEV"
	ip netns exec $F sysctl -qw net.ipv4.ip_forward=1

	info "corridors"
	ip link add ft2a0 type veth peer name ft2a1
	ip link add ft2b0 type veth peer name ft2b1
	ip link set ft2a0 netns $F
	ip link set ft2b0 netns $F
	ip -n $F addr add $GW_A/30 dev ft2a0
	ip -n $F addr add $GW_B/30 dev ft2b0
	ip -n $F link set ft2a0 up
	ip -n $F link set ft2b0 up

	info "forwarding rules"
	n() { ip netns exec $F iptables -t nat "$@"; }
	n -A PREROUTING -d "$A_IP" -p udp --dport "$A_WG"  -j DNAT --to-destination $NET_A
	n -A PREROUTING -d "$A_IP" -p tcp --dport "$A_OSS" -j DNAT --to-destination $NET_A
	n -A PREROUTING -d "$A_IP" -p udp --dport "$A_OSS" -j DNAT --to-destination $NET_A
	n -A PREROUTING -d "$A_IP" -p tcp --dport 80       -j DNAT --to-destination $NET_A
	n -A PREROUTING -d "$A_IP" -p tcp --dport 443      -j DNAT --to-destination $NET_A
	n -A PREROUTING -d "$A_IP" -p udp --dport "$B_WG"  -j DNAT --to-destination $NET_B
	n -A PREROUTING -d "$A_IP" -p tcp --dport "$B_OSS" -j DNAT --to-destination $NET_B
	n -A PREROUTING -d "$A_IP" -p udp --dport "$B_OSS" -j DNAT --to-destination $NET_B
	n -A POSTROUTING -s 192.168.250.0/29 -o "$A_DEV" -j SNAT --to-source "$A_IP"

	info "slot configs"
	printf 'EXT_DEV=ft2a1\nEXT_IP=%s\nEXT_CIDR=30\nEXT_GW=%s\nOUTLINE_SS_PORT=%s\n' $NET_A $GW_A "$A_OSS" > "/etc/wg-quick-ns.env.$A"
	printf 'EXT_DEV=ft2b1\nEXT_IP=%s\nEXT_CIDR=30\nEXT_GW=%s\nOUTLINE_SS_PORT=%s\n' $NET_B $GW_B "$B_OSS" > "/etc/wg-quick-ns.env.$B"
	sed -i "s/\b$(esc "$A_IP")\b/$NET_A/g; s/\b$A_DEV\b/ft2a1/g" "/etc/wireguard/$A.conf"
	sed -i "s/\b$(esc "$B_IP")\b/$NET_B/g; s/\b$B_DEV\b/ft2b1/g" "/etc/wireguard/$B.conf"
	grep -q "$(esc "$A_IP")" "/etc/wireguard/$A.conf" && die "$A_IP still in $A.conf"
	grep -q "$(esc "$B_IP")" "/etc/wireguard/$B.conf" && die "$B_IP still in $B.conf"

	info "B's Reality names -> A's nginx"
	jq -r '.inbounds[] | select(.tag == "vless_tls") | .streamSettings.realitySettings.serverNames[]' \
		"/opt/xray-$B/config.json" | sort -u | while read -r name; do
		[ -n "$name" ] || continue
		if ! awk -v n="$name" '$1 == n {f = 1} END {exit !f}' "/etc/nginx.$A.sni_list"; then
			echo "$name 100.124.255.255:10444;" >> "/etc/nginx.$A.sni_list"
			echo "    added $name"
		fi
	done
	[ -z "$(awk '{print $1}' "/etc/nginx.$A.sni_list" | sort | uniq -d)" ] || die "duplicate name in /etc/nginx.$A.sni_list"

	info "xray-ns@$A: dest -> $NET_B:443"
	mkdir -p "/etc/systemd/system/xray-ns@$A.service.d"
	sed "s/__DEST__/$NET_B:443/" > "/etc/systemd/system/xray-ns@$A.service.d/shared-ip-t2.conf" <<'UNIT'
# lab-shared-ip-t2.sh: replaces the stock dest probe (branch A / www.google.com) with a
# fixed dest, so that connections A's Reality does not authenticate go to brigade B.
[Service]
ExecStartPre=
ExecStartPre=/bin/bash -c "setcap CAP_NET_BIND_SERVICE=+eip /usr/sbin/xray"
ExecStartPre=/bin/bash -c "echo \"nameserver 1.1.1.1\" > /opt/xray-%i/resolv.conf"
ExecStartPre=/usr/bin/jq empty /opt/xray-%i/config.json
ExecStartPre=/bin/bash -c "jq '(.inbounds[] | select(.tag == \"vless_tls\")).streamSettings.realitySettings.dest |= \"__DEST__\"' /opt/xray-%i/config.json > /opt/xray-%i/config.json.new && mv -f /opt/xray-%i/config.json.new /opt/xray-%i/config.json || rm -f /opt/xray-%i/config.json.new"
ExecStartPre=/bin/bash -c "ip netns exec ns%i iptables -A INPUT -d 100.124.255.255/32 -p tcp --dport 10444 -j ACCEPT || true"
ExecStartPre=/bin/bash -c "ip netns exec ns%i iptables -A INPUT -s 100.124.255.255/32 -p tcp --sport 10444 -j ACCEPT || true"
ExecStartPre=/bin/bash -c "ip netns exec ns%i iptables -A INPUT -i lo -p tcp --dport 10444 -j ACCEPT || true"
ExecStartPre=/bin/bash -c "ip netns exec ns%i iptables -A INPUT -i lo -p tcp --sport 10444 -j ACCEPT || true"
UNIT
	systemctl daemon-reload
	set +e

	info "starting wg-quick-ns@$B, then wg-quick-ns@$A"
	systemctl start "wg-quick-ns@$B"; echo "    $B rc=$?"
	systemctl start "wg-quick-ns@$A"; echo "    $A rc=$?"
	sleep 3
	status
}

status() {
	[ -r "$ST/state" ] || die "no T2 state in $ST"
	. "$ST/state"
	echo "== front $F"
	ip -n $F -4 -br addr
	ip netns exec $F iptables -t nat -L PREROUTING -n -v -x | sed -n '3,$p' | cut -c1-150 | sed 's/^/  /'
	for x in A B; do
		eval "s=\$$x"
		echo "== $x = $s"
		for u in wg-quick-ns nginx-ns xray-ns outline-ss-ns; do
			printf '  %-14s %s\n' "$u" "$(systemctl is-active "$u@$s")"
		done
		echo "  addr:   $(ip -n "ns$s" -4 -br addr 2>/dev/null | awk '$1 ~ /^ft2/ {print $1, $3}')"
		echo "  listen: $(ip netns exec "ns$s" ss -Hlntu 2>/dev/null | awk '{print $1 "/" $5}' | grep -v -e '100\.12[456]' -e '127\.0\.0' | sort -u | tr '\n' ' ')"
		echo "  dest:   $(jq -r '.inbounds[] | select(.tag == "vless_tls") | .streamSettings.realitySettings.dest' "/opt/xray-$s/config.json" 2>/dev/null)"
		echo "  egress: $(ip netns exec "ns$s" curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://1.1.1.1/ 2>/dev/null) (301 = ok)"
		echo "  last Reality logins: $(tail -2 "/opt/xray-$s/authdb.log" 2>/dev/null | awk '{print $1, $2}' | tr '\n' ' ')"
	done
}

rollback() {
	[ -r "$ST/state" ] || die "no T2 state in $ST - nothing to roll back"
	. "$ST/state"
	info "stopping wg-quick-ns@$A and wg-quick-ns@$B"
	systemctl stop "wg-quick-ns@$A" "wg-quick-ns@$B" 2>/dev/null

	info "removing the xray drop-in"
	rm -f "/etc/systemd/system/xray-ns@$A.service.d/shared-ip-t2.conf"
	rmdir "/etc/systemd/system/xray-ns@$A.service.d" 2>/dev/null
	systemctl daemon-reload

	info "restoring slot configs from $ST/backup"
	cp -a "$ST/backup/wg-quick-ns.env.$A" "$ST/backup/wg-quick-ns.env.$B" /etc/
	cp -a "$ST/backup/$A.conf" "$ST/backup/$B.conf" /etc/wireguard/
	cp -a "$ST/backup/nginx.$A.sni_list" /etc/

	info "dismantling $F"
	ip -n $F link set dev "$A_DEV" netns 1 2>/dev/null
	ip netns del $F 2>/dev/null
	for d in ft2a1 ft2b1; do ip link del "$d" 2>/dev/null; done
	if ! wait_root_nic "$A_DEV" || ! wait_root_nic "$B_DEV"; then
		holders "$A_DEV" "$B_DEV"
		die "a NIC is still held by a deleted namespace (see above); free it, then run rollback again (it is safe to repeat)"
	fi

	info "starting wg-quick-ns@$A and wg-quick-ns@$B"
	systemctl start "wg-quick-ns@$A"; echo "    $A rc=$?"
	systemctl start "wg-quick-ns@$B"; echo "    $B rc=$?"
	sleep 3
	for s in "$A" "$B"; do
		echo "  $s: wg-quick $(systemctl is-active "wg-quick-ns@$s"), nginx $(systemctl is-active "nginx-ns@$s"), xray $(systemctl is-active "xray-ns@$s"), outline $(systemctl is-active "outline-ss-ns@$s"), addr $(ip -n "ns$s" -4 -br addr 2>/dev/null | awk '$1 != "lo" && $3 !~ /^100\./ {print $3}' | head -1)"
	done
	mv "$ST" "$ST.done-$(date +%Y%m%d-%H%M%S)"
	info "state kept in $ST.done-*"
}

need_root
case "${1:-}" in
	plan)     resolve "${2:-}" "${3:-}"; preflight; show ;;
	apply)    apply "${2:-}" "${3:-}" ;;
	status)   status ;;
	rollback) rollback ;;
	holders)  shift; holders "$@" ;;
	*)        die "usage: $0 plan|apply <A_IP> <B_IP> | status | rollback | holders <nic>..." ;;
esac
