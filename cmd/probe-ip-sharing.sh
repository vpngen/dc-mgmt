#!/bin/sh
# probe-ip-sharing.sh - read-only inventory of ONE endpoint node, collected to
# judge whether two brigades can share one public IP.
#
# Changes nothing: no restarts, no reloads, no iptables edits, no files
# written. Everything goes to stdout. Run as root on the endpoint node:
#
#   ssh ... ubuntu@<endpoint> 'sudo sh -s' < probe-ip-sharing.sh > out.txt
#
# Sections:
#   identity     virt type, kernel, versions, netfilter modules, capabilities
#   units        same format as units-3867.txt, so the two can be diffed
#   nics         how the public addresses reach the node (NIC vs veth)
#   slots        per slot: address, device, WireGuard/Outline ports, listeners
#   collisions   ports used by more than one slot on this node
#   sni          decoy names shared between slots (nginx routes 443 by SNI)
#   xray         inbound layout and policy, no keys
#   usage        live connections per protocol, tun/wg byte counters
#   cloak        what Cloak proxies to (ProxyBook), no UIDs
#   dehydrated   cert symlinks, reverse.domains answers per address
#   wg-mng       the slot management script itself

sec() { printf '\n========== %s\n' "$1"; }

# Every call that can block on a sick node (netns, systemd, DNS) goes through t,
# so one stuck command costs PROBE_TIMEOUT seconds instead of hanging the probe.
t() { timeout "${PROBE_TIMEOUT:-15}" "$@"; }

envval() { sed -n "s/^$2=//p" "$1" 2>/dev/null | tr -d "\"'" | head -1; }

NSLIST=$(t ip netns list 2>/dev/null | awk '{print $1}' | grep '^nswg' | sort -V)

sec identity
hostname
echo "virt: $(systemd-detect-virt 2>/dev/null)"
echo "kernel: $(uname -r)"
. /etc/os-release 2>/dev/null && echo "os: $PRETTY_NAME"
echo "cpus: $(nproc)"
# "0 0 4294967295" = VM or privileged container; anything else = unprivileged.
echo "uid_map: $(tr -s ' ' < /proc/self/uid_map)"
grep CapEff /proc/self/status
echo "xray: $(xray version 2>/dev/null | head -1)"
echo "nginx: $(nginx -v 2>&1)"
echo "iptables: $(iptables -V 2>&1)"
dpkg-query -W -f='${Package} ${Version}\n' 2>/dev/null \
	| grep -E -i 'xray|nginx|outline|cloak|openvpn|wireguard|dehydrated|dnsmasq|vgkeydesk'
echo "modules:"
grep -E '^(xt_socket|nf_tproxy_ipv4|xt_TPROXY|wireguard|xt_hashlimit|nft_compat|veth|tun) ' /proc/modules \
	| awk '{print "  " $1}'
echo "conntrack_max: $(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)"
echo "slots: $(echo "$NSLIST" | grep -c .)"

sec units
for u in wg-quick-ns@.service nginx-ns@.service xray-ns@.service \
	outline-ss-ns@.service cloak-ns@.service cloak-admin-ns@.service \
	openvpn-ns@.service dehydrated-ns@.service wg-mng.socket wg-mng@.service; do
	echo "########## ${u%.service}"
	t systemctl cat "$u" 2>&1
done

sec extra-units
for u in dehydrated-ns@.timer dnsmasq-ns@.service \
	ipsec-keydesk-proxy-80@.service ipsec-keydesk-proxy-443@.service; do
	echo "########## ${u%.service}"
	t systemctl cat "$u" 2>&1
done

sec nics
ip -br link
ip -4 -br addr
for d in $(ip -o link | awk -F': ' '{print $2}' | sed 's/@.*//'); do
	kind=$(ip -d -o link show dev "$d" | grep -o -E ' (veth|macvlan|ipvlan|vlan|bridge|dummy|wireguard) ' | head -1 | tr -d ' ')
	drv=$(basename "$(readlink "/sys/class/net/$d/device/driver" 2>/dev/null)" 2>/dev/null)
	echo "  $d kind=${kind:-none} driver=${drv:--}"
done
echo "netplan: $(ls /etc/netplan 2>/dev/null | tr '\n' ' ')"

sec slots
f=$(ls /etc/wg-quick-ns.env.wg* 2>/dev/null | head -1)
echo "env keys ($f): $(sed 's/=.*//' "$f" 2>/dev/null | tr '\n' ' ')"
echo "ns slot ext_ip/cidr dev dev_kind wg_port oss_port wg_peers"
ROWS=""
for ns in $NSLIST; do
	i=${ns#ns}
	env=/etc/wg-quick-ns.env.$i
	dev=$(envval "$env" EXT_DEV)
	ip=$(envval "$env" EXT_IP)
	cidr=$(envval "$env" EXT_CIDR)
	oss=$(envval "$env" OUTLINE_SS_PORT)
	kind=$(t ip -n "$ns" -d -o link show dev "$dev" 2>/dev/null | grep -o -E ' (veth|macvlan|ipvlan) ' | tr -d ' ')
	wgp=$(t ip netns exec "$ns" wg show "$i" listen-port 2>/dev/null)
	peers=$(t ip netns exec "$ns" wg show "$i" peers 2>/dev/null | grep -c .)
	row="$ns $i $ip/$cidr $dev ${kind:-nic} ${wgp:--} ${oss:--} $peers"
	echo "$row"
	ROWS="$ROWS$row
"
done
echo
echo "listening sockets per slot (proto local):"
for ns in $NSLIST; do
	echo "  $ns: $(t ip netns exec "$ns" ss -Hlntu 2>/dev/null | awk '{print $1 "/" $5}' | sort -u | tr '\n' ' ')"
done

sec collisions
echo "WireGuard ports used by more than one slot on this node:"
echo "$ROWS" | awk 'NF {print $6}' | grep -v '^-$' | sort | uniq -c | awk '$1 > 1'
echo "Outline ports used by more than one slot on this node:"
echo "$ROWS" | awk 'NF {print $7}' | grep -v '^-$' | sort | uniq -c | awk '$1 > 1'
echo "WireGuard port range: $(echo "$ROWS" | awk 'NF && $6 != "-" {print $6}' | sort -n | sed -n '1p;$p' | tr '\n' ' ')"
echo "Outline port range:   $(echo "$ROWS" | awk 'NF && $7 != "-" {print $7}' | sort -n | sed -n '1p;$p' | tr '\n' ' ')"

sec sni
f=$(ls /etc/nginx.wg*.sni_list 2>/dev/null | head -1)
echo "format sample ($f):"
head -5 "$f" 2>/dev/null | sed 's/^/  /'
echo "names per slot:"
for f in /etc/nginx.wg*.sni_list; do
	[ -f "$f" ] || continue
	s=${f#/etc/nginx.}; s=${s%.sni_list}
	echo "  $s $(awk 'NF {print $1}' "$f" | sort -u | grep -c .)"
done
echo "names present in more than one slot (count name):"
for f in /etc/nginx.wg*.sni_list; do
	[ -f "$f" ] && awk 'NF {print $1}' "$f" | sort -u
done | sort | uniq -c | awk '$1 > 1' | sort -rn | head -40
echo "total names: $(cat /etc/nginx.wg*.sni_list 2>/dev/null | awk 'NF {print $1}' | sort -u | grep -c .)"

sec xray
first=1
for ns in $NSLIST; do
	i=${ns#ns}
	c=/opt/xray-$i/config.json
	[ -f "$c" ] || { echo "$i no-config"; continue; }
	echo "$i $(jq -c '[.inbounds[] | {tag, listen, port, protocol,
		sec: .streamSettings.security,
		sni: (.streamSettings.realitySettings.serverNames // [] | length),
		dest: .streamSettings.realitySettings.dest,
		sids: (.streamSettings.realitySettings.shortIds // [] | length),
		clients: (.settings.clients // [] | length),
		fallbacks: (.settings.fallbacks // [] | length)}]' "$c" 2>&1)"
	if [ $first = 1 ]; then
		echo "  policy/routing/outbounds of $i:"
		jq -c '{policy, rules: (.routing.rules // [] | length),
			outbounds: [.outbounds[]? | {tag, protocol}]}' "$c" 2>&1 | sed 's/^/  /'
		first=0
	fi
done

sec usage
echo "established TCP by service, distinct client IPs on 443 and Outline, counters since slot start"
echo "ns active_since 443 443_ips xray10444 cloak10443 ovpn1194 oss oss_ips tun_rx/tx wg_rx/tx lea_dir_pkts units(ovpn,cloak)"
for ns in $NSLIST; do
	i=${ns#ns}
	env=/etc/wg-quick-ns.env.$i
	ip=$(envval "$env" EXT_IP)
	oss=$(envval "$env" OUTLINE_SS_PORT)
	since=$(t systemctl show -p ActiveEnterTimestamp --value "wg-quick-ns@$i" 2>/dev/null | awk '{print $2 "T" $3}')
	conn=$(t ip netns exec "$ns" ss -Htn state established 2>/dev/null | awk -v ip="$ip" -v oss="$oss" '
		{ l = $3; p = $4; sub(/:[0-9]+$/, "", p) }
		l == ip ":443"     { h++; hp[p] = 1 }
		l ~ /:10444$/      { x++ }
		l ~ /:10443$/      { c++ }
		l ~ /:1194$/       { o++ }
		l == ip ":" oss    { s++; sp[p] = 1 }
		END { for (k in hp) hi++; for (k in sp) si++
		      printf "%d %d %d %d %d %d %d", h, hi, x, c, o, s, si }')
	tun=$(for tn in $(t ip -n "$ns" -o link show 2>/dev/null | awk -F': ' '{print $2}' | sed 's/@.*//' | grep '^tun'); do
		t ip netns exec "$ns" cat "/sys/class/net/$tn/statistics/rx_bytes" "/sys/class/net/$tn/statistics/tx_bytes"
	done | awk '{s[NR % 2] += $1} END {printf "%d/%d", s[1], s[0]}')
	wgt=$(t ip netns exec "$ns" wg show "$i" transfer 2>/dev/null | awk '{r += $2; t += $3} END {printf "%d/%d", r, t}')
	lea=$(t ip netns exec "$ns" iptables -t nat -L POSTROUTING -n -v -x 2>/dev/null | awk '/LEA-DIR/ {print $1; exit}')
	units="$(t systemctl is-active "openvpn-ns@$i" 2>/dev/null),$(t systemctl is-active "cloak-ns@$i" 2>/dev/null)"
	echo "$ns ${since:--} $conn ${tun:-0/0} ${wgt:-0/0} ${lea:--} $units"
done

sec cloak
for ns in $NSLIST; do
	i=${ns#ns}
	c=/opt/cloak-$i/ck-server.json
	[ -f "$c" ] || { echo "$i no-config"; continue; }
	echo "$i $(jq -c '{ProxyBook, BindAddr, RedirAddr, bypass: (.BypassUID // [] | length)}' "$c" 2>&1)"
done
echo "outline lines mentioning 100.125.255.255 (first slot):"
f=$(ls /opt/outline-ss-wg*/outline-ss-server.config 2>/dev/null | head -1)
grep -n '100.125.255.255' "$f" 2>/dev/null | head -5 | sed 's/^/  /'
echo "outline ports declared in config (first slot): $(grep -E '^[[:space:]]*-?[[:space:]]*port:' "$f" 2>/dev/null | sort | uniq -c | tr -s ' ' | tr '\n' ';')"

sec dehydrated
echo "certs dir: $(find /etc/dehydrated/certs -maxdepth 1 -type l | grep -c .) symlinks, $(find /etc/dehydrated/certs -mindepth 1 -maxdepth 1 -type d | grep -c .) dirs"
n=0
for ns in $NSLIST; do
	i=${ns#ns}
	ip=$(envval "/etc/wg-quick-ns.env.$i" EXT_IP)
	echo "  $i -> $(readlink "/etc/dehydrated/certs/$i" 2>/dev/null || echo none)"
	# reverse.domains lookup for the first three slots only, exactly as the unit does it
	if [ $n -lt 3 ]; then
		key=$(printf '%s' "$ip" | gzip -1c | tail -c8 | hexdump -n4 -e '"%u"' 2>/dev/null)
		echo "    $ip key=${key:-none} TXT: $(t ip netns exec "$ns" dig +short "$key.reverse.domains" TXT @167.235.19.231 2>&1 | tr '\n' ' ')"
		n=$((n + 1))
	fi
done

sec wg-mng
ls -l /wg-mng.sh /wg-mng.error.log 2>&1
sha256sum /wg-mng.sh /etc/xray/xray-access-log.pl 2>&1
echo "----- /wg-mng.sh"
cat /wg-mng.sh 2>&1
echo "----- end"
