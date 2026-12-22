#!/bin/sh
#
# Turn ONE empty incus pair into a two-seat pair, exactly like the pilot
# 10.30.2.4/.5 (28.10): DB rows (16 public + 16 identities, pair left INACTIVE),
# fdcc identity links on both containers, patches 0001+0002 and /etc/wg-front.map
# on the endpoint, pairs.shared_seats rows for DNS. No brigade is created or moved.
#
# Run on the head node as vgadmin, from a directory holding:
#   vg-identity-links  vg-identity-links.service  patch-set.tar
#   lab-patch-deploy.sh  shared-seats-sql.sh
#
#   seat-pair-setup.sh plan  <control_ip>   read-only: show what would be done
#   seat-pair-setup.sh apply <control_ip>   do it; every step skips what is already done
#   seat-pair-setup.sh check <control_ip>   read-only: verify; last line PAIR OK / PAIR NOT OK
#
# The endpoint is control + 1. Its public addresses come from its /ip_wan.txt.
# SEAT_IDS maps each purchased /24 to its identity /24; the host part mirrors:
#   SEAT_IDS="174.140.204=198.18.1 67.203.37=198.18.2"
#
# Refuses a pair whose endpoint has slots, or that is active in the DB: those
# carry users, and this script is only for empty pairs.

set -u

MODE="${1:-}"
C="${2:-}"
case "${MODE}" in plan|apply|check) ;; *) echo "usage: $0 plan|apply|check <control_ip>" >&2; exit 1 ;; esac
echo "${C}" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]*[02468]$' || { echo "control ip must be an even address: ${C}" >&2; exit 1; }
: "${SEAT_IDS:?set SEAT_IDS, e.g. SEAT_IDS=\"174.140.204=198.18.1 67.203.37=198.18.2\"}"

BASE="$(cd "$(dirname "$0")" && pwd)"
KEY="${SSH_KEY:-${HOME}/.ssh/id_ecdsa.preprod}"
SSHO="-o IdentitiesOnly=yes -o IdentityFile=${KEY} -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
DB="${DBNAME:-vgrealm}"
ADMIN="${ADMIN_DIR:-/opt/vg-dc-admin}"
PATCH_SHA="45cc117c769815d00b364f63abf3c0919928f1212fc26c21c0bef0c0b25cd9fd"
# sha256 (12 chars) of the patched endpoint files, after-0002
AFTER="0b381f88940b /wg-mng.sh
1ca0bf0b4bcb /etc/systemd/system/wg-quick-ns@.service
c9f2ece870d0 /etc/systemd/system/xray-ns@.service
447c372c07ce /etc/systemd/system/dehydrated-ns@.service"

E="${C%.*}.$((${C##*.} + 1))"

die()  { echo "!!! $*" >&2; exit 1; }
say()  { echo "== $*"; }
rsh()  { h="$1"; shift; ssh ${SSHO} "ubuntu@${h}" "$@"; }
sql()  { psql -d "${DB}" -X -q -t -A -v ON_ERROR_STOP=1 -c "$1"; }
push() { rsh "$1" "cat > /tmp/seat-$(basename "$2")" < "$2" || die "copy $2 to $1 failed"; }

# a.b.c.d -> fdcc:<ab>:<cd>::<suffix>, as vg-identity-links and wg-mng.sh write it
fdcc_of() { echo "$1" | awk -F. -v s="$2" '{ printf "fdcc:%x:%x::%s\n", $1 * 256 + $2, $3 * 256 + $4, s }'; }

v_of() {
	for m in ${SEAT_IDS}; do
		[ "${m%%=*}" = "${1%.*}" ] && { echo "${m#*=}.${1##*.}"; return 0; }
	done
	return 1
}

for f in vg-identity-links vg-identity-links.service patch-set.tar lab-patch-deploy.sh shared-seats-sql.sh; do
	[ -s "${BASE}/${f}" ] || die "missing ${BASE}/${f}"
done

# --- what the pair is -------------------------------------------------------

X="$(rsh "${E}" 'cat /ip_wan.txt' 2>/dev/null | tr -s ', \t' '\n\n\n' | cut -d/ -f1 \
	| grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$')"
# kept in /ip_wan.txt order (wan0, wan1, ...), as the pilot map was
[ -n "${X}" ] || die "no public addresses in ${E}:/ip_wan.txt"
N="$(echo "${X}" | wc -l | tr -d ' ')"
[ "${N}" -ge 1 ] && [ "${N}" -le 16 ] || die "${N} public addresses on ${E}, expected 1..16"

V=""
for x in ${X}; do
	v="$(v_of "${x}")" || die "no identity /24 for ${x} in SEAT_IDS"
	V="${V}${V:+
}${v}"
done

SLOTS="$(rsh "${E}" 'ls /etc/wg-quick-ns.env.wg* 2>/dev/null | wc -l' | tr -d ' ')"
HOSTS="$(rsh "${C}" hostname) / $(rsh "${E}" hostname)"
CSV_V="$(echo "${V}" | sed "s/.*/'&'/" | paste -sd, -)"
PAIR="$(sql "SELECT p.is_active, coalesce(p.router_nacl_pubkey, '') <> '', coalesce(p.ssh_ed25519_pubkey, '') <> '',
	(SELECT count(*) FROM pairs.pairs_endpoints_ipv4 pei WHERE pei.pair_id = p.pair_id)
	FROM pairs.pairs p WHERE p.control_ip = '${C}'")"
TAKEN="$(sql "SELECT count(*) FROM pairs.pairs_endpoints_ipv4 pei JOIN pairs.pairs p ON p.pair_id = pei.pair_id
	WHERE pei.endpoint_ipv4 IN (${CSV_V}) AND p.control_ip <> '${C}'")"

say "pair ${C} / ${E} (${HOSTS}): ${N} public, $(echo "${X}" | head -1)..$(echo "${X}" | tail -1) <-> $(echo "${V}" | head -1)..$(echo "${V}" | tail -1)"
say "endpoint slots: ${SLOTS}; db: ${PAIR:-not registered} (active|router key|ssh key|addrs); identities held by other pairs: ${TAKEN}"

[ "${TAKEN}" = "0" ] || die "some identities already belong to another pair"
if [ "${MODE}" != "check" ]; then
	[ "${SLOTS}" = "0" ] || die "endpoint ${E} has ${SLOTS} slots: this script is for empty pairs only"
	case "${PAIR}" in t\|*) die "pair ${C} is ACTIVE in the DB: refusing" ;; esac
fi

# --- generated files --------------------------------------------------------

W="$(mktemp -d "/tmp/seat-${C}.XXXXXX")"
trap 'rm -rf "${W}"' EXIT

for s in 2 3; do
	{
		echo "# fdcc control links of the virtual identities of pair ${C} (second seats of $(echo "${X}" | head -1)-$(echo "${X}" | tail -1))"
		echo "DEV=ctrl0"
		echo "SUFFIX=${s}"
		echo "IDS=\"$(echo "${V}" | paste -sd' ' -)\""
	} > "${W}/identity-links.${s}"
done

{
	echo "# /etc/wg-front.map - pair ${C} (${HOSTS#* / } ${E}): every public address is a two-seat address"
	echo "# <brigade ipv4> <shared public ipv4>"
	for x in ${X}; do echo "${x} ${x}"; done
	for x in ${X}; do echo "$(v_of "${x}") ${x}"; done
} > "${W}/wg-front.map"

if [ "${MODE}" = "plan" ]; then
	say "add_pair: ${ADMIN}/add_pair.sh <new uuid> ${C} \" \" <${N} public> <${N} identities>"
	say "config_pair: SSH_KEY=${KEY} ${ADMIN}/config_pair.sh -net ${C}/32   (no -e: stays inactive)"
	say "control ${C}: /etc/vg-identity-links"; cat "${W}/identity-links.2"
	say "endpoint ${E}: /etc/vg-identity-links"; cat "${W}/identity-links.3"
	say "endpoint ${E}: patches 0001+0002 (patch-set.tar) and /etc/wg-front.map ($(grep -c '^[0-9]' "${W}/wg-front.map") lines):"
	cat "${W}/wg-front.map"
	say "plan only, nothing changed"
	exit 0
fi

# --- apply ------------------------------------------------------------------

if [ "${MODE}" = "apply" ]; then
	if [ -z "${PAIR}" ]; then
		say "db: add_pair"
		# shellcheck disable=SC2086
		"${ADMIN}/add_pair.sh" "$(uuidgen)" "${C}" " " ${X} ${V} > "${W}/add_pair.log" 2>&1 \
			|| { cat "${W}/add_pair.log"; die "add_pair failed"; }
	fi
	case "$(sql "SELECT coalesce(router_nacl_pubkey, '') <> '' AND coalesce(ssh_ed25519_pubkey, '') <> '' FROM pairs.pairs WHERE control_ip = '${C}'")" in
	t) say "db: config_pair already done" ;;
	*)
		say "db: config_pair (no -e)"
		SSH_KEY="${KEY}" "${ADMIN}/config_pair.sh" -net "${C}/32" > "${W}/config_pair.log" 2>&1 \
			|| { cat "${W}/config_pair.log"; die "config_pair failed"; }
		grep -E '^\[-\]|Failed: [1-9]' "${W}/config_pair.log" && { cat "${W}/config_pair.log"; die "config_pair reported failures"; }
		;;
	esac

	for h in "${C}" "${E}"; do
		[ "${h}" = "${C}" ] && s=2 || s=3
		say "${h}: identity links ::${s}"
		push "${h}" "${BASE}/vg-identity-links"
		push "${h}" "${BASE}/vg-identity-links.service"
		cp "${W}/identity-links.${s}" "${W}/identity-links.conf"
		push "${h}" "${W}/identity-links.conf"
		rsh "${h}" 'sudo install -o root -g root -m 0755 /tmp/seat-vg-identity-links /usr/local/sbin/vg-identity-links \
			&& sudo install -o root -g root -m 0644 /tmp/seat-vg-identity-links.service /etc/systemd/system/vg-identity-links.service \
			&& sudo install -o root -g root -m 0644 /tmp/seat-identity-links.conf /etc/vg-identity-links \
			&& sudo systemctl daemon-reload && sudo systemctl enable --now vg-identity-links \
			&& sudo /usr/local/sbin/vg-identity-links start' || die "identity links on ${h} failed"
	done

	if [ "$(rsh "${E}" 'sudo sha256sum /wg-mng.sh' | cut -c1-12)" = "$(echo "${AFTER}" | head -1 | cut -d' ' -f1)" ]; then
		say "${E}: patches already installed"
	else
		say "${E}: patches 0001+0002"
		push "${E}" "${BASE}/patch-set.tar"
		push "${E}" "${BASE}/lab-patch-deploy.sh"
		[ "$(rsh "${E}" 'sha256sum /tmp/seat-patch-set.tar' | cut -d' ' -f1)" = "${PATCH_SHA}" ] || die "patch-set.tar arrived damaged on ${E}"
		rsh "${E}" 'sudo sh /tmp/seat-lab-patch-deploy.sh install /tmp/seat-patch-set.tar' || die "patch install on ${E} failed"
	fi

	say "${E}: /etc/wg-front.map"
	push "${E}" "${W}/wg-front.map"
	rsh "${E}" 'sudo install -o root -g root -m 0644 /tmp/seat-wg-front.map /etc/wg-front.map' || die "map install on ${E} failed"

	say "db: shared_seats"
	sh "${BASE}/shared-seats-sql.sh" add "${W}/wg-front.map" | psql -d "${DB}" -X -q -v ON_ERROR_STOP=1 > "${W}/seats.log" 2>&1 \
		|| { cat "${W}/seats.log"; die "shared_seats rows failed"; }
fi

# --- check (also the end of apply) ------------------------------------------

bad=0
fail() { echo "  FAIL: $*"; bad=1; }
ok()   { echo "  ok:   $*"; }

say "check ${C} / ${E}"
PAIR="$(sql "SELECT p.is_active, coalesce(p.router_nacl_pubkey, '') <> '', coalesce(p.ssh_ed25519_pubkey, '') <> '',
	(SELECT count(*) FROM pairs.pairs_endpoints_ipv4 pei WHERE pei.pair_id = p.pair_id)
	FROM pairs.pairs p WHERE p.control_ip = '${C}'")"
[ "${PAIR}" = "f|t|t|$((2 * N))" ] && ok "db pair inactive, keys set, $((2 * N)) addresses" || fail "db pair is [${PAIR}], want [f|t|t|$((2 * N))]"

for h in "${C}" "${E}"; do
	up="$(rsh "${h}" 'sudo /usr/local/sbin/vg-identity-links status' 2>/dev/null | grep -c '^  up ')"
	[ "${up}" = "${N}" ] && ok "${h} identity links ${up}/${N} up" || fail "${h} identity links ${up}/${N} up"
	en="$(rsh "${h}" 'systemctl is-enabled vg-identity-links' 2>/dev/null)"
	[ "${en}" = "enabled" ] && ok "${h} vg-identity-links enabled" || fail "${h} vg-identity-links is ${en}"
done

have="$(rsh "${E}" 'sudo sha256sum /wg-mng.sh /etc/systemd/system/wg-quick-ns@.service /etc/systemd/system/xray-ns@.service /etc/systemd/system/dehydrated-ns@.service' 2>/dev/null | awk '{ print substr($1, 1, 12), $2 }')"
[ "${have}" = "${AFTER}" ] && ok "${E} patched files match after-0002" || { fail "${E} patched files differ:"; echo "${have}" | sed 's/^/        /'; }

lines="$(rsh "${E}" 'grep -c "^[0-9]" /etc/wg-front.map' 2>/dev/null)"
[ "${lines}" = "$((2 * N))" ] && ok "${E} wg-front.map ${lines} lines" || fail "${E} wg-front.map has ${lines:-no} lines, want $((2 * N))"

seats="$(sql "SELECT count(*) FROM pairs.shared_seats WHERE identity_ipv4 IN (${CSV_V})")"
[ "${seats}" = "${N}" ] && ok "shared_seats ${seats}/${N}" || fail "shared_seats ${seats}/${N}"

v1="$(echo "${V}" | head -1)"
x1="$(echo "${X}" | head -1)"
for a in "$(fdcc_of "${v1}" 3)" "$(fdcc_of "${x1}" 3)"; do
	r="$(rsh "${C}" "curl -6 -s -m 5 'http://[${a}]:8080/'" 2>/dev/null)"
	case "${r}" in *unimplemented*) ok "${C} -> wg-mng [${a}]" ;; *) fail "${C} -> wg-mng [${a}] answered [${r}]" ;; esac
done

[ "${bad}" = 0 ] && echo "PAIR OK ${C}" || { echo "PAIR NOT OK ${C}"; exit 2; }
