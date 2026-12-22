#!/bin/sh
# migr-evacuate-to-seats.sh -- empty one classic server into the seats of a
# two-brigades-per-IPv4 machine (Oleg-two-brigades-per-ip-incus-2026-10-30).
#
# A new tool. It drives the existing ones and changes none of them:
#   migr-one-blocked.sh            one brigade per call, -ctrl <pair>/32 -net <seat>/32
#   01-migr-one-propagade-seat.sh  as its PROPAGADE (same-control and failed-restore guards)
#
# Run as vgmigr on the head node, inside screen.
#
#   migr-evacuate-to-seats.sh plan -src 10.30.70.0/24 -dst 10.30.2.0/24 [-cap 60 | -solo] [-except-pairs 10.30.2.4] [-only PLAN]
#       read-only; writes ~/tmp/evac-<src>-<ts>.plan and prints the placement.
#       -solo: every brigade alone on an address (X seat, V stays empty), as on
#       21 after 07.11; needs one whole free address per brigade
#       -only: just the brigades listed in an earlier plan (the way home after
#       the rebuild: -src <seat machine> -dst <rebuilt server> -only <first plan>)
#   migr-evacuate-to-seats.sh reverse -f PLAN
#       writes PLAN.reverse: every brigade back to its OWN old address on the
#       source, for a rollback BEFORE the source is rebuilt. The parked copies
#       sit on those addresses, so they must be purged first (carry, then 08)
#   migr-evacuate-to-seats.sh close-src -src 10.30.70.0/24
#       is_active = false on every source pair, so nothing new lands there
#   migr-evacuate-to-seats.sh move <src-ip> <pair-ctrl> <seat-ip> [-cleanup] [-n]
#       one brigade, the same steps as run (used for the pilot tests). -cleanup is
#       checked afterwards: it silently does nothing for a brigade with two or more
#       parked copies, and the move then stops with the exact commands to finish it
#   migr-evacuate-to-seats.sh run -f PLAN [-parallel N] [-pairs 10.30.2.8,10.30.2.10] [-limit N] [-n]
#       moves the plan, one brigade at a time per target pair; -parallel N runs
#       N pairs at once (one chain per pair, each with its own log)
#   migr-evacuate-to-seats.sh verify -f PLAN
#       read-only; DB, DNS, tcp/443 and TLS for every row; writes the cert to-do list
#   migr-evacuate-to-seats.sh carry
#       copies peak users / protected_until from parked copies onto their mains
#       (run before 08-purge-parked-copies.sh, which cascades the old stats away)
#
# HOW A PAIR IS DONE
#   1. take a lock on the pair, and the rotation lock (${LOGDIR}/.rotate.lock,
#      the one migr-rotate.sh holds) SHARED: rotation picks targets from active
#      pairs and skips its run while any chain holds that lock
#   2. open the pair (is_active = true); reservations only see active pairs
#   3. for every planned brigade, X seats first and V seats after them:
#        - skip it if it is no longer the main on its planned source address
#        - skip it if the seat is not free (pick_target_net would otherwise
#          fall back to ANY free address on the pair)
#        - migr-one-blocked.sh -force -attempts 1 -min-free 0 -y; never more
#          than one attempt: a retry is a fleet-wide pick, not our seat
#        - the database must show the main on exactly the planned seat and no
#          reservation left on it; anything else stops the run
#        - DNS must answer X for the domain (for a V seat that is the
#          delegation-sync-seats timer); three misses in a row stop the run
#   4. close the pair (also on any exit, by trap) and release the lock
#
# WHAT IT DELIBERATELY DOES NOT DO
#   - no -cleanup in run: the parked copy on the source is the rollback until
#     the whole server is verified; purge it afterwards with 08 (after carry)
#   - no certificate work: dehydrated-ns@wgN runs when the slot starts, i.e.
#     before DNS points at X, so a moved brigade can sit without a keydesk
#     certificate until the daily timer. verify lists those; seat-cert-kick.sh
#     (vgadmin window, endpoint access) restarts dehydrated for them
#   - never two chains on one pair: the reservation path can double-book.
#     Chains on different pairs pin different seats (-net <seat>/32) and
#     cannot take each other's address
#
# EXIT: 0 done, 1 refused or stopped, 2 a brigade did not land where planned

set -e

SELFDIR="$(cd "$(dirname "$0")" && pwd)"

if [ -s "${HOME}/.secret/local_migration.env" ]; then
	# shellcheck source=/dev/null
	. "${HOME}/.secret/local_migration.env"
fi

DBNAME=${DBNAME:-"vgrealm"}
LOGDIR=${LOGDIR:-"${HOME}/migr-logs"}
TMPD="${HOME}/tmp"
MOB=${MOB:-"${SELFDIR}/migr-one-blocked.sh"}
SEAT_PROPAGADE=${SEAT_PROPAGADE:-"${SELFDIR}/01-migr-one-propagade-seat.sh"}
MNT_MIN=${MNT_MIN:-"5"}
# Combined active users two brigades may have on one address; above it the
# bigger one takes the address alone. 0 = no limit: every address gets two
# brigades (the biggest with the smallest), half as many addresses. Each brigade also counts as BRIGADE_WEIGHT
# users when the load is spread over pairs, so a pair of empty brigades is not
# free.
CAP=${CAP:-"60"}
SOLO=${SOLO:-""}
BRIGADE_WEIGHT=${BRIGADE_WEIGHT:-"5"}
# How long to wait for the rotation lock (a rotation run can take up to 3 h)
# and for DNS to answer X after a move.
LOCK_WAIT=${LOCK_WAIT:-"12000"}
DNS_WAIT=${DNS_WAIT:-"240"}
DNS_MISS_BREAKER=${DNS_MISS_BREAKER:-"3"}
# Same meaning as in migr-one-blocked.sh: 0 = ignore the monitor history.
LANDMINE_DAYS=${LANDMINE_DAYS:-"30"}
PARALLEL=1
JOURNAL="${LOGDIR}/evac-seats-journal.tsv"
# touch it to stop cleanly after the brigade in flight; Ctrl-C can cut a switch in half
STOPFILE="${LOGDIR}/EVAC-STOP"
STOPPED=""
TAB="$(printf '\t')"

die  () { echo "[-] $*" >&2; exit 1; }
info () { echo "[i] $(date -u +%H:%M:%S) $*"; }
warn () { echo "[!] $(date -u +%H:%M:%S) $*" >&2; }
rule () { echo "------------------------------------------------------------"; }

psql_q () {
	psql -d "${DBNAME}" -q -t -A -F'|' -v ON_ERROR_STOP=1 -c "$1"
}

is_cidr () { echo "$1" | grep -Eq '^[0-9]+(\.[0-9]+){3}/[0-9]+$'; }
is_ip ()   { echo "$1" | grep -Eq '^[0-9]+(\.[0-9]+){3}$'; }

# Postgres widens a misaligned CIDR (10.30.70.32/26 is read as 10.30.70.0/26)
# without a word, and a move or a check then covers pairs nobody meant.
aligned () {
	[ "$(psql_q "SELECT host('$1'::inet) = host(network('$1'::inet));")" = "t" ] \
		|| die "$1 is not aligned on its prefix; Postgres would read it as $(psql_q "SELECT network('$1'::inet);")"
}

journal () {
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "$3" "$4" "$5" "$6" >> "${JOURNAL}"
}

SRC=""; DST=""; FILE=""; ONLY_PAIRS=""; EXCEPT_PAIRS=""; ONLY_PLAN=""; LIMIT=""; DRYRUN=""; CLEANUP=""
MODE="$1"
[ -n "${MODE}" ] || { sed -n '2,62p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
shift

MV_SRC=""; MV_PAIR=""; MV_SEAT=""
if [ "${MODE}" = "move" ]; then
	MV_SRC="$1"; MV_PAIR="$2"; MV_SEAT="$3"
	[ $# -ge 3 ] && shift 3 || die "move needs <src-ip> <pair-ctrl> <seat-ip>"
fi

while [ $# -gt 0 ]; do
	case "$1" in
		-src)          SRC="$2"; shift 2 ;;
		-dst)          DST="$2"; shift 2 ;;
		-f)            FILE="$2"; shift 2 ;;
		-pairs)        ONLY_PAIRS="$2"; shift 2 ;;
		-except-pairs) EXCEPT_PAIRS="$2"; shift 2 ;;
		-only)         ONLY_PLAN="$2"; shift 2 ;;
		-cap)          CAP="$2"; shift 2 ;;
		-solo)         SOLO="1"; shift ;;
		-limit)        LIMIT="$2"; shift 2 ;;
		-parallel)     PARALLEL="$2"; shift 2 ;;
		-mnt)          MNT_MIN="$2"; shift 2 ;;
		-cleanup)      CLEANUP="-cleanup"; shift ;;
		-n|--dry-run)  DRYRUN="x"; shift ;;
		*)             die "unknown argument: $1" ;;
	esac
done

for _n in "${PARALLEL}" "${CAP}" "${BRIGADE_WEIGHT}" "${MNT_MIN}" "${LOCK_WAIT}" "${DNS_WAIT}" "${DNS_MISS_BREAKER}" ${LIMIT}; do
	case "${_n}" in ''|*[!0-9]*) die "not a number: '${_n}'" ;; esac
done

mkdir -p "${LOGDIR}" "${TMPD}"

# Quoted, comma separated inet list for SQL, from "a,b,c".
inet_list () {
	echo "$1" | tr ',' '\n' | tr -d ' ' | grep -v '^$' | while read -r _a; do
		is_ip "${_a}" || die "not an address: ${_a}"
		printf "'%s'::inet\n" "${_a}"
	done | paste -sd, -
}

# ------------------------------------------------------------------ checks shared by run and move

# Free for us = exactly what pick_target_net and create_reservation.sh will
# accept once the pair is active, plus no brigade row of any kind on it.
seat_free_sql () {
	echo "SELECT count(*)
FROM pairs.pairs_endpoints_ipv4 pe
JOIN pairs.pairs p ON p.pair_id = pe.pair_id
WHERE pe.endpoint_ipv4 = '$1'::inet AND p.control_ip = '$2'::inet
  AND pe.enabled AND pe.endpoint_num = 0 AND NOT p.on_demand
  AND EXISTS (SELECT 1 FROM brigades.slots s WHERE s.endpoint_ipv4 = pe.endpoint_ipv4 AND s.domain_name IS NULL)
  AND NOT EXISTS (SELECT 1 FROM brigades.brigades b WHERE b.endpoint_ipv4 = pe.endpoint_ipv4)
  AND NOT EXISTS (SELECT 1 FROM brigades.reserved_endpoints_ipv4 r WHERE r.endpoint_ipv4 = pe.endpoint_ipv4)
  AND NOT EXISTS (SELECT 1 FROM brigades.orphaned_endpoints_ipv4 o WHERE o.endpoint_ipv4 = pe.endpoint_ipv4)
  AND NOT EXISTS (SELECT 1 FROM brigades.replicated_endpoints_ipv4 re WHERE re.endpoint_ipv4 = pe.endpoint_ipv4 AND re.src_dst = false);"
}

# The shared public address of a seat: itself for an X seat, its X for a V seat.
seat_x () {
	_x="$(psql_q "SELECT host(public_ipv4) FROM pairs.shared_seats WHERE identity_ipv4 = '$1'::inet;")"
	echo "${_x:-$1}"
}

# Authoritative A record of a domain: ask the zone's own name server, so a
# resolver cache (TTL 600) does not report the old address for ten minutes.
dns_a () {
	_zone="${1#*.}"
	_ns="$(dig +short +time=3 +tries=1 NS "${_zone}" 2>/dev/null | head -n 1)"
	if [ -n "${_ns}" ]; then
		dig +short +time=3 +tries=1 A "$1" "@${_ns}" 2>/dev/null | grep -E '^[0-9.]+$' | head -n 1
	else
		dig +short +time=3 +tries=1 A "$1" 2>/dev/null | grep -E '^[0-9.]+$' | head -n 1
	fi
}

wait_dns () {
	_d="$1"; _want="$2"; _t=0
	while [ "${_t}" -le "${DNS_WAIT}" ]; do
		[ "$(dns_a "${_d}")" = "${_want}" ] && return 0
		sleep 15
		_t=$((_t + 15))
	done
	return 1
}

# tcp/443 and TLS from the head node, the place reachability is tested from.
# Prints "valid <http code>" when the TLS handshake completed and the
# certificate verified, whatever the request itself returned: over HTTP/2 the
# endpoint's nginx resets the stream for "/" (PROTOCOL_ERROR, code 000) on a
# perfectly good certificate (30.10, both test brigades). A failed connection
# also reports verify 0, so the handshake time must be non-zero as well.
# Otherwise "NO-TLS <code>/<verify>".
tls_check () {
	_o="$(curl -s -o /dev/null --http1.1 --max-time 10 --resolve "$1:443:$2" \
		-w '%{http_code} %{ssl_verify_result} %{time_appconnect}' "https://$1/" 2>/dev/null)" || true
	_code="$(echo "${_o}" | awk '{print $1}')"
	_ver="$(echo "${_o}" | awk '{print $2}')"
	_hs="$(echo "${_o}" | awk '{print $3}')"
	if [ "${_ver}" = "0" ] && [ -n "${_hs}" ] && [ "${_hs}" != "0.000000" ]; then
		echo "valid ${_code}"
	else
		echo "NO-TLS ${_code:-000}/${_ver:--}"
	fi
}

CUR_PAIR=""
DNS_MISSES=0

close_pair () {
	[ -n "${CUR_PAIR}" ] || return 0
	if psql_q "UPDATE pairs.pairs SET is_active = false WHERE control_ip = '${CUR_PAIR}'::inet;" >/dev/null; then
		info "pair ${CUR_PAIR} closed again (is_active = false)"
	else
		warn "COULD NOT CLOSE ${CUR_PAIR}; do it by hand:"
		warn "    psql -d ${DBNAME} -c \"UPDATE pairs.pairs SET is_active = false WHERE control_ip = '${CUR_PAIR}';\""
	fi
	CUR_PAIR=""
	flock -u 8 2>/dev/null || true
	flock -u 7 2>/dev/null || true
}

open_pair () {
	_p="$1"
	# One chain per target pair: two chains on one pair would race for its
	# seats. Chains on different pairs pin different seats and cannot collide.
	exec 7>"${LOGDIR}/.evac-seats-${_p}.lock"
	flock -n 7 || die "another chain is already working on ${_p}"
	# SHARED: parallel chains hold it together, and migr-rotate.sh, which takes
	# it exclusively with -n, skips its run for as long as any chain holds it.
	exec 8>>"${LOGDIR}/.rotate.lock"
	info "waiting for the rotation lock (up to ${LOCK_WAIT}s) ..."
	flock -s -w "${LOCK_WAIT}" 8 || die "rotation lock not free after ${LOCK_WAIT}s"
	_r="$(psql_q "UPDATE pairs.pairs SET is_active = true WHERE control_ip = '${_p}'::inet AND NOT is_active RETURNING 1;")"
	if [ "${_r}" != "1" ]; then
		flock -u 8 2>/dev/null || true
		flock -u 7 2>/dev/null || true
		die "pair ${_p} is missing or ALREADY active; someone else opened it -- find out who before going on"
	fi
	CUR_PAIR="${_p}"
	info "pair ${_p} opened (is_active = true), rotation held off"
}

# One brigade: pre-checks, the move, the post-checks.
# Returns 0 moved or already there, 3 skipped (not ours any more / seat taken).
# Stops the whole run itself on anything that needs a human.
move_one () {
	_src="$1"; _pair="$2"; _seat="$3"; _bid_plan="$4"
	_x="$(seat_x "${_seat}")"
	_role="X"; [ "${_x}" != "${_seat}" ] && _role="V"

	_row="$(psql_q "SELECT b.brigade_id, coalesce(b.domain_name, ''), host(p.control_ip)
FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id
WHERE b.endpoint_ipv4 = '${_src}'::inet AND b.main;")"
	_bid="$(echo "${_row}" | cut -d'|' -f1)"
	_dom="$(echo "${_row}" | cut -d'|' -f2)"
	_sctl="$(echo "${_row}" | cut -d'|' -f3)"

	if [ -z "${_bid}" ] || { [ -n "${_bid_plan}" ] && [ "${_bid}" != "${_bid_plan}" ]; }; then
		_now="$(psql_q "SELECT host(endpoint_ipv4) FROM brigades.brigades WHERE brigade_id = '${_bid_plan:-00000000-0000-0000-0000-000000000000}' AND main;")"
		if [ -n "${_now}" ] && [ "${_now}" = "${_seat}" ]; then
			info "${_bid_plan} already on ${_seat}; nothing to do"
			return 0
		fi
		warn "SKIP ${_src}: the planned brigade is no longer the main there (now on: ${_now:-nowhere})"
		journal "${_bid_plan:--}" "-" "${_src}" "${_seat}" "${_pair}" "skip_not_on_source"
		return 3
	fi

	if [ "${_sctl}" = "${_pair}" ]; then
		die "${_dom:-${_src}} already lives on control ${_pair}; a move onto its own control destroys it"
	fi

	if [ "$(psql_q "$(seat_free_sql "${_seat}" "${_pair}")")" != "1" ]; then
		warn "SKIP ${_dom:-${_src}}: seat ${_seat} on ${_pair} is not free"
		journal "${_bid}" "${_dom}" "${_src}" "${_seat}" "${_pair}" "skip_seat_taken"
		return 3
	fi

	rule
	info "${_role} ${_dom:-${_bid}}  ${_src} (${_sctl}) -> ${_seat} on ${_pair}, public ${_x}"

	if [ -n "${DRYRUN}" ]; then
		echo "    PROPAGADE=${SEAT_PROPAGADE} POST_RECHECK_WAIT=0 ${MOB} ${_src} -ctrl ${_pair}/32 -net ${_seat}/32 -force -attempts 1 -mnt ${MNT_MIN} -min-free 0 -y${CLEANUP:+ ${CLEANUP}}"
		return 0
	fi

	_rc=0
	PROPAGADE="${SEAT_PROPAGADE}" POST_RECHECK_WAIT=0 \
		"${MOB}" "${_src}" -ctrl "${_pair}/32" -net "${_seat}/32" \
		-force -attempts 1 -mnt "${MNT_MIN}" -min-free 0 -y ${CLEANUP} </dev/null || _rc=$?

	# 0 ok, 4 the monitor calls the new address blocked, 6 the monitor did not
	# answer. A V seat is never on the internet, so 4 and 6 say nothing about
	# it; all three mean the move itself finished. Anything else did not.
	case "${_rc}" in
		0|4|6) : ;;
		*)
			journal "${_bid}" "${_dom}" "${_src}" "${_seat}" "${_pair}" "failed_rc${_rc}"
			die "migr-one-blocked.sh exit ${_rc} for ${_dom:-${_src}}; read its log in ${LOGDIR} before anything else"
			;;
	esac

	_new="$(psql_q "SELECT host(b.endpoint_ipv4) || '|' || host(p.control_ip) FROM brigades.brigades b
JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.brigade_id = '${_bid}' AND b.main;")"
	_resv="$(psql_q "SELECT count(*) FROM brigades.reserved_endpoints_ipv4 WHERE endpoint_ipv4 = '${_seat}'::inet;")"

	if [ "${_new}" != "${_seat}|${_pair}" ]; then
		journal "${_bid}" "${_dom}" "${_src}" "${_new}" "${_pair}" "LANDED_ELSEWHERE"
		warn "PLANNED ${_seat} on ${_pair}, the database says: ${_new:-no main row}"
		exit 2
	fi
	if [ "${_resv}" != "0" ]; then
		journal "${_bid}" "${_dom}" "${_src}" "${_seat}" "${_pair}" "reservation_left"
		die "a reservation is still open on ${_seat}; release it (create_reservation.sh delete -f <id>) before going on"
	fi

	# -cleanup goes through 02-migr-one-cleanup.sh, whose switch_local_migr purge and
	# delete pick "the" parked copy with a query that has no LIMIT and no address:
	# with two or more parked copies they get two rows, ssh to a two-line host and
	# DELETE a two-line instance id, match nothing, print Success and exit 0 (pilot A,
	# 30.10). The row on the old address must be gone, or the old slot still runs.
	if [ -n "${CLEANUP}" ]; then
		_left="$(psql_q "SELECT instance_id FROM brigades.brigades WHERE brigade_id = '${_bid}' AND NOT main AND endpoint_ipv4 = '${_src}'::inet;")"
		if [ -n "${_left}" ]; then
			journal "${_bid}" "${_dom}" "${_src}" "${_seat}" "${_pair}" "cleanup_incomplete"
			warn "-cleanup did NOT remove the old copy on ${_src} (instance ${_left}, control ${_sctl})"
			warn "remove it by id, as 08-purge-parked-copies.sh does:"
			warn "    sudo -u vgvpnapi ssh -n _serega_@${_sctl} destroy -force -id $(echo "${_bid}" | tr -d - | xxd -r -p | base32 | tr -d =)"
			warn "    psql -d ${DBNAME} -c \"DELETE FROM brigades.brigades WHERE brigade_id = '${_bid}' AND instance_id = '${_left}' AND NOT main;\""
			die "stopping: the old copy is still there"
		fi
	fi

	if [ -n "${_dom}" ]; then
		if wait_dns "${_dom}" "${_x}"; then
			DNS_MISSES=0
			_dns="ok"
		else
			DNS_MISSES=$((DNS_MISSES + 1))
			_dns="MISS($(dns_a "${_dom}"))"
			warn "DNS for ${_dom} does not answer ${_x} after ${DNS_WAIT}s (${DNS_MISSES} in a row)"
		fi
		_tls="$(tls_check "${_dom}" "${_x}")"
	else
		_dns="no-domain"
		_tls="-"
	fi

	info "moved: ${_dom} on ${_seat} (public ${_x}), dns ${_dns}, https '${_tls}'"
	journal "${_bid}" "${_dom}" "${_src}" "${_seat}" "${_pair}" "moved dns=${_dns} tls=${_tls}"

	if [ "${DNS_MISSES}" -ge "${DNS_MISS_BREAKER}" ]; then
		die "${DNS_MISSES} DNS misses in a row: is vg-dc-delegation-sync-seats.timer running? stopping"
	fi
	return 0
}

# ------------------------------------------------------------------ plan

if [ "${MODE}" = "plan" ]; then
	is_cidr "${SRC}" && is_cidr "${DST}" || die "plan needs -src <cidr> -dst <cidr>"
	aligned "${SRC}"; aligned "${DST}"
	command -v dig >/dev/null 2>&1 || warn "dig not found; run and verify need it for the DNS checks"

	# Never empty a VIP pair onto ordinary seats.
	for _v in $(echo "${VIP_INTERNAL_NETWORKS:-10.30.33.0/24,10.30.53.0/24}" | tr ',' ' '); do
		_hit="$(psql_q "SELECT count(*) FROM pairs.pairs WHERE control_ip <<= '${SRC}'::inet AND control_ip <<= '${_v}'::inet;")"
		[ "${_hit}" = "0" ] || die "${_hit} source pair(s) are inside the VIP network ${_v}; VIP brigades need VIP seats"
	done
	[ -n "${VIP_INTERNAL_NETWORKS}" ] || warn "VIP_INTERNAL_NETWORKS is not set in ~/.secret/local_migration.env; only 10.30.33/53 were checked"

	_xp=""
	[ -n "${EXCEPT_PAIRS}" ] && _xp="AND p.control_ip NOT IN ($(inet_list "${EXCEPT_PAIRS}"))"

	TS="$(date -u +%Y%m%d-%H%M%S)"
	SRCN="$(echo "${SRC%%/*}" | cut -d. -f3)"
	B="${TMPD}/evac-${SRCN}-${TS}.brigades"
	I="${TMPD}/evac-${SRCN}-${TS}.seats"
	PLAN="${TMPD}/evac-${SRCN}-${TS}.plan"

	# Biggest first; the users are those of the main instance itself.
	psql_q "SELECT b.brigade_id, coalesce(b.domain_name, '-'), host(b.endpoint_ipv4), host(p.control_ip),
       coalesce(st.active_users_count, 0)
FROM brigades.brigades b
JOIN pairs.pairs p ON p.pair_id = b.pair_id
LEFT JOIN stats.brigades_stats st ON st.brigade_id = b.brigade_id AND st.instance_id = b.instance_id
WHERE b.main AND p.control_ip <<= '${SRC}'::inet
ORDER BY 5 DESC, b.endpoint_ipv4;" > "${B}"

	if [ -n "${ONLY_PLAN}" ]; then
		[ -s "${ONLY_PLAN}" ] || die "-only: no such plan: ${ONLY_PLAN}"
		awk -F'|' -v t="${TAB}" 'NR == FNR {split($0, a, t); k[a[5]] = 1; next} ($1 in k)' \
			"${ONLY_PLAN}" "${B}" > "${B}.only"
		info "-only: $(wc -l < "${B}.only") of the $(wc -l < "${ONLY_PLAN}") brigades in ${ONLY_PLAN} are mains on ${SRC}"
		mv "${B}.only" "${B}"
	fi

	# Whole free addresses only: X and its V both free, on the same pair. Landmines (the
	# monitor saw X blocked from Russia within LANDMINE_DAYS and nothing answered since) are
	# left out: migr-one-blocked refuses them too, and a pinned seat that it refuses makes
	# the reservation take the next free address, which this driver then reports as
	# "did not land where planned" (03.11: 10 chains on the rebuilt 17, 37 such addresses).
	LANDMINE_X="EXISTS (SELECT 1 FROM stats.endpoint_reachability e WHERE e.endpoint_ipv4 = x.endpoint_ipv4 AND e.verdict = 'blocked_ru' AND e.observed_on > (now() AT TIME ZONE 'UTC')::date - ${LANDMINE_DAYS} AND NOT EXISTS (SELECT 1 FROM stats.endpoint_reachability e2 WHERE e2.endpoint_ipv4 = e.endpoint_ipv4 AND e2.verdict IN ('ok', 'partial') AND e2.observed_on > e.observed_on))"
	[ "${LANDMINE_DAYS}" -gt 0 ] || LANDMINE_X="false"
	_mines="$(psql_q "SELECT count(*) FROM pairs.pairs_endpoints_ipv4 x JOIN pairs.pairs p ON p.pair_id = x.pair_id
WHERE p.control_ip <<= '${DST}'::inet AND ${LANDMINE_X};")"
	psql_q "SELECT host(p.control_ip), host(ss.public_ipv4), host(ss.identity_ipv4)
FROM pairs.shared_seats ss
JOIN pairs.pairs_endpoints_ipv4 x ON x.endpoint_ipv4 = ss.public_ipv4
JOIN pairs.pairs_endpoints_ipv4 v ON v.endpoint_ipv4 = ss.identity_ipv4 AND v.pair_id = x.pair_id
JOIN pairs.pairs p ON p.pair_id = x.pair_id
WHERE p.control_ip <<= '${DST}'::inet AND NOT p.on_demand ${_xp}
  AND x.enabled AND v.enabled AND x.endpoint_num = 0 AND v.endpoint_num = 0
  AND EXISTS (SELECT 1 FROM brigades.slots s WHERE s.endpoint_ipv4 = x.endpoint_ipv4 AND s.domain_name IS NULL)
  AND EXISTS (SELECT 1 FROM brigades.slots s WHERE s.endpoint_ipv4 = v.endpoint_ipv4 AND s.domain_name IS NULL)
  AND NOT EXISTS (SELECT 1 FROM brigades.brigades b WHERE b.endpoint_ipv4 IN (x.endpoint_ipv4, v.endpoint_ipv4))
  AND NOT EXISTS (SELECT 1 FROM brigades.reserved_endpoints_ipv4 r WHERE r.endpoint_ipv4 IN (x.endpoint_ipv4, v.endpoint_ipv4))
  AND NOT EXISTS (SELECT 1 FROM brigades.orphaned_endpoints_ipv4 o WHERE o.endpoint_ipv4 IN (x.endpoint_ipv4, v.endpoint_ipv4))
  AND NOT ${LANDMINE_X}
ORDER BY p.control_ip, ss.public_ipv4;" > "${I}"

	_disabled="$(psql_q "SELECT count(*) FROM pairs.shared_seats ss
JOIN pairs.pairs_endpoints_ipv4 x ON x.endpoint_ipv4 = ss.public_ipv4
JOIN pairs.pairs p ON p.pair_id = x.pair_id
JOIN pairs.pairs_endpoints_ipv4 v ON v.endpoint_ipv4 = ss.identity_ipv4
WHERE p.control_ip <<= '${DST}'::inet AND NOT (x.enabled AND v.enabled);")"
	_active="$(psql_q "SELECT count(*) FROM pairs.pairs WHERE control_ip <<= '${DST}'::inet AND is_active;")"
	_resv="$(psql_q "SELECT count(*) FROM brigades.reserved_endpoints_ipv4 r
JOIN brigades.brigades b ON b.endpoint_ipv4 = r.endpoint_ipv4 JOIN pairs.pairs p ON p.pair_id = b.pair_id
WHERE p.control_ip <<= '${SRC}'::inet;")"

	[ -s "${B}" ] || die "no main brigades on ${SRC}"
	[ -s "${I}" ] || die "no whole free address on ${DST} (seats with a disabled endpoint: ${_disabled})"

	# Couple the biggest with the smallest while the two stay under CAP; above
	# it the bigger one takes an address alone. The bigger one gets X: it owns
	# 80/443 and the VLESS front, and it is the one least likely to be deleted
	# by getwasted (a primary leaving promotes the secondary, but that path is
	# better taken rarely). Addresses are then handed out heaviest first to
	# the pair with the least load so far, so each pair carries about the same
	# number of users as a classic pair does today.
	awk -F'|' -v cap="${CAP}" -v solo="${SOLO}" -v w="${BRIGADE_WEIGHT}" -v OFS="${TAB}" '
	NR == FNR { n++; bid[n] = $1; dom[n] = $2; sip[n] = $3; sct[n] = $4; u[n] = $5 + 0; next }
	{
		if (!($1 in pidx)) { np++; pidx[$1] = np; pname[np] = $1 }
		k = pidx[$1]; cnt[k]++; px[k, cnt[k]] = $2; pv[k, cnt[k]] = $3
	}
	END {
		i = 1; j = n; m = 0
		while (i <= j) {
			m++; ua[m] = i
			if (!solo && i < j && (cap == 0 || u[i] + u[j] <= cap)) { ub[m] = j; ul[m] = u[i] + u[j] + 2 * w; j-- }
			else { ub[m] = 0; ul[m] = u[i] + w }
			i++
		}
		for (a = 2; a <= m; a++) {        # heaviest unit first
			t1 = ua[a]; t2 = ub[a]; t3 = ul[a]
			for (b = a - 1; b >= 1 && ul[b] < t3; b--) { ua[b+1] = ua[b]; ub[b+1] = ub[b]; ul[b+1] = ul[b] }
			ua[b+1] = t1; ub[b+1] = t2; ul[b+1] = t3
		}
		for (a = 1; a <= m; a++) {
			best = 0
			for (k = 1; k <= np; k++)
				if (used[k] < cnt[k] && (best == 0 || load[k] + 0 < load[best] + 0)) best = k
			if (best == 0) { printf "not enough whole free addresses: %d units, ran out at %d\n", m, a > "/dev/stderr"; exit 3 }
			used[best]++; load[best] += ul[a]; ips[best]++
			x = px[best, used[best]]; v = pv[best, used[best]]
			r = ua[a]
			xr[best] = xr[best] pname[best] OFS "X" OFS x OFS x OFS bid[r] OFS dom[r] OFS sip[r] OFS sct[r] OFS u[r] "\n"
			nb[best]++; nu[best] += u[r]
			if (ub[a]) {
				r = ub[a]
				vr[best] = vr[best] pname[best] OFS "V" OFS v OFS x OFS bid[r] OFS dom[r] OFS sip[r] OFS sct[r] OFS u[r] "\n"
				nb[best]++; nu[best] += u[r]; shared[best]++
			}
		}
		for (k = 1; k <= np; k++) if (used[k]) printf "%s%s", xr[k], vr[k]
		for (k = 1; k <= np; k++)
			printf "# %s brigades %d users %d addresses %d shared %d free_left %d\n", pname[k], nb[k], nu[k], used[k], shared[k] + 0, cnt[k] - used[k] > "/dev/stderr"
	}' "${B}" "${I}" > "${PLAN}" 2> "${PLAN}.summary" || { cat "${PLAN}.summary" >&2; die "placement failed"; }

	rule
	info "source ${SRC}: $(wc -l < "${B}") main brigades, $(awk -F'|' '{s += $5} END {print s + 0}' "${B}") active users"
	info "target ${DST}: $(wc -l < "${I}") whole free addresses; ${_mines} landmine address(es) left out (LANDMINE_DAYS=${LANDMINE_DAYS}); ${_disabled} seat(s) with a disabled endpoint; ${_active} pair(s) active now"
	[ "${_active}" = "0" ] || warn "target pairs are active now; run opens and closes them itself, close them first"
	[ "${_resv}" = "0" ] || warn "${_resv} source address(es) sit in an open reservation; their switch can be skipped silently -- release those first"
	awk -F'\t' '$6 == "-" {c++} END {if (c) printf "[!] %d brigade(s) without a domain: they move, but no DNS/TLS check\n", c}' "${PLAN}"
	rule
	cat "${PLAN}.summary"
	rule
	awk -F'\t' '{r[$2]++} END {printf "[i] X seats %d, V seats %d, addresses used %d\n", r["X"], r["V"], r["X"]}' "${PLAN}"
	info "biggest couples on one address (X users + V users):"
	awk -F'\t' '$2 == "X" {xu[$4] = $9} $2 == "V" {print xu[$4] + $9, $4, xu[$4] "+" $9}' "${PLAN}" | sort -rn | head -n 5 | sed 's/^/    /'
	rule
	info "plan: ${PLAN}"
	info "next: $0 close-src -src ${SRC}"
	info "then: $0 run -f ${PLAN} -limit 2 -n"
	exit 0
fi

# ------------------------------------------------------------------ reverse

if [ "${MODE}" = "reverse" ]; then
	[ -s "${FILE}" ] || die "reverse needs -f <plan>"
	REV="${FILE}.reverse"
	# Same columns as a plan: the old pair becomes the target pair, the old
	# address the seat, the seat the source. Every target is a classic address,
	# so every row is role X. Whatever is no longer on its seat is skipped by
	# run itself.
	awk -F'\t' -v OFS='\t' '{print $8, "X", $7, $7, $5, $6, $3, $1, $9}' "${FILE}" \
		| sort -t "${TAB}" -k1,1V -k3,3V > "${REV}"
	_ips="$(cut -f3 "${REV}" | sed "s/.*/'&'::inet/" | paste -sd, -)"
	_held="$(psql_q "SELECT count(*) FROM brigades.brigades WHERE endpoint_ipv4 IN (${_ips});")"
	_open="$(psql_q "SELECT count(*) FROM pairs.pairs WHERE control_ip IN ($(cut -f1 "${REV}" | sort -u | sed "s/.*/'&'::inet/" | paste -sd, -)) AND is_active;")"
	info "reverse plan: ${REV} ($(wc -l < "${REV}") brigades, $(cut -f1 "${REV}" | sort -u | wc -l) pairs)"
	info "old addresses still held by a brigade row (parked copies or newcomers): ${_held}"
	[ "${_held}" = "0" ] || warn "run skips those; purge the parked copies first: $0 carry, then 08-purge-parked-copies.sh -srv <n> plan/run"
	[ "${_open}" = "0" ] || warn "${_open} of the old pairs are active; close them (close-src) so run can open them one by one"
	info "then: $0 run -f ${REV} -limit 2 -n"
	exit 0
fi

# ------------------------------------------------------------------ close-src

if [ "${MODE}" = "close-src" ]; then
	is_cidr "${SRC}" || die "close-src needs -src <cidr>"
	aligned "${SRC}"
	info "pairs on ${SRC} now: $(psql_q "SELECT count(*) || ' total, ' || count(*) FILTER (WHERE is_active) || ' active' FROM pairs.pairs WHERE control_ip <<= '${SRC}'::inet;")"
	[ -n "${DRYRUN}" ] && { info "dry run, nothing changed"; exit 0; }
	_n="$(psql_q "UPDATE pairs.pairs SET is_active = false WHERE control_ip <<= '${SRC}'::inet AND is_active RETURNING 1;" | wc -l)"
	info "closed ${_n} pair(s); undo: UPDATE pairs.pairs SET is_active = true WHERE control_ip <<= '${SRC}';"
	exit 0
fi

# ------------------------------------------------------------------ carry

if [ "${MODE}" = "carry" ]; then
	# The same statement as STEP 1b of 03-migr-defragnet-massive-cleanup.sh.
	psql -d "${DBNAME}" -v ON_ERROR_STOP=1 <<'EOSQL'
UPDATE stats.brigades_stats sm
SET peak_active_users    = GREATEST(sm.peak_active_users,    agg.peak),
    peak_active_users_at = GREATEST(sm.peak_active_users_at, agg.peak_at),
    protected_until      = GREATEST(sm.protected_until,      agg.prot)
FROM brigades.brigades bm,
LATERAL (
        SELECT max(so.peak_active_users)    AS peak,
               max(so.peak_active_users_at) AS peak_at,
               max(so.protected_until)      AS prot
        FROM brigades.brigades bo
        JOIN stats.brigades_stats so USING (brigade_id, instance_id)
        WHERE bo.brigade_id = bm.brigade_id AND bo.main = false
) agg
WHERE sm.brigade_id  = bm.brigade_id
  AND sm.instance_id = bm.instance_id
  AND bm.main = true
  AND agg.peak IS NOT NULL;
EOSQL
	exit 0
fi

# ------------------------------------------------------------------ verify

if [ "${MODE}" = "verify" ]; then
	[ -s "${FILE}" ] || die "verify needs -f <plan>"
	OUT="${FILE}.verify-$(date -u +%Y%m%d-%H%M%S)"
	TODO="${OUT}.certs"
	: > "${TODO}"
	printf 'pair\trole\tseat\tpublic\tdomain\tdb\tdns\thttps\n' > "${OUT}"
	while IFS="${TAB}" read -r _pair _role _seat _x _bid _dom _src _sctl _u <&3; do
		_db="$(psql_q "SELECT CASE WHEN b.endpoint_ipv4 = '${_seat}'::inet THEN 'on_seat'
	WHEN b.endpoint_ipv4 = '${_src}'::inet THEN 'on_source' ELSE 'elsewhere:' || host(b.endpoint_ipv4) END
FROM brigades.brigades b WHERE b.brigade_id = '${_bid}' AND b.main;")"
		_dns="-"; _tls="-"
		if [ "${_db}" = "on_seat" ] && [ "${_dom}" != "-" ]; then
			_a="$(dns_a "${_dom}")"
			[ "${_a}" = "${_x}" ] && _dns="ok" || _dns="MISS:${_a:-none}"
			_tls="$(tls_check "${_dom}" "${_x}")"
			case "${_tls}" in
				valid*) : ;;
				*) _ep="$(echo "${_pair}" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')"
				   printf '%s %s %s %s\n' "${_ep}" "${_seat}" "${_dom}" "${_x}" >> "${TODO}" ;;
			esac
		fi
		printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${_pair}" "${_role}" "${_seat}" "${_x}" "${_dom}" "${_db:-NO_MAIN}" "${_dns}" "${_tls}" >> "${OUT}"
	done 3< "${FILE}"
	rule
	awk -F'\t' 'NR > 1 {db[$6 ~ /^elsewhere/ ? "elsewhere" : $6]++; if ($6 == "on_seat" && $5 != "-") {d[$7 == "ok" ? "ok" : "miss"]++; t[$8 ~ /^valid/ ? "valid" : "no-cert"]++}}
		END {for (k in db) printf "[i] db  %-10s %d\n", k, db[k]; for (k in d) printf "[i] dns %-10s %d\n", k, d[k]; for (k in t) printf "[i] tls %-10s %d\n", k, t[k]}' "${OUT}" | sort
	rule
	awk -F'\t' 'NR > 1 && ($6 != "on_seat" && $6 != "on_source" || ($6 == "on_seat" && $7 != "ok"))' "${OUT}" | head -n 30
	info "full table: ${OUT}"
	if [ -s "${TODO}" ]; then
		info "$(wc -l < "${TODO}") brigade(s) without a valid certificate: ${TODO}"
		info "in the vgadmin window: sudo cat ${TODO} | ./seat-cert-kick.sh"
	fi
	exit 0
fi

# ------------------------------------------------------------------ move / run

[ "${MODE}" = "move" ] || [ "${MODE}" = "run" ] || die "unknown mode: ${MODE}"
[ -x "${MOB}" ] || die "not executable: ${MOB}"
[ -x "${SEAT_PROPAGADE}" ] || die "not executable: ${SEAT_PROPAGADE}"
command -v flock >/dev/null 2>&1 || die "flock not found"
command -v dig >/dev/null 2>&1 || die "dig not found"
[ "$(psql_q "SELECT has_table_privilege('pairs.pairs', 'UPDATE');")" = "t" ] \
	|| die "this database role cannot UPDATE pairs.pairs, so it cannot open and close pairs"
# migr-one-blocked.sh sources this file AFTER taking PROPAGADE from the
# environment; a PROPAGADE= line there would quietly replace the seat version
# and its same-control guard.
if grep -Eq '^[^#]*PROPAGADE=' "${HOME}/.secret/local_migration.env" 2>/dev/null; then
	die "~/.secret/local_migration.env sets PROPAGADE; remove that line, it would override ${SEAT_PROPAGADE}"
fi

if [ -z "${STY}${TMUX}" ] && [ -z "${DRYRUN}" ]; then
	die "run this inside screen or tmux: a dropped session in the middle of a switch is hard to recover"
fi

trap 'close_pair' EXIT
trap 'exit 130' INT TERM HUP

if [ "${MODE}" = "move" ]; then
	is_ip "${MV_SRC}" && is_ip "${MV_PAIR}" && is_ip "${MV_SEAT}" || die "move needs three addresses"
	_planned="$(psql_q "SELECT brigade_id FROM brigades.brigades WHERE endpoint_ipv4 = '${MV_SRC}'::inet AND main;")"
	[ -n "${_planned}" ] || die "no main brigade on ${MV_SRC}"
	[ -z "${DRYRUN}" ] && open_pair "${MV_PAIR}"
	move_one "${MV_SRC}" "${MV_PAIR}" "${MV_SEAT}" "${_planned}" || true
	close_pair
	exit 0
fi

[ -s "${FILE}" ] || die "run needs -f <plan>"
# No "| tee" around the loop: a pipeline runs it in a subshell, where the EXIT
# trap that closes the pair does not fire. Each move has its own full log from
# migr-one-blocked.sh; for this screen, start screen with -L.
info "journal ${JOURNAL}; per-brigade logs migr-<domain>-<ts>.log in ${LOGDIR}"

PAIRS="$(cut -f1 "${FILE}" | awk -v only="${ONLY_PAIRS}" '
	BEGIN { n = split(only, a, ","); for (i = 1; i <= n; i++) { gsub(/ /, "", a[i]); w[a[i]] = 1 } }
	!s[$0]++ && (only == "" || ($0 in w))')"
[ -n "${PAIRS}" ] || die "none of -pairs ${ONLY_PAIRS} is in the plan"

# -parallel N: one chain per target pair, N at a time, each an ordinary
# single-pair run of this script with its own log. Same as the 16 chains on
# 55 (19.10). Each chain stops on its own first failure; the others go on.
if [ "${PARALLEL}" -gt 1 ] && [ "$(echo "${PAIRS}" | wc -l)" -gt 1 ]; then
	PLOG="${LOGDIR}/evac-chains-$(date -u +%Y%m%d-%H%M%S)"
	mkdir -p "${PLOG}"
	info "$(echo "${PAIRS}" | wc -l | tr -d ' ') chains, ${PARALLEL} at a time; one log per pair in ${PLOG}/"
	info "watch: tail -n 3 ${PLOG}/*.log"
	echo "${PAIRS}" | xargs -P "${PARALLEL}" -I{} sh -c \
		'sh "$0" run -f "$1" -pairs "$2" -mnt "$3" ${4:+-limit "$4"} ${5:+-n} > "$6/$2.log" 2>&1; echo "$?" > "$6/$2.rc"' \
		"$0" "${FILE}" {} "${MNT_MIN}" "${LIMIT}" "${DRYRUN}" "${PLOG}" || true
	rule
	_bad=0
	for _p in ${PAIRS}; do
		_rc="$(cat "${PLOG}/${_p}.rc" 2>/dev/null || echo "?")"
		_m="$(grep -c ' moved: ' "${PLOG}/${_p}.log" 2>/dev/null || true)"
		printf '    %-14s rc %-3s moved %s\n' "${_p}" "${_rc}" "${_m:-0}"
		if [ "${_rc}" != "0" ]; then
			_bad=$((_bad + 1))
			grep -E '^\[-\]|PLANNED' "${PLOG}/${_p}.log" | tail -n 2 | sed 's/^/        /'
		fi
	done
	rule
	info "chains failed: ${_bad}; rerun the same command after fixing them, moved brigades are skipped"
	info "next: $0 verify -f ${FILE}"
	[ "${_bad}" -eq 0 ] || exit 1
	exit 0
fi

DONE=0
for _pair in ${PAIRS}; do
	if [ -n "${LIMIT}" ] && [ "${DONE}" -ge "${LIMIT}" ]; then
		break
	fi
	if [ -f "${STOPFILE}" ]; then
		warn "${STOPFILE} exists; not opening ${_pair}. Remove it and rerun the same command to go on"
		break
	fi
	ROWS="${TMPD}/evac-rows.$$"
	awk -F'\t' -v p="${_pair}" '$1 == p' "${FILE}" > "${ROWS}"
	rule
	info "pair ${_pair}: $(wc -l < "${ROWS}") brigade(s), $(awk -F'\t' '{s += $9} END {print s + 0}' "${ROWS}") users"
	[ -z "${DRYRUN}" ] && open_pair "${_pair}"
	while IFS="${TAB}" read -r _p _role _seat _x _bid _dom _src _sctl _u <&3; do
		if [ -n "${LIMIT}" ] && [ "${DONE}" -ge "${LIMIT}" ]; then
			break
		fi
		if [ -f "${STOPFILE}" ]; then
			STOPPED="x"
			break
		fi
		_r=0
		move_one "${_src}" "${_p}" "${_seat}" "${_bid}" || _r=$?
		[ "${_r}" -eq 0 ] && DONE=$((DONE + 1))
	done 3< "${ROWS}"
	rm -f "${ROWS}"
	if [ -z "${DRYRUN}" ]; then
		_stray="$(psql_q "SELECT coalesce(b.domain_name, '(parked)') || ' ' || host(b.endpoint_ipv4)
FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id
WHERE p.control_ip = '${_pair}'::inet;" | awk -v f="${FILE}" 'BEGIN {while ((getline l < f) > 0) {split(l, a, "\t"); s[(a[6] == "-" ? "(parked)" : a[6]) " " a[3]] = 1}} !($0 in s)')"
		[ -z "${_stray}" ] || { warn "brigades on ${_pair} that are not in the plan:"; echo "${_stray}" | sed 's/^/    /' >&2; }
		close_pair
	fi
	if [ -n "${STOPPED}" ]; then
		warn "${STOPFILE} exists: stopped between brigades; remove it and rerun the same command to go on"
		break
	fi
done

rule
info "moved or already in place: ${DONE}"
info "next: $0 verify -f ${FILE}"
