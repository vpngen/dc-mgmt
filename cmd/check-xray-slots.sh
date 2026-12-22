#!/bin/sh
# check-xray-slots.sh -- find brigades whose VLESS (xray) is dead while
# everything around them looks healthy.
#
# nginx owns port 443 of every slot and hands Reality traffic to xray on port
# 10444 behind it. So when xray is down the address still answers on 443: the
# reachability monitor says "reachable", a TCP test says "open", and only the
# brigade's VLESS keys are dead. The one witness is /opt/xray-wgN/authdb.log,
# which logs every successful Reality login.
#
# Seen 2026-10-05 on kvm-ep-20 / wg12: config.json corrupted on 26.06 by a
# non-truncating overwrite; xray-ns@wg12 failed its `jq empty` pre-check at
# every start since; every later edit from the control node was written to
# config.json.tmp and then abandoned; VLESS dead for three months, monitor
# green throughout.
#
# Per slot this script reports:
#   parse   config.json is valid JSON          (BROKEN = xray cannot start)
#   unit    systemctl is-active xray-ns@wgN     (failed/inactive = xray down)
#   l10444  xray is listening behind nginx     (no = nothing serves VLESS)
#   auth    days since the last Reality login  (never = empty log)
#   edits   config.json.tmp/.new newer than config.json (aborted updates)
#   clients VLESS users in the config
#
# DEAD   = parse BROKEN, or unit not active, or nothing on 10444.
# SILENT = healthy slot with no login for SILENT_DAYS (default 14) or ever.
#          Not a fault by itself: blocked address, or nobody is sent there.
# NOXRAY = namespace without /opt/xray-wgN/config.json (pre-VLESS or empty).
#
# Usage:
#   check-xray-slots.sh                        sweep every pair
#   check-xray-slots.sh -net 10.30.27.0/24     one control network
#   check-xray-slots.sh -ip 10.30.27.45        one endpoint node
#   check-xray-slots.sh -ips nodes.txt         a list of endpoint nodes
#   check-xray-slots.sh -parallel 16
#   check-xray-slots.sh -silent-days 30
#   check-xray-slots.sh -quiet                 only hits and the summary
#
# Run from the head node as a user whose key reaches the endpoint nodes
# (ubuntu@, ~/.ssh/id_ecdsa.preprod by default) and who can read the DB.
#
# Reports and changes nothing. Repairing a DEAD slot: see Kostya-29.09.md §3
# for the config.json case; never restart xray-ns@ without first running
# `readlink /etc/dehydrated/certs/wgN` (the dest symlink rule).
#
# IMPORTANT: a host that refuses SSH produces no hits and therefore looks
# identical to a clean one. Everything this script cannot reach is listed
# separately under UNREACHABLE. Treat the counts as a floor until it is empty.

set -e

SELF="$0"
case "${SELF}" in
        /*) ;;
        *)  SELF="$(pwd)/${SELF}" ;;
esac

DBNAME=${DBNAME:-"vgrealm"}
PAIRS_SCHEMA=${PAIRS_SCHEMA:-"pairs"}
BRIGADES_SCHEMA=${BRIGADES_SCHEMA:-"brigades"}
STATS_SCHEMA=${STATS_SCHEMA:-"stats"}

SSH_USER=${SSH_USER:-"ubuntu"}
SSH_KEY=${SSH_KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
SSH_TIMEOUT=${SSH_TIMEOUT:-"8"}

# One node is 16 jq parses plus 16 systemctl/ss calls: seconds, not minutes.
HOST_TIMEOUT=${HOST_TIMEOUT:-"120"}
SILENT_DAYS=${SILENT_DAYS:-"14"}
PARALLEL=${PARALLEL:-"8"}

# ---------------------------------------------------------------------------
# Worker mode: one host per invocation, driven by xargs -P.
# ---------------------------------------------------------------------------
if [ "$1" = "--probe-one" ]; then
        ep="$2"
        out="${WORKDIR}/${ep}.out"

        # No -n: the probe arrives on stdin.
        timeout "${HOST_TIMEOUT}" ssh \
                -o IdentitiesOnly=yes \
                -o IdentityFile="${SSH_KEY}" \
                -o StrictHostKeyChecking=accept-new \
                -o BatchMode=yes \
                -o ConnectTimeout="${SSH_TIMEOUT}" \
                "${SSH_USER}@${ep}" "sudo sh -s" \
                < "${WORKDIR}/probe.sh" > "${out}" 2>/dev/null || true

        if ! grep -q '^__CHECKED ' "${out}" 2>/dev/null; then
                echo "__UNREACHABLE" >> "${out}"
                printf '?' >&2
        elif grep -q '^DEAD ' "${out}" 2>/dev/null; then
                printf '!' >&2
        elif grep -q '^SILENT ' "${out}" 2>/dev/null; then
                printf 's' >&2
        else
                printf '.' >&2
        fi

        exit 0
fi

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
NET=""
ONE_IP=""
IP_FILE=""
QUIET=""

while [ $# -gt 0 ]; do
        case "$1" in
                -h|--help)
                        sed -n '2,49p' "$0" | sed 's/^#//; s/^ //'
                        exit 0
                        ;;
                -net|--net)             NET="$2";          shift 2 ;;
                -ip|--ip)               ONE_IP="$2";       shift 2 ;;
                -ips|--ips)             IP_FILE="$2";      shift 2 ;;
                -parallel|--parallel)   PARALLEL="$2";     shift 2 ;;
                -silent-days)           SILENT_DAYS="$2";  shift 2 ;;
                -quiet|--quiet)         QUIET="1";         shift ;;
                *)
                        echo "[-] Unknown argument: $1" >&2
                        exit 1
                        ;;
        esac
done

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/xray-slots.XXXXXXXX")"
export WORKDIR SSH_USER SSH_KEY SSH_TIMEOUT HOST_TIMEOUT
trap 'rm -rf "${WORKDIR}"' EXIT INT TERM

# ---------------------------------------------------------------------------
# The remote probe. Runs under `sudo sh -s` (dash) on the endpoint node, so
# POSIX sh only. SILENT_DAYS is baked in.
# ---------------------------------------------------------------------------
cat > "${WORKDIR}/probe.sh" <<PROBEHEAD
SD=${SILENT_DAYS}
PROBEHEAD

cat >> "${WORKDIR}/probe.sh" <<'PROBE'
checked=0
now=$(date +%s)

for ns in $(ip netns list 2>/dev/null | awk '{print $1}' | grep '^nswg' | sort -V); do
        checked=$((checked + 1))
        n="${ns#ns}"

        addr="$(ip netns exec "${ns}" ip -4 -br addr 2>/dev/null \
                | awk '{print $3}' \
                | grep -v '^100\.' | grep -v '^127\.' \
                | head -n 1)"
        addr="${addr%%/*}"

        cfg="/opt/xray-${n}/config.json"
        if [ ! -e "${cfg}" ]; then
                echo "NOXRAY ${ns} ${addr:-none}"
                continue
        fi

        if jq -e . "${cfg}" >/dev/null 2>&1; then parse=ok; else parse=BROKEN; fi

        unit="$(systemctl is-active "xray-ns@${n}" 2>/dev/null || true)"
        [ -n "${unit}" ] || unit=unknown

        if ip netns exec "${ns}" ss -ltn 2>/dev/null | grep -q ':10444 '; then l=yes; else l=no; fi

        edits="$(find "/opt/xray-${n}" -maxdepth 1 -name 'config.json.*' -newer "${cfg}" 2>/dev/null | wc -l | tr -d ' ')"

        log="/opt/xray-${n}/authdb.log"
        if [ -s "${log}" ]; then
                last="$(tail -n 1 "${log}" | awk '{print $2}')"
                ts="$(date -d "${last}" +%s 2>/dev/null || true)"
                if [ -n "${ts}" ]; then auth=$(( (now - ts) / 86400 )); else auth=unparsed; fi
        elif [ -e "${log}" ]; then
                auth=never
        else
                auth=nolog
        fi

        clients="$(jq '[.inbounds[]|select(.protocol=="vless")|.settings.clients|length]|add // 0' "${cfg}" 2>/dev/null || echo "?")"
        cfgdate="$(date -r "${cfg}" +%Y-%m-%d 2>/dev/null || echo "?")"

        tag=SLOT
        if [ "${parse}" != ok ] || [ "${unit}" != active ] || [ "${l}" != yes ]; then
                tag=DEAD
        else
                case "${auth}" in
                        never|nolog) tag=SILENT ;;
                        unparsed) ;;
                        *) [ "${auth}" -ge "${SD}" ] && tag=SILENT ;;
                esac
        fi

        echo "${tag} ${ns} ${addr:-none} parse=${parse} unit=${unit} l10444=${l} auth=${auth} edits=${edits} clients=${clients} cfg=${cfgdate}"
done

echo "__CHECKED ${checked}"
PROBE

# ---------------------------------------------------------------------------
# Host list. The endpoint node is always control_ip + 1.
# ---------------------------------------------------------------------------
if [ -n "${ONE_IP}" ]; then
        echo "${ONE_IP}" > "${WORKDIR}/eps.txt"
        awk -F. '{print $1"."$2"."$3"."$4-1"|"$0}' "${WORKDIR}/eps.txt" > "${WORKDIR}/pairs.txt"
elif [ -n "${IP_FILE}" ]; then
        if [ ! -s "${IP_FILE}" ]; then
                echo "[-] Empty or missing: ${IP_FILE}" >&2
                exit 1
        fi
        grep -oE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' "${IP_FILE}" | sort -u > "${WORKDIR}/eps.txt"
        awk -F. '{print $1"."$2"."$3"."$4-1"|"$0}' "${WORKDIR}/eps.txt" > "${WORKDIR}/pairs.txt"
else
        psql -d "${DBNAME}" -qtA -v ON_ERROR_STOP=1 \
             -v pairs_schema="${PAIRS_SCHEMA}" \
             -v net="${NET:-0.0.0.0/0}" <<'EOSQL' > "${WORKDIR}/pairs.txt"
SELECT host(control_ip),
       host(control_ip + 1)
FROM :"pairs_schema".pairs
WHERE control_ip <<= (:'net')::inet
ORDER BY control_ip;
EOSQL
        cut -d'|' -f2 "${WORKDIR}/pairs.txt" > "${WORKDIR}/eps.txt"
fi

total="$(wc -l < "${WORKDIR}/eps.txt" | tr -d ' ')"
if [ "${total}" -eq 0 ]; then
        echo "[-] No pairs matched ${NET:-the whole fleet}" >&2
        exit 1
fi

echo "[i] Sweeping ${total} endpoint nodes, ${PARALLEL} at a time" >&2
echo "[i] Progress: . clean  ! dead xray  s silent  ? unreachable" >&2

xargs -P "${PARALLEL}" -I{} "${SELF}" --probe-one {} < "${WORKDIR}/eps.txt"

echo >&2
echo >&2

# ---------------------------------------------------------------------------
# Collect, in host order.
# ---------------------------------------------------------------------------
: > "${WORKDIR}/hits.txt"
: > "${WORKDIR}/unreachable.txt"

answered=0
slots_checked=0
noxray=0

while read -r ep; do
        out="${WORKDIR}/${ep}.out"

        if [ ! -s "${out}" ] || grep -q '^__UNREACHABLE' "${out}" 2>/dev/null; then
                echo "${ep}" >> "${WORKDIR}/unreachable.txt"
                continue
        fi

        answered=$((answered + 1))
        n="$(awk '/^__CHECKED /{print $2}' "${out}")"
        slots_checked=$((slots_checked + ${n:-0}))
        nx="$(grep -c '^NOXRAY ' "${out}" || true)"
        noxray=$((noxray + ${nx:-0}))

        if grep -q -E '^(DEAD|SILENT) ' "${out}"; then
                ctrl="$(awk -F'|' -v e="${ep}" '$2 == e {print $1}' "${WORKDIR}/pairs.txt" 2>/dev/null || true)"
                echo "== ${ep}  ctrl ${ctrl:-?}  ${n} slots checked"

                awk -v e="${ep}" '/^(DEAD|SILENT) /{print $1"|"e"|"$2"|"$3"|"$4"|"$5"|"$6"|"$7"|"$8"|"$9"|"$10}' "${out}" >> "${WORKDIR}/hits.txt"

                # Name the repair, not just the symptom.
                awk '/^(DEAD|SILENT) /{
                        v = ""
                        if ($4 == "parse=BROKEN")
                                v = "config.json is not valid JSON -> xray cannot start; look for a complete config.json.tmp/.new next to it"
                        else if ($1 == "DEAD" && $5 == "unit=failed")
                                v = "config valid, unit failed -> journalctl -u xray-ns@" substr($2,3) "; restart only after readlink /etc/dehydrated/certs/" substr($2,3)
                        else if ($1 == "DEAD" && $5 == "unit=inactive")
                                v = "unit never started -> start it under the symlink rule"
                        else if ($1 == "DEAD")
                                v = "unit active but nothing on 10444 -> xray not bound, read the inbounds in config.json"
                        else if ($7 == "auth=never" || $7 == "auth=nolog")
                                v = "xray up, no login ever recorded -> nobody reaches it: blocked, or nobody is sent here"
                        else
                                v = "xray up, last login " substr($7,6) " days ago -> blocked for real users, or decommissioned on the partner side"
                        printf "   %-6s %-6s %-16s %-13s %-13s %-10s %-13s %-8s %-12s %s\n           %s\n", $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, v
                }' "${out}"
        elif [ -z "${QUIET}" ]; then
                echo "   ok ${ep}  ${n} slots" >&2
        fi
done < "${WORKDIR}/eps.txt"

dead="$(grep -c '^DEAD|' "${WORKDIR}/hits.txt" || true)"
silent="$(grep -c '^SILENT|' "${WORKDIR}/hits.txt" || true)"
unreach="$(wc -l < "${WORKDIR}/unreachable.txt" | tr -d ' ')"

# ---------------------------------------------------------------------------
# Annotate every hit from the database: which brigade sits there, how many
# people it is supposed to serve, and whether the address is in the pool.
# ---------------------------------------------------------------------------
if [ "$((dead + silent))" -gt 0 ]; then
        values="$(cut -d'|' -f4 "${WORKDIR}/hits.txt" \
                  | grep -v '^none$' \
                  | sort -u \
                  | awk '{printf "%s(%c%s%c::inet)", (NR>1 ? "," : ""), 39, $1, 39}')"

        if [ -n "${values}" ]; then
                echo
                echo "HITS, annotated from the database"

                if psql -d "${DBNAME}" -qtAc \
                        "SELECT 1 FROM ${STATS_SCHEMA}.brigades_stats LIMIT 1" \
                        >/dev/null 2>&1 </dev/null
                then
                        STATS_JOIN="LEFT JOIN \"${STATS_SCHEMA}\".brigades_stats s
       ON s.brigade_id  = (bi.brigade_id)::uuid
      AND s.instance_id = (bi.instance_id)::uuid"
                else
                        echo "[i] No read access to the ${STATS_SCHEMA} schema;" \
                             "user and activity columns will be empty." >&2
                        STATS_JOIN="LEFT JOIN (SELECT NULL::uuid AS brigade_id,
                                      NULL::uuid AS instance_id,
                                      NULL::int  AS total_users_count,
                                      NULL::int  AS active_users_count,
                                      NULL::timestamp AS protected_until) s
       ON s.brigade_id = (bi.brigade_id)::uuid"
                fi

                psql -d "${DBNAME}" -v ON_ERROR_STOP=1 \
                     -v stats_join="${STATS_JOIN}" \
                     -v brigades_schema="${BRIGADES_SCHEMA}" \
                     -v stats_schema="${STATS_SCHEMA}" \
                     -v pairs_schema="${PAIRS_SCHEMA}" \
                     -v values="${values}" <<'EOSQL'
WITH d(endpoint_ipv4) AS (VALUES :values)
SELECT host(d.endpoint_ipv4)                         AS endpoint,
       coalesce(bi.domain_name, '-')                 AS domain,
       CASE
               WHEN coalesce(bi.instances, 0) = 0 THEN 'empty slot'
               WHEN bi.has_main            THEN 'LIVE MAIN'
               ELSE 'parked only'
       END                                           AS state,
       coalesce(s.total_users_count, 0)              AS keys,
       coalesce(s.active_users_count, 0)             AS active,
       to_char(s.protected_until, 'YYYY-MM-DD')      AS protected,
       pe.enabled                                    AS pool
FROM d
LEFT JOIN LATERAL (
        SELECT count(*)                                            AS instances,
               bool_or(b.main)                                     AS has_main,
               max(b.domain_name) FILTER (WHERE b.main)            AS domain_name,
               max(b.brigade_id::text) FILTER (WHERE b.main)       AS brigade_id,
               max(b.instance_id::text) FILTER (WHERE b.main)      AS instance_id
        FROM :"brigades_schema".brigades b
        WHERE b.endpoint_ipv4 = d.endpoint_ipv4
) bi ON true
:stats_join
LEFT JOIN :"pairs_schema".pairs_endpoints_ipv4 pe
       ON pe.endpoint_ipv4 = d.endpoint_ipv4
      AND pe.endpoint_num  = 0
ORDER BY 3 DESC, 5 DESC, d.endpoint_ipv4;
EOSQL
        fi
fi

# ---------------------------------------------------------------------------
# Summary. The coverage line is the point: unreachable nodes are not cleared.
# ---------------------------------------------------------------------------
echo
echo "[i] Nodes:  ${total} asked, ${answered} answered, ${unreach} unreachable"
echo "[i] Slots:  ${slots_checked} probed, ${dead} dead xray, ${silent} silent (no login for ${SILENT_DAYS}+ days), ${noxray} without xray"

if [ "${unreach}" -gt 0 ]; then
        echo
        echo "[-] UNREACHABLE, status unknown, NOT cleared by this sweep:"
        sed 's/^/      /' "${WORKDIR}/unreachable.txt"
fi

if [ "${dead}" -gt 0 ]; then
        exit 1
fi

exit 0
