#!/bin/sh
# migr-rotate.sh -- daily rotation: reclaim freed slots, then move the blocked
# brigades that carry the most users onto clean addresses.
#
# Runs unattended from vg-dc-migr-rotate.timer as vgmigr, and is the same tool
# by hand. With -n it plans and changes nothing.
#
#   migr-rotate.sh -n            plan only: reclaim candidates, the floor, and
#                                which brigades would move, in order
#   migr-rotate.sh               the same, for real
#   migr-rotate.sh -limit 10     cap this run at 10 migrations
#   migr-rotate.sh -no-reclaim   skip the reclaim step
#
# ORDER OF WORK
#   1. one instance at a time (flock on ${LOGDIR}/.rotate.lock)
#   2. reclaim-slots.sh --apply: parked probes on addresses the censor has let
#      go return to the pool first, so the floor is measured after them
#   3. the floor: free slots on ACTIVE pairs outside the VIP control networks,
#      i.e. what a newly created non-VIP brigade can actually land on. At or
#      below ROTATE_FLOOR nothing is migrated. A migration spends a slot and
#      frees none -- the old address stays parked as a probe -- and organic
#      creation must never find the pool empty.
#   4. candidates: main instances whose address the monitor last saw as
#      blocked_ru, with at least ROTATE_MIN_USERS active users, ordered by
#      active users DESC: the brigade losing the most people moves first.
#      VIP and non-VIP are not separated (decided 2026-09-28: while the
#      blocking wave lasts, users are the only priority).
#   5. set aside: a brigade already moved ROTATE_MAX_MOVES times by this
#      tooling goes to rotate-exhausted.tsv and is never touched again; a
#      human decides what to do with it. Skip: moved within
#      ROTATE_COOLDOWN_DAYS, refused by the live monitor check within
#      ROTATE_REFUSED_HOURS (rotate-refused.tsv -- 14 of a 30-brigade plan were
#      refusals on 2026-09-30, which wastes the cap), or its address is
#      reserved (migration in flight).
#   6. migrate, re-checking the floor before each one. Stop after
#      ROTATE_BREAKER consecutive failures instead of hammering a broken
#      fleet. Stop at once if ${LOGDIR}/STOP exists.
#   7. write ${LOGDIR}/rotate-<stamp>.report; each migration's full output
#      goes to rotate-<stamp>-<domain>.out next to it.
#
# CONFIGURATION -- ${HOME}/.secret/local_migration.env
#   ROTATE_FLOOR=200            keep at least this many free non-VIP slots
#   ROTATE_MAX_PER_RUN=40       migrations per run
#   ROTATE_MIN_USERS=5          ignore brigades below this (same line as
#                               getwasted protection)
#   ROTATE_MAX_MOVES=5          lifetime moves before a brigade is set aside
#   ROTATE_COOLDOWN_DAYS=2      never move the same brigade twice within this
#   ROTATE_BREAKER=3            consecutive failures that stop the run
#   ROTATE_REFUSED_HOURS=24     skip a brigade the live monitor refused this recently
#   ROTATE_EXCEPT_NETS=         control networks to avoid (-except), optional
#   ROTATE_PREFER_NETS=         endpoint networks to prefer (-net), optional
#   ROTATE_RECLAIM_PARALLEL=4   reclaim-slots.sh --parallel
#   ROTATE_RECLAIM_LIMIT=50     reclaim-slots.sh --limit
#   VIP_INTERNAL_NETWORKS       same list addbrigade reads; defines "non-VIP"
#
# Move counts and cooldowns come from blocked-migr-journal.tsv, which only
# records moves made through migr-one-blocked.sh. That is the intent: this is
# rotation's own history, not every migration ever made.
#
# EXIT: 0 finished (including stopping at the floor or on STOP), 1 the
# breaker tripped, 3 another instance holds the lock.

set -u

SELFDIR="$(cd "$(dirname "$0")" && pwd)"

if [ -s "${HOME}/.secret/local_migration.env" ]; then
	# shellcheck source=/dev/null
	. "${HOME}/.secret/local_migration.env"
fi

DBNAME=${DBNAME:-"vgrealm"}
LOGDIR=${LOGDIR:-"${HOME}/migr-logs"}
JOURNAL="${LOGDIR}/blocked-migr-journal.tsv"
EXHAUSTED="${LOGDIR}/rotate-exhausted.tsv"
REFUSED="${LOGDIR}/rotate-refused.tsv"
STOPFILE="${LOGDIR}/STOP"
LOCKFILE="${LOGDIR}/.rotate.lock"
MIGR=${MIGR:-"${SELFDIR}/migr-one-blocked.sh"}
RECLAIM=${RECLAIM:-"${SELFDIR}/reclaim-slots.sh"}

ROTATE_FLOOR=${ROTATE_FLOOR:-"200"}
ROTATE_MAX_PER_RUN=${ROTATE_MAX_PER_RUN:-"40"}
ROTATE_MIN_USERS=${ROTATE_MIN_USERS:-"5"}
ROTATE_MAX_MOVES=${ROTATE_MAX_MOVES:-"5"}
ROTATE_COOLDOWN_DAYS=${ROTATE_COOLDOWN_DAYS:-"2"}
ROTATE_BREAKER=${ROTATE_BREAKER:-"3"}
ROTATE_REFUSED_HOURS=${ROTATE_REFUSED_HOURS:-"24"}
ROTATE_EXCEPT_NETS=${ROTATE_EXCEPT_NETS:-""}
ROTATE_PREFER_NETS=${ROTATE_PREFER_NETS:-""}
ROTATE_RECLAIM_PARALLEL=${ROTATE_RECLAIM_PARALLEL:-"4"}
ROTATE_RECLAIM_LIMIT=${ROTATE_RECLAIM_LIMIT:-"50"}
VIP_INTERNAL_NETWORKS=${VIP_INTERNAL_NETWORKS:-"10.30.33.0/24,10.30.53.0/24"}

DRYRUN=""
NORECLAIM=""
LIMIT="${ROTATE_MAX_PER_RUN}"

usage () {
	sed -n '2,50p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
	case "$1" in
		-h|--help)    usage; exit 0 ;;
		-n|--dry-run) DRYRUN="x";    shift ;;
		-no-reclaim)  NORECLAIM="x"; shift ;;
		-limit)       LIMIT="$2";    shift 2 ;;
		*)            echo "[-] unknown option: $1" >&2; exit 1 ;;
	esac
done

die  () { echo "[-] $*" >&2; exit 1; }

for _n in "${ROTATE_FLOOR}" "${LIMIT}" "${ROTATE_MIN_USERS}" "${ROTATE_MAX_MOVES}" \
          "${ROTATE_COOLDOWN_DAYS}" "${ROTATE_BREAKER}" "${ROTATE_RECLAIM_PARALLEL}" \
          "${ROTATE_RECLAIM_LIMIT}" "${ROTATE_REFUSED_HOURS}"; do
	case "${_n}" in
		''|*[!0-9]*) die "not a number: '${_n}' (check ROTATE_* in local_migration.env)" ;;
	esac
done

[ -x "${MIGR}" ] || die "not executable: ${MIGR}"
if [ -z "${NORECLAIM}" ] && [ ! -x "${RECLAIM}" ]; then
	die "not executable: ${RECLAIM} (use -no-reclaim to skip the reclaim step)"
fi
command -v flock >/dev/null 2>&1 || die "flock not found"

mkdir -p "${LOGDIR}"
STAMP="$(date -u +%Y%m%d-%H%M%S)"
REPORT="${LOGDIR}/rotate-${STAMP}.report"
CUTOFF="$(date -u -d "-${ROTATE_COOLDOWN_DAYS} days" +%Y-%m-%dT%H:%M:%SZ)"

# Everything the operator should read goes through log(): to the terminal (or
# the systemd journal) and to the report file.
log  () { printf '%s\n' "$*" | tee -a "${REPORT}"; }
rule () { log "------------------------------------------------------------"; }

psql_q () {
	psql -d "${DBNAME}" -q -t -A -F'|' -v ON_ERROR_STOP=1 -c "$1"
}

# ------------------------------------------------------------------ lock

exec 9>"${LOCKFILE}"
if ! flock -n 9; then
	echo "[-] another migr-rotate.sh holds ${LOCKFILE}; not starting" >&2
	exit 3
fi

if [ -f "${STOPFILE}" ]; then
	log "[!] ${STOPFILE} exists; remove it to let rotation run. Nothing done."
	exit 0
fi

# ------------------------------------------------------------------ floor

build_vip_expr () {
	_e=""
	for _v in $(echo "${VIP_INTERNAL_NETWORKS}" | tr ',' ' '); do
		if ! echo "${_v}" | grep -Eq '^[0-9]+(\.[0-9]+){3}/[0-9]+$'; then
			die "bad entry in VIP_INTERNAL_NETWORKS: ${_v}"
		fi
		[ -z "${_e}" ] || _e="${_e} OR "
		_e="${_e}s.control_ip <<= '${_v}'::inet"
	done
	if [ -z "${_e}" ]; then echo "false"; else echo "(${_e})"; fi
}
VIP_EXPR="$(build_vip_expr)"

# Free slots a newly created non-VIP brigade can land on: on an active pair,
# outside the VIP control networks. brigades.slots alone ignores is_active and
# counts closed ranges; joining active_pairs is what makes this the real pool.
free_floor () {
	_f="$(psql_q "SELECT count(*)
FROM brigades.slots s
JOIN brigades.active_pairs p ON s.pair_id = p.pair_id
WHERE NOT ${VIP_EXPR};")"
	case "${_f}" in
		''|*[!0-9]*) die "could not read the free slot count" ;;
	esac
	echo "${_f}"
}

log "migr-rotate ${STAMP}  floor=${ROTATE_FLOOR} limit=${LIMIT} min_users=${ROTATE_MIN_USERS} max_moves=${ROTATE_MAX_MOVES} cooldown=${ROTATE_COOLDOWN_DAYS}d breaker=${ROTATE_BREAKER}${DRYRUN:+  DRY RUN}"
[ -z "${ROTATE_EXCEPT_NETS}" ] || log "except control nets: ${ROTATE_EXCEPT_NETS}"
[ -z "${ROTATE_PREFER_NETS}" ] || log "prefer endpoint nets: ${ROTATE_PREFER_NETS}"
rule

# ---------------------------------------------------------------- reclaim

if [ -n "${NORECLAIM}" ]; then
	log "reclaim: skipped (-no-reclaim)"
else
	FREE_BEFORE_RECLAIM="$(free_floor)"
	if [ -n "${DRYRUN}" ]; then
		log "reclaim (report only):"
		"${RECLAIM}" 2>&1 | tee -a "${REPORT}" || true
	else
		log "reclaim: --apply --limit ${ROTATE_RECLAIM_LIMIT} --parallel ${ROTATE_RECLAIM_PARALLEL}"
		if ! "${RECLAIM}" --apply --limit "${ROTATE_RECLAIM_LIMIT}" \
			--parallel "${ROTATE_RECLAIM_PARALLEL}" 2>&1 | tee -a "${REPORT}"; then
			log "[!] reclaim reported unfinished work; continuing (see stats.slot_reclaim_unfinished)"
		fi
	fi
	log "free non-VIP slots on active pairs: ${FREE_BEFORE_RECLAIM} before reclaim"
fi
rule

# ------------------------------------------------------------- candidates

FREE_NOW="$(free_floor)"
log "free non-VIP slots on active pairs: ${FREE_NOW}  (floor ${ROTATE_FLOOR})"

if [ "${FREE_NOW}" -le "${ROTATE_FLOOR}" ]; then
	log "at or below the floor: nothing migrated. Reclaim more, open a range, or add capacity."
	exit 0
fi

CANDFILE="$(mktemp)"
PLANFILE="$(mktemp)"
trap 'rm -f "${CANDFILE}" "${PLANFILE}"' EXIT

psql_q "SELECT b.brigade_id, b.domain_name, host(b.endpoint_ipv4), host(p.control_ip),
       s.active_users_count
FROM brigades.brigades b
JOIN pairs.pairs p ON p.pair_id = b.pair_id
JOIN stats.endpoint_reachability_recent r ON r.endpoint_ipv4 = b.endpoint_ipv4
JOIN stats.brigades_stats s ON s.brigade_id = b.brigade_id AND s.instance_id = b.instance_id
WHERE b.main
  AND b.domain_name IS NOT NULL
  AND r.latest_verdict = 'blocked_ru'
  AND s.active_users_count >= ${ROTATE_MIN_USERS}
  AND NOT EXISTS (SELECT 1 FROM brigades.reserved_endpoints_ipv4 re
                  WHERE re.endpoint_ipv4 = b.endpoint_ipv4)
ORDER BY s.active_users_count DESC, s.total_users_count DESC;" > "${CANDFILE}"

total_cand="$(grep -c . "${CANDFILE}" || true)"
log "blocked brigades with >= ${ROTATE_MIN_USERS} users: ${total_cand}"

# One line per brigade the journal has moved successfully: id, count, last time.
MOVES="$(awk -F'\t' '($8 == "reachable" || $8 == "cleaned") {
	c[$2]++; if ($1 > l[$2]) l[$2] = $1
} END { for (k in c) print k, c[k], l[k] }' "${JOURNAL}" 2>/dev/null || true)"

REFUSED_CUTOFF="$(date -u -d "-${ROTATE_REFUSED_HOURS} hours" +%Y-%m-%dT%H:%M:%SZ)"
RECENTLY_REFUSED="$(awk -F'\t' -v c="${REFUSED_CUTOFF}" '$1 > c { print $2 }' "${REFUSED}" 2>/dev/null || true)"

: > "${PLANFILE}"
planned=0; set_aside=0; cooled=0; already_exhausted=0; refused_recently=0

while IFS='|' read -r bid dom ip ctrl active; do
	[ -n "${bid}" ] || continue

	if [ -s "${EXHAUSTED}" ] && grep -qF "${bid}" "${EXHAUSTED}"; then
		already_exhausted=$((already_exhausted + 1))
		continue
	fi

	if [ -n "${RECENTLY_REFUSED}" ] && printf '%s\n' "${RECENTLY_REFUSED}" | grep -qxF "${bid}"; then
		refused_recently=$((refused_recently + 1))
		continue
	fi

	mv="$(printf '%s\n' "${MOVES}" | awk -v b="${bid}" '$1 == b { print $2, $3 }')"
	cnt="${mv%% *}"; last="${mv#* }"
	[ -n "${mv}" ] || { cnt="0"; last=""; }

	if [ "${cnt}" -ge "${ROTATE_MAX_MOVES}" ]; then
		set_aside=$((set_aside + 1))
		log "set aside: ${dom} (${bid}) moved ${cnt} times already${DRYRUN:+ [dry run: not written]}"
		if [ -z "${DRYRUN}" ]; then
			printf '%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${bid}" "${dom}" "${cnt}" >> "${EXHAUSTED}"
		fi
		continue
	fi

	if [ -n "${last}" ] && [ "$(awk -v a="${last}" -v c="${CUTOFF}" 'BEGIN { print (a > c) ? 1 : 0 }')" = "1" ]; then
		cooled=$((cooled + 1))
		continue
	fi

	printf '%s|%s|%s|%s|%s|%s\n' "${bid}" "${dom}" "${ip}" "${ctrl}" "${active}" "${cnt}" >> "${PLANFILE}"
	planned=$((planned + 1))
	[ "${planned}" -lt "${LIMIT}" ] || break
done < "${CANDFILE}"

log "plan: ${planned} to migrate (limit ${LIMIT}); skipped ${cooled} in cooldown, ${refused_recently} refused in the last ${ROTATE_REFUSED_HOURS}h, ${already_exhausted} set aside earlier, ${set_aside} set aside now"
rule

if [ "${planned}" -eq 0 ]; then
	log "nothing to do"
	exit 0
fi

log "order (active users, current address, control, moves so far):"
while IFS='|' read -r bid dom ip ctrl active cnt; do
	log "$(printf '  %4s  %-32s %-16s %-13s %s' "${active}" "${dom}" "${ip}" "${ctrl}" "${cnt}")"
done < "${PLANFILE}"
rule

if [ -n "${DRYRUN}" ]; then
	log "dry run: nothing migrated. Report: ${REPORT}"
	exit 0
fi

# ---------------------------------------------------------------- migrate

moved=0; moved_unverified=0; still_blocked=0; refused=0; failed=0; vip_landings=0
consec=0; why_stopped="finished"

while IFS='|' read -r bid dom ip ctrl active cnt; do
	if [ -f "${STOPFILE}" ]; then
		why_stopped="STOP file"; break
	fi

	free="$(free_floor)"
	if [ "${free}" -le "${ROTATE_FLOOR}" ]; then
		log "floor: ${free} free non-VIP slots <= ${ROTATE_FLOOR}"
		why_stopped="floor"; break
	fi

	OUT="${LOGDIR}/rotate-${STAMP}-${dom}.out"
	log "-> ${dom}  (${active} users, on ${ip}, free ${free})"

	set -- "${dom}" -y -min-free "${ROTATE_FLOOR}"
	[ -z "${ROTATE_EXCEPT_NETS}" ] || set -- "$@" -except "${ROTATE_EXCEPT_NETS}"
	[ -z "${ROTATE_PREFER_NETS}" ] || set -- "$@" -net "${ROTATE_PREFER_NETS}"

	# Full output to the .out file; only the migration script's own progress
	# lines reach the terminal, so a watched run is not two silent minutes per
	# brigade. The exit status comes through a file because a pipeline's is
	# the last command's.
	RCFILE="$(mktemp)"
	{
		"${MIGR}" "$@" 2>&1
		echo "$?" > "${RCFILE}"
	} | tee "${OUT}" \
	  | grep --line-buffered -E '^\[i\] (attempt|    to pair|    net |moved:)|^    (verdict|checked):' \
	  | awk '{ print "   | " $0; fflush() }' || true
	rc="$(cat "${RCFILE}")"
	rm -f "${RCFILE}"
	case "${rc}" in ''|*[!0-9]*) rc="1" ;; esac

	newip="$(grep -o 'now on    [0-9.]*' "${OUT}" | awk '{ print $3 }' || true)"

	case "${rc}" in
		0)  log "   moved -> ${newip:-?}"
		    moved=$((moved + 1)); consec=0
		    # A non-VIP move must never land on a VIP pair. The selection
		    # script ranks those last, but on 2026-09-29 a filter emptied
		    # the non-VIP list and eighteen brigades went there unnoticed.
		    # Cheap to check, loud when wrong.
		    if [ -n "${newip}" ] && [ "$(psql_q "SELECT bool_or(${VIP_EXPR})
FROM brigades.brigades b JOIN pairs.pairs s ON s.pair_id = b.pair_id
WHERE b.endpoint_ipv4 = '${newip}'::inet;")" = "t" ]; then
		    	log "   [!] LANDED ON A VIP PAIR -- check pick_pair in migr-one-blocked.sh"
		    	vip_landings=$((vip_landings + 1))
		    fi ;;
		6)  log "   moved -> ${newip:-?}, monitor could not verify the new address"
		    moved_unverified=$((moved_unverified + 1)); consec=0 ;;
		4)  log "   moved -> ${newip:-?} but still blocked after retries (${OUT})"
		    still_blocked=$((still_blocked + 1)); consec=0 ;;
		7)  log "   the script hit the floor itself"
		    why_stopped="floor"; break ;;
		1)  if grep -q "refusing to migrate" "${OUT}"; then
		    	log "   refused: monitor says the address is not blocked right now"
		    	refused=$((refused + 1)); consec=0
		    	printf '%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${bid}" "${dom}" >> "${REFUSED}"
		    else
		    	log "   FAILED (rc=1): $(grep -m1 '^\[-\]' "${OUT}" || echo "see ${OUT}")"
		    	failed=$((failed + 1)); consec=$((consec + 1))
		    fi ;;
		5)  # Not a fault: every free address left is either VIP, excluded,
		    # or a landmine the guard refuses. Same meaning as the floor --
		    # capacity, not the script -- so stop cleanly and say so.
		    log "   no usable slot left in the fleet (free addresses remaining are VIP, excluded, or recently blocked)"
		    why_stopped="no usable slots"; break ;;
		*)  log "   FAILED (rc=${rc}): see ${OUT}"
		    failed=$((failed + 1)); consec=$((consec + 1)) ;;
	esac

	if [ "${consec}" -ge "${ROTATE_BREAKER}" ]; then
		log "${consec} consecutive failures"
		why_stopped="breaker"; break
	fi
done < "${PLANFILE}"

# ---------------------------------------------------------------- summary

rule
FREE_END="$(free_floor)"
log "summary: moved ${moved}, moved-unverified ${moved_unverified}, still-blocked ${still_blocked}, refused ${refused}, failed ${failed}; stopped: ${why_stopped}"
[ "${vip_landings}" -eq 0 ] || log "[!] ${vip_landings} move(s) landed on VIP pairs -- stop the timer and fix pick_pair before the next run"
log "free non-VIP slots on active pairs now: ${FREE_END}"
log "journal: ${JOURNAL}"
log "report:  ${REPORT}"

case "${why_stopped}" in
	breaker) exit 1 ;;
	*)       exit 0 ;;
esac
