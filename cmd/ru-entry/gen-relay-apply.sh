#!/bin/sh
# gen-relay-apply.sh -- step 4 of Kostya's ru-entries-generator.md on the UFO entry, as he wrote it. Run as root ON THE ENTRY.
#
#   sh gen-relay-apply.sh -n      checks only: nft -c of the new config, what would be written
#   sh gen-relay-apply.sh -y      apply WITH a 300 s rollback timer; then, from a SECOND ssh session:
#                                   systemctl stop gen-relay-rollback.timer && systemctl enable nftables
#   sh gen-relay-apply.sh -off    rollback: table removed, forwarding off, files moved to /root
#
# Files: /etc/sysctl.d/90-gen-relay.conf (ip_forward=1), /etc/nftables.conf (only the include line; the original is
# kept as /etc/nftables.conf.orig-<date>), /etc/nftables.d/gen-relay.nft (from /root/gen-relay.nft).
set -eu
MODE=${1:-}; case "${MODE}" in -n|-y|-off) ;; *) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;; esac
[ "$(id -u)" = 0 ] || { echo "[-] run as root"; exit 1; }
SRC=/root/gen-relay.nft; DST=/etc/nftables.d/gen-relay.nft; CONF=/etc/nftables.conf; SYS=/etc/sysctl.d/90-gen-relay.conf
D=$(date -u +%Y%m%d)

if [ "${MODE}" = -off ]; then
	nft delete table inet gen_relay 2>/dev/null && echo "[ok] table gen_relay removed" || echo "[i] no table gen_relay"
	sysctl -q -w net.ipv4.ip_forward=0; [ -f "${SYS}" ] && mv "${SYS}" "/root/90-gen-relay.conf.off-${D}"
	[ -f "${DST}" ] && mv "${DST}" "/root/gen-relay.nft.off-${D}"
	echo "[ok] forwarding $(sysctl -n net.ipv4.ip_forward); nftables unit $(systemctl is-enabled nftables 2>&1) (left as is, the include has nothing to load)"
	exit 0
fi

[ -s "${SRC}" ] || { echo "[-] ${SRC} missing - scp gen-relay.nft first"; exit 1; }
# ADDRS: entry addresses that must be on ens3 (default = UFO; vg-ru-2: ADDRS="171.22.136.138 ... 171.22.136.146")
for a in ${ADDRS:-45.9.16.51 45.9.16.59 45.9.16.66 45.9.16.76}; do ip -4 -o addr show dev ens3 | grep -q " $a/" || { echo "[-] $a is not on ens3"; exit 1; }; done
TMPD=$(mktemp -d); mkdir -p "${TMPD}/nftables.d"; cp "${SRC}" "${TMPD}/nftables.d/gen-relay.nft"
printf '#!/usr/sbin/nft -f\ninclude "%s/nftables.d/*.nft"\n' "${TMPD}" > "${TMPD}/nftables.conf"
nft -c -f "${TMPD}/nftables.conf" && echo "[ok] nft -c: new config parses"
rm -rf "${TMPD}"

if [ "${MODE}" = -n ]; then
	echo "[-n] would write ${SYS} (net.ipv4.ip_forward = 1), ${DST}, and ${CONF} = include line only (original -> ${CONF}.orig-${D})"
	echo "[-n] current ${CONF} first lines:"; head -4 "${CONF}" | sed 's/^/      /'
	echo "[-n] then: rollback timer 300 s, nft -f ${CONF}"
	exit 0
fi

# -y
printf 'net.ipv4.ip_forward = 1\n' > "${SYS}"; sysctl -q -p "${SYS}"; echo "[ok] ip_forward=$(sysctl -n net.ipv4.ip_forward)"
mkdir -p /etc/nftables.d; cp "${SRC}" "${DST}"
[ -f "${CONF}.orig-${D}" ] || cp -a "${CONF}" "${CONF}.orig-${D}"
printf '#!/usr/sbin/nft -f\ninclude "/etc/nftables.d/*.nft"\n' > "${CONF}"
nft -c -f "${CONF}"
systemctl stop gen-relay-rollback.timer 2>/dev/null || true; systemctl reset-failed gen-relay-rollback.timer gen-relay-rollback.service 2>/dev/null || true
systemd-run --quiet --on-active=300 --unit=gen-relay-rollback /usr/sbin/nft delete table inet gen_relay
nft -f "${CONF}"
echo "[ok] loaded; rollback in 300 s unless stopped. Tables now: $(nft list tables | tr '\n' ' ')"
echo ">>> NOW from a SECOND ssh session: systemctl stop gen-relay-rollback.timer && systemctl enable nftables"
