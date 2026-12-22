#!/bin/sh
# gen-relay-apply2.sh -- load a new gen-relay.nft on the UFO entry with a rollback that RESTORES THE PREVIOUS
# ruleset. Run as root ON THE ENTRY. Written 10.12 next to gen-relay-apply.sh (that one stays as it is): its
# timer runs `nft delete table inet gen_relay`, which drops EVERY entry address at once, real brigades included.
#
#   sh gen-relay-apply2.sh -n          checks only: nft -c of /root/gen-relay.nft, the hashes old -> new
#   sh gen-relay-apply2.sh -y          save the live file as /root/gen-relay.nft.prev, load the new one, arm a
#                                      300 s timer that puts .prev back; then from a NEW ssh session:
#                                        systemctl stop gen-relay-rollback.timer
#   sh gen-relay-apply2.sh -restore    put /root/gen-relay.nft.prev back now (also what the timer runs)
#
# Loading replaces only the table gen_relay (the file starts with `table ...; delete table ...`), in one
# transaction; connections already set up keep their NAT in conntrack and are not cut.
set -eu
MODE=${1:-}; case "${MODE}" in -n|-y|-restore) ;; *) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;; esac
[ "$(id -u)" = 0 ] || { echo "[-] run as root"; exit 1; }
SRC=/root/gen-relay.nft; DST=/etc/nftables.d/gen-relay.nft; CONF=/etc/nftables.conf; PREV=/root/gen-relay.nft.prev
SELF=/root/gen-relay-apply2.sh
h() { sha256sum "$1" 2>/dev/null | cut -c1-8; }
check() { # nft -c of $1 as if it were the live file
	T=$(mktemp -d); mkdir -p "$T/nftables.d"; cp "$1" "$T/nftables.d/gen-relay.nft"
	printf '#!/usr/sbin/nft -f\ninclude "%s/nftables.d/*.nft"\n' "$T" > "$T/nftables.conf"
	nft -c -f "$T/nftables.conf"; r=$?; rm -rf "$T"; return $r
}
grep -q 'include "/etc/nftables.d/\*.nft"' "${CONF}" || { echo "[-] ${CONF} does not include /etc/nftables.d - set up with gen-relay-apply.sh first"; exit 1; }
[ "$(sysctl -n net.ipv4.ip_forward)" = 1 ] || { echo "[-] ip_forward is off - set up with gen-relay-apply.sh first"; exit 1; }

if [ "${MODE}" = -restore ]; then
	[ -s "${PREV}" ] || { echo "[-] no ${PREV}"; exit 1; }
	check "${PREV}" || { echo "[-] ${PREV} does not parse, live ruleset left as it is"; exit 1; }
	cp "${PREV}" "${DST}" && nft -f "${CONF}"
	echo "[ok] restored $(h "${PREV}"): $(nft list table inet gen_relay | grep -c 'dnat ip to') dnat rules"
	exit 0
fi

[ -s "${SRC}" ] || { echo "[-] ${SRC} missing - scp gen-relay.nft first"; exit 1; }
# ADDRS: entry addresses that must be on ens3 (default = UFO; vg-ru-2: ADDRS="171.22.136.138 ... 171.22.136.146")
for a in ${ADDRS:-45.9.16.51 45.9.16.59 45.9.16.66 45.9.16.76}; do ip -4 -o addr show dev ens3 | grep -q " $a/" || { echo "[-] $a is not on ens3"; exit 1; }; done
check "${SRC}" && echo "[ok] nft -c: new file parses"
echo "[i] live $(h "${DST}") -> new $(h "${SRC}"), dnat rules $(grep -c 'dnat ip to' "${DST}") -> $(grep -c 'dnat ip to' "${SRC}")"
[ "${MODE}" = -n ] && exit 0

cp -a "${DST}" "${PREV}"; cp -a "${DST}" "${PREV}-$(date -u +%Y%m%d-%H%M%S)"
[ "$(readlink -f "$0")" = "${SELF}" ] || cp "$0" "${SELF}"
systemctl stop gen-relay-rollback.timer 2>/dev/null || true
systemctl reset-failed gen-relay-rollback.timer gen-relay-rollback.service 2>/dev/null || true
systemd-run --quiet --on-active=300 --unit=gen-relay-rollback /bin/sh "${SELF}" -restore
cp "${SRC}" "${DST}" && nft -f "${CONF}"
echo "[ok] loaded $(h "${DST}"): $(nft list table inet gen_relay | grep -c 'dnat ip to') dnat rules; previous kept as ${PREV}"
echo ">>> within 300 s, from a NEW ssh session: systemctl stop gen-relay-rollback.timer   (else ${PREV} comes back)"
