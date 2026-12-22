#!/bin/sh
# lab-xray-binary.sh -- run the lab slots' xray from a test binary (newer release), reversibly.
#
# The fleet's xray comes from the apt repo (/usr/sbin/xray, 25.5.16). For the lab pair we try a
# newer release without touching the package: the binary sits in /opt/xray-test/xray and a systemd
# drop-in for the named slots points ExecStart at it. Nothing else in the unit changes (the
# ExecStartPre chain that sets Reality dest stays as is).
#
# Head node (vgadmin), once per version -- download, verify against the release .dgst, upload:
#   V=v26.10.31; mkdir -p ~/xray-$V && cd ~/xray-$V \
#     && curl -fsSLO https://github.com/XTLS/Xray-core/releases/download/$V/Xray-linux-64.zip \
#     && curl -fsSLO https://github.com/XTLS/Xray-core/releases/download/$V/Xray-linux-64.zip.dgst \
#     && echo "expected $(awk -F'= ' '/^SHA2-256/ {print $2}' Xray-linux-64.zip.dgst)" \
#     && echo "actual   $(sha256sum Xray-linux-64.zip | cut -d' ' -f1)" \
#     && python3 -c 'import zipfile; zipfile.ZipFile("Xray-linux-64.zip").extract("xray")' && chmod +x xray && ./xray version | head -n 1
#   ssh -o BatchMode=yes -i ~/.ssh/id_ecdsa.preprod ubuntu@10.30.17.69 'sudo install -d -m 0755 /opt/xray-test && sudo tee /opt/xray-test/xray >/dev/null && sudo chmod 0755 /opt/xray-test/xray' < ~/xray-$V/xray
# Then, on the endpoint as root (stdin pattern):
#   ssh ... ubuntu@10.30.17.69 'sudo sh -s -- use wg0 wg1' < lab-xray-binary.sh      switch slots to it
#   ssh ... ubuntu@10.30.17.69 'sudo sh -s -- status wg0 wg1' < lab-xray-binary.sh   which binary runs
#   ssh ... ubuntu@10.30.17.69 'sudo sh -s -- revert wg0 wg1' < lab-xray-binary.sh   back to /usr/sbin/xray
# Each switch restarts that slot's xray: a few seconds of VLESS reconnects for that brigade only.
BIN=/opt/xray-test/xray
mode=${1:?usage: use|status|revert wgN [wgN...]}; shift
[ $# -ge 1 ] || { echo "name the slots"; exit 1; }
case "$mode" in
use)
	[ -x "$BIN" ] || { echo "$BIN missing — upload it first"; exit 1; }
	"$BIN" version | head -n 1 || { echo "$BIN does not run"; exit 1; }
	setcap CAP_NET_BIND_SERVICE=+eip "$BIN"
	orig=$(systemctl cat xray-ns@wg0 2>/dev/null | grep '^ExecStart=' | head -n 1)
	[ -n "$orig" ] || { echo "cannot read the unit's ExecStart"; exit 1; }
	new=$(printf '%s' "$orig" | sed "s#/usr/sbin/xray run#${BIN} run#")
	[ "$new" != "$orig" ] || { echo "ExecStart has no /usr/sbin/xray run to replace"; exit 1; }
	for n in "$@"; do
		d=/etc/systemd/system/xray-ns@$n.service.d; mkdir -p "$d"
		printf '[Service]\nExecStart=\n%s\n' "$new" > "$d/10-lab-binary.conf"
	done
	systemctl daemon-reload
	for n in "$@"; do systemctl restart "xray-ns@$n"; sleep 2; p=$(pgrep -x xray -a | grep -- "/opt/xray-$n/" | cut -d' ' -f1 | head -n 1); echo "$n: $(systemctl is-active xray-ns@$n) pid=${p:--} exe=$( [ -n "$p" ] && readlink /proc/$p/exe )"; done ;;
status)
	for n in "$@"; do p=$(pgrep -x xray -a | grep -- "/opt/xray-$n/" | cut -d' ' -f1 | head -n 1); printf '%s: %s pid=%s exe=%s drop-in=%s\n' "$n" "$(systemctl is-active xray-ns@$n)" "${p:--}" "$( [ -n "$p" ] && readlink /proc/$p/exe )" "$( [ -f /etc/systemd/system/xray-ns@$n.service.d/10-lab-binary.conf ] && echo yes || echo no )"; done
	[ -x "$BIN" ] && "$BIN" version | head -n 1; /usr/sbin/xray version | head -n 1 ;;
revert)
	for n in "$@"; do rm -f "/etc/systemd/system/xray-ns@$n.service.d/10-lab-binary.conf"; rmdir "/etc/systemd/system/xray-ns@$n.service.d" 2>/dev/null; done
	systemctl daemon-reload
	for n in "$@"; do systemctl restart "xray-ns@$n"; sleep 2; p=$(pgrep -x xray -a | grep -- "/opt/xray-$n/" | cut -d' ' -f1 | head -n 1); echo "$n: $(systemctl is-active xray-ns@$n) exe=$( [ -n "$p" ] && readlink /proc/$p/exe )"; done ;;
*) echo "usage: use|status|revert wgN..."; exit 1 ;;
esac
