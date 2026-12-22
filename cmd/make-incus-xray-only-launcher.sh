#!/bin/sh
# make-incus-xray-only-launcher.sh -- a NEW copy of Oleg's incus launcher whose endpoint payload builds
# a server like 10.30.3: one brigade per address, one xray per slot for VLESS + Shadowsocks, F36.
#
# Nothing that exists is changed: /root/incus-vpn and the stock payload stay as they are. The copy gets
#   - the launcher without state or secrets (no tfstate, tfvars, .terraform, .secrets);
#   - payloads/control -> the same stock control payload (symlink, as in the original);
#   - payloads/endpoint = a real copy of the stock endpoint payload (without .git) with the reference
#     files of Oleg-xray-only-incus-2026-11-13 on top (wg-mng 0001+0002, units, xray-p0, our two tools);
#   - bootstrap/endpoint.sh + two lines before the completion marker: `slot-xray-only setup` and
#     `slot-sni-default prep` (units and timers only; no slot is switched until a brigade arrives);
#   - README-xray-only.md (the package README).
#
# Run as root on the head node:
#   sh make-incus-xray-only-launcher.sh            -> /root/incus-vpn-xray-only-20261113
#   SRC=... PKG=... DST=... sh make-incus-xray-only-launcher.sh
# PKG = the unpacked package (its SHA256SUMS is checked first).
set -eu
SRC=${SRC:-/root/incus-vpn}
PKG=${PKG:-/root/Oleg-xray-only-incus-2026-11-13.unz/Oleg-xray-only-incus-2026-11-13}
DST=${DST:-/root/incus-vpn-xray-only-20261113}
MARK='touch /var/lib/vpn-bootstrap-complete'
die() { echo "[-] $*" >&2; exit 1; }

[ ! -e "$DST" ] || die "$DST exists; choose another DST"
[ -f "$SRC/bootstrap/endpoint.sh" ] && [ -f "$SRC/scripts/provision.py" ] || die "$SRC is not the launcher"
EP_SRC=$(readlink -f "$SRC/payloads/endpoint"); CT_SRC=$(readlink -f "$SRC/payloads/control")
[ -f "$EP_SRC/wg-mng.sh" ] && [ -f "$EP_SRC/etc/systemd/system/wg-mng.socket" ] || die "stock endpoint payload not found: $EP_SRC"
[ -d "$CT_SRC" ] || die "stock control payload not found: $CT_SRC"
[ "$(grep -cxF "$MARK" "$SRC/bootstrap/endpoint.sh")" = 1 ] || die "completion marker not found once in endpoint.sh"
(cd "$PKG" && sha256sum -c --quiet SHA256SUMS) || die "package checksums failed: $PKG"
F=$PKG/files/endpoint-container

mkdir "$DST"
tar -C "$SRC" --exclude=./payloads --exclude=./.secrets --exclude='./terraform.tfstate*' --exclude='./.terraform*' \
	--exclude='./terraform.tfvars*' --exclude='__pycache__' -cf - . | tar -C "$DST" -xpf -
mkdir "$DST/payloads"
ln -s "$CT_SRC" "$DST/payloads/control"
E=$DST/payloads/endpoint
mkdir "$E"
tar -C "$EP_SRC" --exclude=./.git -cf - . | tar -C "$E" -xpf -

install -m 0755 "$F/wg-mng.sh" "$F/wg-front.sh" "$F/wg-legacy-off.sh" "$E/"
install -m 0644 "$F/etc/systemd/system/wg-quick-ns@.service" "$F/etc/systemd/system/xray-ns@.service" \
	"$F/etc/systemd/system/dehydrated-ns@.service" "$E/etc/systemd/system/"
mkdir -p "$E/opt/xray-p0" "$E/usr/local/sbin"
install -m 0755 "$F/opt/xray-p0/xray" "$E/opt/xray-p0/xray"
install -m 0755 "$F/usr/local/sbin/slot-xray-only" "$F/usr/local/sbin/slot-sni-default" "$E/usr/local/sbin/"

awk -v m="$MARK" '$0 == m {
	print "# xray-only + F36 as on 10.30.3 (README-xray-only.md): units and timers only; slots switch after a brigade arrives"
	print "/usr/local/sbin/slot-xray-only setup >> /install.log 2>&1"
	print "/usr/local/sbin/slot-sni-default prep >> /install.log 2>&1"
} {print}' "$SRC/bootstrap/endpoint.sh" > "$DST/bootstrap/endpoint.sh"
chmod 0755 "$DST/bootstrap/endpoint.sh"
cp "$PKG/README.md" "$DST/README-xray-only.md"

# every overlaid file must equal the package, and nothing else in the launcher may differ from the original
(cd "$F" && find . -type f | sort) | while read -r f; do
	cmp -s "$F/$f" "$E/$f" || die "payload differs from the package: $f"
done
d=$(diff -rq -x payloads -x .secrets -x 'terraform.tfstate*' -x '.terraform*' -x 'terraform.tfvars*' -x __pycache__ \
	-x README-xray-only.md "$SRC" "$DST" | grep -v 'bootstrap/endpoint.sh differ' || true)
[ -z "$d" ] || die "unexpected differences: $d"
echo "[i] $DST ready"
echo "    endpoint payload: $(find "$E" -type f | wc -l) files, $(cd "$F" && find . -type f | wc -l) from the package"
echo "    bootstrap/endpoint.sh: +$(($(wc -l < "$DST/bootstrap/endpoint.sh") - $(wc -l < "$SRC/bootstrap/endpoint.sh"))) lines"
diff "$SRC/bootstrap/endpoint.sh" "$DST/bootstrap/endpoint.sh" || true
