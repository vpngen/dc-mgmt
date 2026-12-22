#!/bin/sh
# lab-patch-deploy.sh - install the Oleg-shared-ip-patches file set on ONE test endpoint,
# and put the original files back afterwards.
#
#   sh lab-patch-deploy.sh install <set.tar>   verify, back up, install
#   sh lab-patch-deploy.sh status              what is installed now
#   sh lab-patch-deploy.sh restore             put the backed-up originals back
#
# <set.tar> holds orig/ (the files the patches were made from), orig-incus/ (units as
# shipped in the incus image, where they differ) and after-0002/ (patches 0001 + 0002
# applied). install refuses unless the live files are exactly orig/ or orig-incus/
# (wg-mng.sh by sha256, the units ignoring blank lines, as their copies came from
# `systemctl cat`).
#
# Nothing is restarted. systemd re-reads the unit files (daemon-reload); a running slot
# keeps its current processes and uses the new units from its next start. /wg-mng.sh is
# replaced atomically, so a request in flight finishes with the old script.
# State and backups: /root/patch-lab.

set -u

ST=/root/patch-lab
UNITS="wg-quick-ns@.service xray-ns@.service dehydrated-ns@.service"
NEWFILES="wg-front.sh wg-legacy-off.sh"

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "[i] $*"; }

[ "$(id -u)" = 0 ] || die "run as root"

# cp to a temporary name in the same directory, then rename: never a half-written file
put() {
	src="$1"; dst="$2"; mode="$3"
	cp "$src" "$dst.new" && chown root:root "$dst.new" && chmod "$mode" "$dst.new" && mv -f "$dst.new" "$dst"
}

install_set() {
	tarball="$1"
	[ -f "$tarball" ] || die "usage: $0 install <set.tar>"
	[ -e "$ST" ] && die "$ST exists - restore first (or remove a finished run)"

	mkdir -p "$ST/set" "$ST/backup"
	tar -C "$ST/set" -xf "$tarball" --no-same-owner 2>/dev/null || die "cannot unpack $tarball"
	for f in wg-mng.sh $UNITS; do
		[ -f "$ST/set/orig/$f" ] && [ -f "$ST/set/after-0002/$f" ] || die "$f missing in the set"
	done

	# the live files must be the ones the patches were made from
	want=$(sha256sum "$ST/set/orig/wg-mng.sh" | cut -d' ' -f1)
	have=$(sha256sum /wg-mng.sh | cut -d' ' -f1)
	[ "$want" = "$have" ] || { rm -rf "$ST"; die "/wg-mng.sh is not the original (sha256 $have, expected $want)"; }
	# A unit may also match the incus image's variant (orig-incus/): there
	# wg-quick-ns@ already carries a hand-made NIC-return line (server 55,
	# 2026-10-19), which the patched unit replaces with its own.
	for u in $UNITS; do
		if diff -B -q "/etc/systemd/system/$u" "$ST/set/orig/$u" >/dev/null; then
			continue
		fi
		if [ -f "$ST/set/orig-incus/$u" ] && diff -B -q "/etc/systemd/system/$u" "$ST/set/orig-incus/$u" >/dev/null; then
			info "$u matches the incus variant"
			continue
		fi
		diff -B "/etc/systemd/system/$u" "$ST/set/orig/$u"
		rm -rf "$ST"
		die "/etc/systemd/system/$u differs from the original (see above)"
	done
	for f in $NEWFILES; do
		[ -e "/$f" ] && { rm -rf "$ST"; die "/$f already exists"; }
	done
	info "live files match the originals"

	cp -a /wg-mng.sh "$ST/backup/"
	for u in $UNITS; do cp -a "/etc/systemd/system/$u" "$ST/backup/"; done
	info "originals backed up in $ST/backup"

	put "$ST/set/after-0002/wg-mng.sh" /wg-mng.sh 0700 || die "install /wg-mng.sh failed - run: $0 restore"
	for f in $NEWFILES; do
		put "$ST/set/after-0002/$f" "/$f" 0700 || die "install /$f failed - run: $0 restore"
	done
	for u in $UNITS; do
		put "$ST/set/after-0002/$u" "/etc/systemd/system/$u" 0644 || die "install $u failed - run: $0 restore"
	done
	systemctl daemon-reload
	info "installed patches 0001+0002; nothing was restarted"
	status
}

status() {
	echo "== installed files (sha256, 12 chars)"
	for f in /wg-mng.sh /wg-front.sh /wg-legacy-off.sh; do
		if [ -f "$f" ]; then
			printf '  %-45s %s %s\n' "$f" "$(sha256sum "$f" | cut -c1-12)" "$(stat -c '%U:%G %a' "$f")"
		else
			printf '  %-45s absent\n' "$f"
		fi
	done
	for u in $UNITS; do
		printf '  %-45s %s\n' "/etc/systemd/system/$u" "$(sha256sum "/etc/systemd/system/$u" | cut -c1-12)"
	done
	if [ -d "$ST/set" ]; then
		echo "== reference (sha256, 12 chars): orig | after-0002"
		for f in wg-mng.sh $NEWFILES $UNITS; do
			o=$(sha256sum "$ST/set/orig/$f" 2>/dev/null | cut -c1-12); n=$(sha256sum "$ST/set/after-0002/$f" 2>/dev/null | cut -c1-12)
			printf '  %-28s %-12s | %s\n' "$f" "${o:--}" "${n:--}"
		done
	fi
	echo "== slots using a shared front: $(grep -l '^FRONT_DEV=' /etc/wg-quick-ns.env.wg* 2>/dev/null | sed 's#.*\.##' | tr '\n' ' ')"
}

restore() {
	[ -d "$ST/backup" ] || die "no backup in $ST"
	front=$(grep -l '^FRONT_DEV=' /etc/wg-quick-ns.env.wg* 2>/dev/null | sed 's#.*\.##' | tr '\n' ' ')
	[ -z "$front" ] || die "slots $front use a shared front; take them off it before restoring the originals"
	off=$(ls -d /opt/cloak-wg*.off-* /opt/openvpn-wg*.off-* 2>/dev/null | tr '\n' ' ')
	[ -z "$off" ] || echo "NOTE: Cloak/OpenVPN are still switched off for: $off (undo first with /wg-legacy-off.sh -u wgN while it is installed, or leave them off)"

	put "$ST/backup/wg-mng.sh" /wg-mng.sh 0700 || die "restore /wg-mng.sh failed"
	for u in $UNITS; do
		put "$ST/backup/$u" "/etc/systemd/system/$u" 0644 || die "restore $u failed"
	done
	for f in $NEWFILES; do rm -f "/$f"; done
	systemctl daemon-reload
	stamp=$(date +%Y%m%d-%H%M%S)
	mv "$ST" "$ST.done-$stamp"
	info "originals restored; state kept in $ST.done-$stamp"
	status
}

case "${1:-}" in
	install) install_set "${2:-}" ;;
	status)  status ;;
	restore) restore ;;
	*)       die "usage: $0 install <set.tar> | status | restore" ;;
esac
