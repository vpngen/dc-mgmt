#!/bin/sh
# lab-shared-ip.sh - test T1 of the shared-IP design (Oleg-shared-ip-consolidation.md,
# section 9): one public IP in a front namespace, two "brigade" namespaces behind it,
# routed by port. No brigades, no xray, no change to any existing slot or unit.
#
# Run as root on an endpoint node, on a FREE slot NIC only (NIC in the root
# namespace with its IPv4, not used by any /etc/wg-quick-ns.env.*):
#
#   sh lab-shared-ip.sh setup ens5      build the lab on ens5
#   sh lab-shared-ip.sh check           show state, test egress from both namespaces
#   sh lab-shared-ip.sh teardown        remove everything, give ens5 back
#
# What it builds (state in /run/lab-shared-ip):
#
#   internet -- PUB (NIC) -- [nslabf] --labfa/laba--> [nslaba] 192.168.250.2  tcp+udp 18001
#                                     --labfb/labb--> [nslabb] 192.168.250.6  tcp+udp 18002
#   nslabf: DNAT 18001 -> A, 18002 -> B; SNAT 192.168.250.0/24 -> PUB
#
# Each lab namespace runs a tiny python3 listener that answers on TCP (HTTP) and UDP
# with its own name and the client address it sees, which proves both the routing and
# that the client IP survives the front namespace.

set -u

STATE=/run/lab-shared-ip
F=nslabf
PORT_A=18001
PORT_B=18002

die() { echo "ERROR: $*" >&2; exit 1; }

need_root() { [ "$(id -u)" = 0 ] || die "run as root"; }

write_listener() {
	cat > "$STATE/listener.py" <<'PY'
import socket, sys, threading
name, port = sys.argv[1], int(sys.argv[2])

def udp():
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    u.bind(("0.0.0.0", port))
    while True:
        d, a = u.recvfrom(2048)
        u.sendto(("lab %s udp/%d client=%s\n" % (name, port, a[0])).encode(), a)

def tcp():
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("0.0.0.0", port))
    s.listen(16)
    while True:
        c, a = s.accept()
        try:
            c.settimeout(3)
            try:
                c.recv(4096)
            except OSError:
                pass
            body = ("lab %s tcp/%d client=%s\n" % (name, port, a[0])).encode()
            c.sendall(b"HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\nContent-Length: "
                      + str(len(body)).encode() + b"\r\n\r\n" + body)
        finally:
            c.close()

threading.Thread(target=udp, daemon=True).start()
tcp()
PY
}

# Gateway for PUB from /ip_wan.txt ("ip/mask|gw" entries, comma separated), the
# same file wg_add reads; GW=... in the environment overrides it.
lookup_gw() {
	[ -n "${GW:-}" ] && { echo "$GW"; return; }
	[ -r /ip_wan.txt ] || return 0
	tr ', \t' '\n\n\n' < /ip_wan.txt | grep "^$1/" | head -1 | cut -d'|' -f2
}

setup() {
	nic="${1:-}"
	[ -n "$nic" ] || die "usage: $0 setup <free NIC, e.g. ens5>"
	[ -d "$STATE" ] && die "$STATE exists - run teardown first"
	ip netns list | grep -q '^nslab' && die "a nslab* namespace already exists - run teardown first"
	ip link show dev "$nic" >/dev/null 2>&1 || die "$nic is not in the root namespace"

	cidr_addr=$(ip -4 -o addr show dev "$nic" | awk '{print $4}')
	[ "$(echo "$cidr_addr" | grep -c .)" = 1 ] || die "$nic must carry exactly one IPv4 (has: ${cidr_addr:-none})"
	pub=${cidr_addr%/*}
	cidr=${cidr_addr#*/}
	if grep -qs "^EXT_IP=$pub\$" /etc/wg-quick-ns.env.*; then
		die "$pub belongs to a brigade slot ($(grep -ls "^EXT_IP=$pub\$" /etc/wg-quick-ns.env.*))"
	fi
	gw=$(lookup_gw "$pub")
	[ -n "$gw" ] || die "no gateway for $pub in /ip_wan.txt - rerun with GW=<gateway>"

	mkdir -p "$STATE"
	printf 'NIC=%s\nPUB=%s\nCIDR=%s\nGW=%s\n' "$nic" "$pub" "$cidr" "$gw" > "$STATE/state"
	write_listener
	echo "lab: $nic $pub/$cidr gw $gw"

	set -e
	ip netns add $F
	ip netns add nslaba
	ip netns add nslabb
	for ns in $F nslaba nslabb; do ip -n $ns link set lo up; done

	# front owns the NIC and the public address
	ip link set dev "$nic" netns $F
	ip -n $F addr add "$pub/$cidr" dev "$nic"
	ip -n $F link set "$nic" up
	ip -n $F route add default via "$gw" dev "$nic"
	ip netns exec $F sysctl -qw net.ipv4.ip_forward=1

	# corridors
	ip link add labfa type veth peer name laba
	ip link add labfb type veth peer name labb
	ip link set labfa netns $F
	ip link set labfb netns $F
	ip link set laba netns nslaba
	ip link set labb netns nslabb
	ip -n $F addr add 192.168.250.1/30 dev labfa
	ip -n $F addr add 192.168.250.5/30 dev labfb
	ip -n $F link set labfa up
	ip -n $F link set labfb up
	ip -n nslaba addr add 192.168.250.2/30 dev laba
	ip -n nslabb addr add 192.168.250.6/30 dev labb
	ip -n nslaba link set laba up
	ip -n nslabb link set labb up
	ip -n nslaba route add default via 192.168.250.1
	ip -n nslabb route add default via 192.168.250.5

	# port routing and egress
	for proto in tcp udp; do
		ip netns exec $F iptables -t nat -A PREROUTING -d "$pub" -p $proto --dport $PORT_A -j DNAT --to-destination 192.168.250.2
		ip netns exec $F iptables -t nat -A PREROUTING -d "$pub" -p $proto --dport $PORT_B -j DNAT --to-destination 192.168.250.6
	done
	ip netns exec $F iptables -t nat -A POSTROUTING -s 192.168.250.0/24 -o "$nic" -j SNAT --to-source "$pub"
	set +e

	# listeners; nohup and ip netns exec both exec, so $! is the python pid and the
	# ssh session ending does not take them down
	nohup ip netns exec nslaba python3 "$STATE/listener.py" A $PORT_A >/dev/null 2>&1 &
	echo $! > "$STATE/a.pid"
	nohup ip netns exec nslabb python3 "$STATE/listener.py" B $PORT_B >/dev/null 2>&1 &
	echo $! > "$STATE/b.pid"
	sleep 1
	check
}

check() {
	[ -r "$STATE/state" ] || die "no lab state in $STATE"
	. "$STATE/state"
	echo "== front $F"
	ip -n $F -4 -br addr
	ip -n $F route
	ip netns exec $F iptables -t nat -S | grep -E 'DNAT|SNAT'
	for x in a b; do
		ns=nslab$x
		pid=$(cat "$STATE/$x.pid" 2>/dev/null)
		alive=no
		[ -n "$pid" ] && grep -qs listener.py "/proc/$pid/cmdline" && alive=yes
		code=$(ip netns exec $ns curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://1.1.1.1/)
		echo "== $ns listener=$alive egress_http=$code (301 = egress via $PUB works)"
	done
	echo "root namespace still has $NIC: $(ip link show dev "$NIC" >/dev/null 2>&1 && echo yes || echo no)"
}

teardown() {
	[ -r "$STATE/state" ] || die "no lab state in $STATE - nothing to tear down"
	. "$STATE/state"
	for x in a b; do
		pid=$(cat "$STATE/$x.pid" 2>/dev/null)
		# only ever kill the listener this script started
		[ -n "$pid" ] && grep -qs listener.py "/proc/$pid/cmdline" && kill "$pid"
	done
	# give the NIC back explicitly before the namespace goes (on LXC a veth would die)
	ip -n $F link set dev "$NIC" netns 1 2>/dev/null
	for ns in nslaba nslabb $F; do ip netns del $ns 2>/dev/null; done
	ip link set dev "$NIC" up
	ip -4 -o addr show dev "$NIC" | grep -q " $PUB/" || ip addr add "$PUB/$CIDR" dev "$NIC"
	rm -rf "$STATE"
	echo "after teardown:"
	ip -4 -br addr show dev "$NIC"
	ip netns list | grep '^nslab' && echo "WARNING: lab namespaces still present" || echo "no lab namespaces left"
}

need_root
case "${1:-}" in
	setup)    setup "${2:-}" ;;
	check)    check ;;
	teardown) teardown ;;
	*)        die "usage: $0 setup <nic> | check | teardown" ;;
esac
