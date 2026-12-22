#!/bin/sh
# 05-migr-defragnet-massive-run.sh -- drive several massive-migration batches
# one after another, with every manual checkpoint turned into a stop condition.
#
# One batch = the five steps of RUNBOOK-massive-migration.md:
#   1. propagade   (snapshot, reserve, prepare, recode, restore)
#   2. dry run     count of "Dry runned" must equal the batch size
#   3. switch      "Confirmed switched: N" must equal the batch size
#   4. release     the reservation, always
#   5. verify      every new address answers on 443; the number of brigades on
#                  the target network grew by exactly the batch size
# Cleanup (03-...) is NOT run here: it is deferred to the end of the whole move.
#
# Batches come from a file with one line per batch: "<tag> <ip>/32,<ip>/32,...".
# The script processes the tags given on the command line, in order, and stops
# at the first failed check, so the operator finds the chain exactly where it
# halted and nothing after it has been touched.
#
# Usage (as vgmigr, inside screen):
#   05-migr-defragnet-massive-run.sh -in 10.30.68.0/24 -f /tmp/batches-65.txt sky-03 sky-04 sky-05
#
# Options:
#   -in <cidr>     target control network                     (required)
#   -en <cidr>     target endpoint (public) network, e.g. the VIP range of a
#                  server whose other pairs must not be used     (optional)
#   -f  <file>     batch file                                  (required)
#   -mnt <hours>   MNT_TO horizon per batch                    (default 2)
#   -n             show the plan and exit, run nothing
#
# A file named ${LOGDIR}/STOP-RUN stops the chain before the next batch.
#
# Between batches the switch follows the propagade immediately, so the
# maintenance window never expires with brigades half-moved.

set -e

TARGET=""
EN=""
BATCHFILE=""
MNT_HOURS=2
DRY=""
LOGDIR="${HOME}/migr-logs"
TMPDIR_MIGR="${HOME}/tmp"
STOPFILE="${LOGDIR}/STOP-RUN"
DBNAME=${DBNAME:-"vgrealm"}
SNAPS=${SNAPS:-"/opt/vg-dc-snaps"}
SCRIPTDIR=${SCRIPTDIR:-"${HOME}"}

while [ $# -gt 0 ]; do
        case "$1" in
                -in)  TARGET="$2";    shift 2 ;;
                -en)  EN="$2";        shift 2 ;;
                -f)   BATCHFILE="$2"; shift 2 ;;
                -mnt) MNT_HOURS="$2"; shift 2 ;;
                -n)   DRY="1";        shift ;;
                -h|--help) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
                -*)   echo "[-] unknown option: $1" >&2; exit 1 ;;
                *)    break ;;
        esac
done

TAGS="$*"
if [ -z "${TARGET}" ] || [ -z "${BATCHFILE}" ] || [ -z "${TAGS}" ]; then
        echo "[-] need -in <cidr>, -f <file> and at least one tag" >&2
        exit 1
fi
if [ ! -s "${BATCHFILE}" ]; then
        echo "[-] batch file missing or empty: ${BATCHFILE}" >&2
        exit 1
fi

mkdir -p "${LOGDIR}"
RUNLOG="${LOGDIR}/run-$(date -u +%Y%m%d-%H%M%S).log"

log () { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" | tee -a "${RUNLOG}"; }
die () { log "[-] STOP: $*"; log "[-] chain halted; nothing after this batch was touched"; exit 1; }

# main rows only: parked copies on the target may be purged by a cleanup
# running at the same time (20.10 swap), and a switch adds exactly one main.
count_on_target () {
        psql -d "${DBNAME}" -tA -c "SELECT count(*) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id=b.pair_id WHERE b.main AND p.control_ip <<= '${TARGET}';"
}

# ---------------------------------------------------------------- plan
log "target ${TARGET}${EN:+ (endpoint net ${EN})}  batches ${BATCHFILE}  mnt +${MNT_HOURS}h"
for tag in ${TAGS}; do
        nets="$(awk -v t="${tag}" '$1==t {print $2}' "${BATCHFILE}" | sed 's/,*$//')"
        [ -n "${nets}" ] || die "tag ${tag} not found in ${BATCHFILE}"
        n="$(echo "${nets}" | tr ',' '\n' | grep -c .)"
        log "  ${tag}: ${n} brigades"
done
if [ -n "${DRY}" ]; then
        log "dry run: nothing started"
        exit 0
fi

before="$(count_on_target)"
log "brigades on ${TARGET} before the chain: ${before}"

# ---------------------------------------------------------------- batches
for tag in ${TAGS}; do
        if [ -f "${STOPFILE}" ]; then
                die "${STOPFILE} exists; remove it to continue"
        fi

        nets="$(awk -v t="${tag}" '$1==t {print $2}' "${BATCHFILE}" | sed 's/,*$//')"
        n="$(echo "${nets}" | tr ',' '\n' | grep -c .)"
        log "=== ${tag}: ${n} brigades ==="

        # 1. propagade -------------------------------------------------------
        # A tag that was used before leaves ${TMPDIR_MIGR}/${tag}-migr-* behind,
        # and 02-...-swith.sh picks its reservation file alphabetically, not by
        # age -- on 2026-10-16 a reused tag made the switch run against a stale,
        # already-released reservation and switch 0 of 22. Park old files first.
        if ls "${TMPDIR_MIGR}/${tag}-migr-"* >/dev/null 2>&1; then
                mkdir -p "${TMPDIR_MIGR}/old"
                mv "${TMPDIR_MIGR}/${tag}-migr-"* "${TMPDIR_MIGR}/old/"
                log "[!] ${tag}: older files with this tag moved to ${TMPDIR_MIGR}/old/"
        fi
        plog="${LOGDIR}/${tag}-propagade.log"
        MNT_TO="$(date -d "+${MNT_HOURS} hour" +%s)"
        log "propagade -> ${plog}"
        if [ -n "${EN}" ]; then
                set -- -net "${nets}" -in "${TARGET}" -en "${EN}" -tag "${tag}"
        else
                set -- -net "${nets}" -in "${TARGET}" -tag "${tag}"
        fi
        if ! MNT_TO="${MNT_TO}" "${SCRIPTDIR}/01-migr-defragnet-massive-propagade.sh" \
                "$@" > "${plog}" 2>&1; then
                die "${tag}: propagade exited non-zero, see ${plog}"
        fi
        migrating="$(grep -oE 'Migrating [0-9]+ brigade' "${plog}" | grep -oE '[0-9]+' | head -1)"
        [ "${migrating:-0}" -eq "${n}" ] || die "${tag}: snapshot has ${migrating:-0} brigades, expected ${n}"
        rlog="$(grep -oE 'LOG=.*' "${plog}" | head -1 | cut -d= -f2)"
        if [ -n "${rlog}" ] && [ -f "${rlog}" ] && grep -q 'Killed' "${rlog}"; then
                die "${tag}: 'Killed' in the restore log ${rlog} (OOM on a target node)"
        fi
        grep -q 'Next steps' "${plog}" || die "${tag}: propagade did not reach the end, see ${plog}"
        # The restore summary counts brigades whose restore failed on the target
        # (e.g. "code: 138, no interface found for external-ip"); propagade still
        # prints "Next steps" and the switch would then point DNS at a copy that
        # does not exist (2026-10-19, first brigade onto the incus server 55).
        failed="$(grep -oE 'Failed:[[:space:]]+[0-9]+' "${plog}" | head -1 | grep -oE '[0-9]+$')"
        [ "${failed:-0}" -eq 0 ] || die "${tag}: restore reports ${failed} failed brigade(s), see ${plog}; reservation still open, release it after looking: ${SNAPS}/create_reservation.sh delete -f \$(jq -r .reservation_id \$(ls -t ${TMPDIR_MIGR}/${tag}-migr-reserv-*.json | head -1))"
        log "propagade ok: ${migrating} brigades restored"

        # 2. dry run -----------------------------------------------------------
        prepared="$(ls -t "${TMPDIR_MIGR}/${tag}-migr-prepared-"*.json 2>/dev/null | head -1)"
        reserv="$(ls -t "${TMPDIR_MIGR}/${tag}-migr-reserv-"*.json 2>/dev/null | head -1)"
        [ -n "${prepared}" ] && [ -n "${reserv}" ] || die "${tag}: prepared or reservation file missing in ${TMPDIR_MIGR}"
        resid="$(jq -r '.reservation_id' "${reserv}")"
        dry="$("${SNAPS}/switch_local_migr.sh" switch -n -r "${resid}" -f "${prepared}" 2>&1 | grep -c 'Dry runned' || true)"
        [ "${dry}" -eq "${n}" ] || die "${tag}: dry run would switch ${dry} of ${n} (stale reservation?); reservation ${resid} is still open, release it after looking: ${SNAPS}/create_reservation.sh delete -f ${resid}"
        log "dry run ok: ${dry}"

        # 3. switch ------------------------------------------------------------
        slog="${LOGDIR}/${tag}-switch.log"
        "${SCRIPTDIR}/02-migr-defragnet-massive-swith.sh" -tag "${tag}" > "${slog}" 2>&1 || true
        switched="$(grep -oE 'Confirmed switched:\s*[0-9]+' "${slog}" | grep -oE '[0-9]+' | head -1)"

        # 4. release, before judging the switch, so a failure never leaves a reservation
        "${SNAPS}/create_reservation.sh" delete -f "${resid}" >> "${slog}" 2>&1 || log "[!] ${tag}: reservation release reported an error, check ${slog}"
        [ "${switched:-0}" -eq "${n}" ] || die "${tag}: switched ${switched:-0} of ${n}, see ${slog}"
        log "switched ${switched}, reservation released"

        # 5. verify ------------------------------------------------------------
        old="$(echo "${nets}" | tr ',' '\n' | sed "s#/32##; s/.*/'&'/" | paste -sd, -)"
        closed=0
        landed=0
        for ip in $(psql -d "${DBNAME}" -tA -c "SELECT host(m.endpoint_ipv4) FROM brigades.brigades m JOIN pairs.pairs mp ON m.pair_id=mp.pair_id WHERE m.main AND mp.control_ip <<= '${TARGET}' AND m.brigade_id IN (SELECT brigade_id FROM brigades.brigades WHERE endpoint_ipv4 IN (${old})) ORDER BY m.endpoint_ipv4"); do
                landed=$((landed + 1))
                if nc -z -w3 "${ip}" 443 >/dev/null 2>&1; then
                        log "    ${ip} open"
                else
                        log "    ${ip} CLOSED"
                        closed=$((closed + 1))
                fi
        done
        [ "${closed}" -eq 0 ] || die "${tag}: ${closed} new address(es) do not answer on 443 (half-built brigade, runbook 7.2)"

        # The batch is judged by its own brigades: every one of them must now be
        # main on the target. The server-wide count is logged only -- other
        # chains add and remove mains on the same server at the same time
        # (creation, the down wave of the 20.10 swap, cleanups), and on 21.10
        # that halted three healthy chains.
        [ "${landed}" -eq "${n}" ] || die "${tag}: ${landed} of ${n} brigades are main on ${TARGET} after the switch"
        after="$(count_on_target)"
        log "verify ok: ${landed}/${n} landed, all open; mains on ${TARGET}: ${before} -> ${after}"
        before="${after}"
        log "=== ${tag} done ==="
done

log "chain finished: ${TAGS}"
log "cleanup (03-...) deliberately not run; do it at the end of the move"
exit 0
