#!/bin/sh
# 07-migr-defragnet-massive-cleanup-after-run.sh -- run the 03 cleanup for a
# batch that the 05 driver has already switched and whose reservation the
# driver released (it releases before judging the switch, so 03's purge and
# delete steps would find nothing).
#
# Per tag, stopping at the first failed check:
#   1. every brigade of the prepared snapshot is main on one of the reserved
#      slots, and has exactly one old (non-main) instance
#   2. the reservation rows are re-created for those slots
#   3. 03-migr-defragnet-massive-cleanup.sh -tag: purge the old instances on
#      their nodes, carry stats forward, delete the old rows, release
#   4. no old instance left, reservation gone
#
# Use it only for batches whose OLD slots must be freed quickly (the swap of
# small brigades down to blocked servers); batches moved UP from blocked
# servers keep their parked copies as before.
#
# Usage (as vgmigr): 07-migr-defragnet-massive-cleanup-after-run.sh [-n] tag [tag ...]

set -e

DRY=""
if [ "$1" = "-n" ]; then DRY="1"; shift; fi
[ $# -gt 0 ] || { echo "usage: $0 [-n] tag [tag ...]" >&2; exit 1; }

LOGDIR="${HOME}/migr-logs"
TMPDIR_MIGR="${HOME}/tmp"
DBNAME=${DBNAME:-"vgrealm"}
SCRIPTDIR=${SCRIPTDIR:-"${HOME}"}
mkdir -p "${LOGDIR}"
RUNLOG="${LOGDIR}/cleanup-after-run-$(date -u +%Y%m%d-%H%M%S).log"

log () { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" | tee -a "${RUNLOG}"; }
die () { log "[-] STOP: $*"; log "[-] halted; tags after this one were not touched"; exit 1; }

for tag in "$@"; do
	reserv="$(ls -t "${TMPDIR_MIGR}/${tag}-migr-reserv-"*.json 2>/dev/null | head -1)"
	plan="$(ls -t "${TMPDIR_MIGR}/${tag}-migr-plan-"*.json 2>/dev/null | head -1)"
	[ -n "${reserv}" ] && [ -n "${plan}" ] || die "${tag}: reservation or plan file missing in ${TMPDIR_MIGR}"
	dtmark="$(basename "${plan}" | sed 's/^.*-migr-plan-//; s/\.json$//')"
	prepared="${TMPDIR_MIGR}/${tag}-migr-prepared-${dtmark}.json"
	[ -s "${prepared}" ] || die "${tag}: prepared file missing: ${prepared}"
	if pgrep -f -- "05-migr-defragnet-massive-run.sh .* ${tag}\$" >/dev/null 2>&1; then
		die "${tag}: its driver is still running"
	fi
	grep -qs "=== ${tag} done ===" "${LOGDIR}"/*-chain.log "${LOGDIR}"/run-*.log || die "${tag}: no chain log shows '=== ${tag} done ===' (not switched, or not run by the driver)"

	resid="$(jq -r '.reservation_id' "${reserv}")"
	n="$(jq '.snaps | length' "${prepared}")"
	slots="$(jq -r '.plan[].slots[]' "${reserv}" | sed "s/.*/'&'/" | paste -sd, -)"
	[ -n "${slots}" ] || die "${tag}: no slots in ${reserv}"

	# 1. state checks ---------------------------------------------------------
	mains="$(psql -d "${DBNAME}" -tA -c "SELECT count(*) FROM brigades.brigades WHERE main AND endpoint_ipv4 IN (${slots});")"
	[ "${mains}" -ge 1 ] || die "${tag}: no main on the reserved slots (batch not switched)"
	if [ "${mains}" -lt "${n}" ]; then
		# a partial batch (06 -allow-partial): fewer copies than prepared were
		# switched; the others never left their live server and are not touched
		log "[!] ${tag}: ${mains} of ${n} prepared brigades are on the reserved slots (partial batch), cleaning those"
		n="${mains}"
	fi
	olds="$(psql -d "${DBNAME}" -tA -c "SELECT count(*) FROM brigades.brigades o WHERE NOT o.main AND o.brigade_id IN (SELECT brigade_id FROM brigades.brigades WHERE main AND endpoint_ipv4 IN (${slots}));")"
	[ "${olds}" -eq "${n}" ] || die "${tag}: ${olds} old instances for ${n} brigades; 03 handles exactly one per brigade, look before cleaning"
	exists="$(psql -d "${DBNAME}" -tA -c "SELECT count(*) FROM brigades.reservations WHERE reservation_id = '${resid}';")"
	[ "${exists}" -eq 0 ] || die "${tag}: reservation ${resid} still exists; release it first"
	log "=== ${tag}: ${n} switched, ${olds} old instances to purge, reservation ${resid} released"
	if [ -n "${DRY}" ]; then
		log "check only: would re-create the reservation and run 03 for ${tag}"
		continue
	fi

	# 2. reservation rows back ----------------------------------------------
	psql -d "${DBNAME}" -q -v ON_ERROR_STOP=1 -c "BEGIN; INSERT INTO brigades.reservations (reservation_id, dismission, filter) VALUES ('${resid}', false, 'cleanup-after-run ${tag}'); INSERT INTO brigades.reserved_endpoints_ipv4 (reservation_id, endpoint_ipv4) SELECT '${resid}', endpoint_ipv4 FROM brigades.brigades WHERE main AND endpoint_ipv4 IN (${slots}); COMMIT;"

	# 3a. destroy the old instances 8 at a time first: 03's purge sends the
	#     same destroys one by one (~27 s each while the slot is torn down);
	#     after this pass each of them returns in seconds with nothing to do
	olog="${LOGDIR}/${tag}-cleanup.log"
	psql -d "${DBNAME}" -tA -F' ' -c "SELECT host(p.control_ip), o.brigade_id FROM brigades.brigades o JOIN pairs.pairs p ON p.pair_id = o.pair_id WHERE NOT o.main AND o.brigade_id IN (SELECT brigade_id FROM brigades.brigades WHERE main AND endpoint_ipv4 IN (${slots}));" | xargs -P 8 -n2 sh -c 'ctrl=$0; bid=$1; b32=$(echo "$bid" | tr -d - | xxd -r -p | base32 | tr -d =); [ ${#b32} -eq 26 ] || { echo "$ctrl $bid rc=99 bad base32"; exit 0; }; out=$(sudo -u vgvpnapi ssh -n -o ConnectTimeout=15 -o BatchMode=yes _serega_@$ctrl destroy -force -id $b32 2>&1); echo "$ctrl $bid rc=$? $(echo "$out" | tr "\n" " " | cut -c1-100)"' >> "${olog}" 2>&1 || true
	pre_ok="$(grep -c ' rc=0 ' "${olog}" || true)"
	log "pre-destroy: ${pre_ok} of ${n} old instances torn down in parallel"

	# 3b. the 03 cleanup (purge again, fast now; carry stats; delete rows; release)
	"${SCRIPTDIR}/03-migr-defragnet-massive-cleanup.sh" -tag "${tag}" > "${olog}" 2>&1 || log "[!] ${tag}: 03 returned non-zero, see ${olog}"

	# 4. verify -------------------------------------------------------------------
	left="$(psql -d "${DBNAME}" -tA -c "SELECT count(*) FROM brigades.brigades o WHERE NOT o.main AND o.brigade_id IN (SELECT brigade_id FROM brigades.brigades WHERE main AND endpoint_ipv4 IN (${slots}));")"
	exists="$(psql -d "${DBNAME}" -tA -c "SELECT count(*) FROM brigades.reservations WHERE reservation_id = '${resid}';")"
	if [ "${exists}" -ne 0 ]; then
		/opt/vg-dc-snaps/create_reservation.sh delete -f "${resid}" >> "${olog}" 2>&1 || true
		log "[!] ${tag}: reservation was still there after 03, released now"
	fi
	[ "${left}" -eq 0 ] || die "${tag}: ${left} old instance(s) still in the DB after cleanup, see ${olog}"
	log "cleanup ok: ${n} old instances purged and deleted, slots free"
	log "=== ${tag} cleaned ==="
done

log "all done: $*"
exit 0
