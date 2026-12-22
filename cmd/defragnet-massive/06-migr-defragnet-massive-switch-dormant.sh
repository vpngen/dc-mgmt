#!/bin/sh
# 06-migr-defragnet-massive-switch-dormant.sh -- switch brigades whose restore
# finished but whose switch never ran.
#
# Case: the 05 driver (or a human) stopped a batch after propagade: the copies
# are fully restored on the target pairs, DNS still points at the old
# instances, and the reservation has been released (the driver releases it
# before judging the switch). The reservation file, plan and prepared snapshot
# are still in ~/tmp/<tag>-migr-*.
#
# Per tag, in order, stopping at the first failed check:
#   1. re-create the reservation rows from the saved reservation file, only for
#      slots that hold an unswitched copy (main = false)
#   2. dry run: "Dry runned" count must equal the prepared snapshot size
#   3. switch (switch_local_migr.sh), then delegation-sync (DNS)
#   4. release the reservation, always
#   5. every new address must answer on 443
#
# Usage (as vgmigr, inside screen):
#   06-migr-defragnet-massive-switch-dormant.sh [-n] [-allow-partial] tag [tag ...]
#   -n              check and report only, change nothing
#   -allow-partial  a batch whose restore left fewer copies than prepared (the
#                   driver halted on "snapshot has N" or "Failed: N") is
#                   switched for the copies that exist; the rest stay where
#                   they are

set -e

DRY=""; PARTIAL=""
while [ $# -gt 0 ]; do
	case "$1" in
		-n) DRY="1"; shift ;;
		-allow-partial) PARTIAL="1"; shift ;;
		*) break ;;
	esac
done
[ $# -gt 0 ] || { echo "usage: $0 [-n] tag [tag ...]" >&2; exit 1; }

LOGDIR="${HOME}/migr-logs"
TMPDIR_MIGR="${HOME}/tmp"
DBNAME=${DBNAME:-"vgrealm"}
SNAPS=${SNAPS:-"/opt/vg-dc-snaps"}
mkdir -p "${LOGDIR}"
RUNLOG="${LOGDIR}/switch-dormant-$(date -u +%Y%m%d-%H%M%S).log"

log () { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" | tee -a "${RUNLOG}"; }
die () { log "[-] STOP: $*"; log "[-] halted; tags after this one were not touched"; exit 1; }

for tag in "$@"; do
	reserv="$(ls -t "${TMPDIR_MIGR}/${tag}-migr-reserv-"*.json 2>/dev/null | head -1)"
	plan="$(ls -t "${TMPDIR_MIGR}/${tag}-migr-plan-"*.json 2>/dev/null | head -1)"
	[ -n "${reserv}" ] && [ -n "${plan}" ] || die "${tag}: reservation or plan file missing in ${TMPDIR_MIGR}"
	dtmark="$(basename "${plan}" | sed 's/^.*-migr-plan-//; s/\.json$//')"
	prepared="${TMPDIR_MIGR}/${tag}-migr-prepared-${dtmark}.json"
	[ -s "${prepared}" ] || die "${tag}: prepared file missing: ${prepared}"

	# the driver of this tag must be finished: its copy rows exist in the DB
	# from the start of the restore, long before the restore is complete
	if pgrep -f -- "05-migr-defragnet-massive-run.sh .* ${tag}\$" >/dev/null 2>&1; then
		log "[!] ${tag}: its driver is still running (restore not finished), skipped; rerun when its chain log shows STOP or chain finished"
		continue
	fi
	plog="${LOGDIR}/${tag}-propagade.log"
	[ -s "${plog}" ] && grep -q 'Next steps' "${plog}" || die "${tag}: propagade log ${plog} is incomplete, restore did not finish"
	failed="$(grep -oE 'Failed:[[:space:]]+[0-9]+' "${plog}" | head -1 | grep -oE '[0-9]+$')"
	if [ "${failed:-0}" -ne 0 ]; then
		[ -n "${PARTIAL}" ] || die "${tag}: restore reports ${failed} failed brigade(s), see ${plog}"
		log "[!] ${tag}: restore reports ${failed} failed brigade(s); -allow-partial, switching the rest"
	fi

	resid="$(jq -r '.reservation_id' "${reserv}")"
	n="$(jq '.snaps | length' "${prepared}")"
	slots="$(jq -r '.plan[].slots[]' "${reserv}" | sed "s/.*/'&'/" | paste -sd, -)"
	[ -n "${slots}" ] || die "${tag}: no slots in ${reserv}"

	dormant="$(psql -d "${DBNAME}" -tA -c "SELECT count(*) FROM brigades.brigades WHERE NOT main AND endpoint_ipv4 IN (${slots});")"
	already="$(psql -d "${DBNAME}" -tA -c "SELECT count(*) FROM brigades.brigades WHERE main AND endpoint_ipv4 IN (${slots});")"
	exists="$(psql -d "${DBNAME}" -tA -c "SELECT count(*) FROM brigades.reservations WHERE reservation_id = '${resid}';")"
	log "=== ${tag}: restore complete, prepared ${n}, copy rows ${dormant}, already main ${already}, reservation ${resid} in DB: ${exists}"
	if [ "${dormant}" -eq 0 ] && [ "${already}" -eq "${n}" ]; then
		log "${tag}: already switched (${already} main), skipped"
		continue
	fi
	if [ -n "${PARTIAL}" ] && [ "${dormant}" -gt 0 ] && [ "${dormant}" -lt "${n}" ]; then
		log "[!] ${tag}: partial batch, switching the ${dormant} restored copies of ${n} (-allow-partial)"
		n="${dormant}"
	fi
	[ "${dormant}" -eq "${n}" ] || die "${tag}: ${dormant} copy rows on the reserved slots, expected ${n}"
	[ "${exists}" -eq 0 ] || die "${tag}: reservation ${resid} still exists; release it first: ${SNAPS}/create_reservation.sh delete -f ${resid}"
	if [ -n "${DRY}" ]; then
		log "check only: would re-create the reservation and switch ${n}"
		continue
	fi

	# 1. reservation rows back --------------------------------------------
	psql -d "${DBNAME}" -q -v ON_ERROR_STOP=1 -c "BEGIN; INSERT INTO brigades.reservations (reservation_id, dismission, filter) VALUES ('${resid}', false, 'switch-dormant ${tag}'); INSERT INTO brigades.reserved_endpoints_ipv4 (reservation_id, endpoint_ipv4) SELECT '${resid}', endpoint_ipv4 FROM brigades.brigades WHERE NOT main AND endpoint_ipv4 IN (${slots}); COMMIT;"
	log "reservation re-created for ${n} slots"

	# 2. dry run ------------------------------------------------------------
	dry="$("${SNAPS}/switch_local_migr.sh" switch -n -r "${resid}" -f "${prepared}" 2>&1 | grep -c 'Dry runned' || true)"
	if [ "${dry}" -ne "${n}" ]; then
		"${SNAPS}/create_reservation.sh" delete -f "${resid}" >/dev/null 2>&1 || true
		die "${tag}: dry run would switch ${dry} of ${n}; reservation released again, nothing changed"
	fi
	log "dry run ok: ${dry}"

	# 3. switch + DNS -------------------------------------------------------
	slog="${LOGDIR}/${tag}-switch-dormant.log"
	"${SNAPS}/switch_local_migr.sh" switch -r "${resid}" -f "${prepared}" > "${slog}" 2>&1 || log "[!] ${tag}: switch_local_migr returned non-zero, see ${slog}"
	switched="$(grep -c 'Success' "${slog}" || true)"
	sudo -u vgvpnapi SSH_KEY=/home/vgvpnapi/.ssh/id_ed25519 /opt/vg-dc-vpnapi/delegation-sync.sh >> "${slog}" 2>&1 || log "[!] ${tag}: delegation-sync returned non-zero, see ${slog}"

	# 4. release, before judging the switch --------------------------------
	"${SNAPS}/create_reservation.sh" delete -f "${resid}" >> "${slog}" 2>&1 || log "[!] ${tag}: reservation release reported an error, see ${slog}"
	[ "${switched}" -eq "${n}" ] || die "${tag}: switched ${switched} of ${n}, see ${slog}"
	log "switched ${switched}, DNS synced, reservation released"

	# 5. verify -------------------------------------------------------------
	closed=0
	for ip in $(psql -d "${DBNAME}" -tA -c "SELECT host(endpoint_ipv4) FROM brigades.brigades WHERE main AND endpoint_ipv4 IN (${slots}) ORDER BY endpoint_ipv4;"); do
		if nc -z -w3 "${ip}" 443 >/dev/null 2>&1; then
			log "    ${ip} open"
		else
			log "    ${ip} CLOSED"
			closed=$((closed + 1))
		fi
	done
	[ "${closed}" -eq 0 ] || die "${tag}: ${closed} new address(es) do not answer on 443 (duplicate decoy name? runbook 7.2)"
	log "=== ${tag} done ==="
done

log "all done: $*"
log "cleanup (03-...) deliberately not run; do it at the end of the move"
exit 0
