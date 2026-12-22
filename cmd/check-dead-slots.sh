#!/bin/sh
#
# Sweep endpoint nodes for slots whose netns has no working egress.
#
# A slot lives in its own network namespace (nswgN) with its own NIC and public
# address. When that NIC dies inside the guest, the slot stops carrying traffic
# while everything that watches the fleet still reports it healthy:
#
#   - stats.endpoint_reachability sees the node, not the namespace, so a dead
#     slot shows up as partial or even ok (proven on six known-dead addresses).
#   - stats.brigades_stats.last_seen is the keydesk's LastActivity, collected
#     from the control node, which is a different machine and still alive.
#   - check_slots_health.sh builds a fake brigade through the API and does not
#     test egress at all.
#
# So nothing finds these except asking the namespace itself. Every case found
# before this script existed arrived as a user complaint.
#
# The test is `curl http://1.1.1.1/` from inside the namespace: a healthy slot
# answers 301, a dead one 000. No DNS is involved, so a resolver problem cannot
# produce a false positive.
#
# Usage:
#   check-dead-slots.sh                        sweep every pair
#   check-dead-slots.sh -net 10.30.17.0/24     one control network
#   check-dead-slots.sh -net 10.30.17.0/24 -parallel 16
#   check-dead-slots.sh -ip 10.30.17.19        one endpoint node
#   check-dead-slots.sh -ips nodes.txt         a list of endpoint nodes
#   check-dead-slots.sh -quiet                 only dead slots and the summary
#
# Reports and changes nothing. Repairing a dead NIC needs a power cycle of the
# guest on its hypervisor, which drops all 16 brigades on that node for a few
# minutes -- see RUNBOOK-dead-slot-nic.md. Restarting wg-quick-ns@ does NOT
# fix it.
#
# IMPORTANT: a host that refuses SSH produces no dead slots and therefore looks
# identical to a clean one. Everything this script cannot reach is listed
# separately under UNREACHABLE and counted in the summary. Treat the dead count
# as a floor until that list is empty.

set -e

# xargs re-invokes this script for each host, so the path has to survive a
# different cwd and a bare PATH invocation.
SELF="$0"
case "${SELF}" in
        /*) ;;
        *)  SELF="$(pwd)/${SELF}" ;;
esac

DBNAME=${DBNAME:-"vgrealm"}
PAIRS_SCHEMA=${PAIRS_SCHEMA:-"pairs"}
BRIGADES_SCHEMA=${BRIGADES_SCHEMA:-"brigades"}
STATS_SCHEMA=${STATS_SCHEMA:-"stats"}

# Defaults match the ops key that reaches endpoint nodes from the head node.
SSH_USER=${SSH_USER:-"ubuntu"}
SSH_KEY=${SSH_KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
SSH_TIMEOUT=${SSH_TIMEOUT:-"8"}

# Per-probe curl timeout, and the ceiling for one whole host. A node with 16
# namespaces where several are dead spends PROBE_TIMEOUT on each failure, so
# HOST_TIMEOUT has to allow for the worst case or a badly broken node would be
# reported as unreachable instead of as broken.
PROBE_TIMEOUT=${PROBE_TIMEOUT:-"8"}
HOST_TIMEOUT=${HOST_TIMEOUT:-"420"}

PARALLEL=${PARALLEL:-"8"}

# ---------------------------------------------------------------------------
# Worker mode. The script re-invokes itself once per host so xargs -P can run
# several at a time; POSIX sh cannot export functions. WORKDIR comes from the
# parent through the environment.
# ---------------------------------------------------------------------------
if [ "$1" = "--probe-one" ]; then
        ep="$2"

        out="${WORKDIR}/${ep}.out"

        # Exit status is deliberately ignored: an unreachable host is a result,
        # not an error, and must not abort the sweep under set -e.
        # No -n here: the probe arrives on stdin, and -n would point stdin at
        # /dev/null so the remote shell would read an empty script, produce no
        # sentinel, and the host would be misreported as unreachable.
        timeout "${HOST_TIMEOUT}" ssh \
                -o IdentitiesOnly=yes \
                -o IdentityFile="${SSH_KEY}" \
                -o StrictHostKeyChecking=accept-new \
                -o BatchMode=yes \
                -o ConnectTimeout="${SSH_TIMEOUT}" \
                "${SSH_USER}@${ep}" "sudo sh -s" \
                < "${WORKDIR}/probe.sh" > "${out}" 2>/dev/null || true

        # The sentinel is the only proof the probe ran to completion. Without it
        # the host is unreachable, or sudo failed, or it was cut off mid-sweep.
        #
        # One character of progress per host on stderr. A fleet sweep takes tens
        # of minutes and the report cannot be printed until every host is in, so
        # without this the operator stares at a blank screen and reasonably
        # assumes it has hung. Single-byte writes from parallel workers do not
        # interleave badly enough to matter.
        if ! grep -q '^__CHECKED ' "${out}" 2>/dev/null; then
                echo "__UNREACHABLE" >> "${out}"
                printf '?' >&2
        elif grep -q '^DEAD ' "${out}" 2>/dev/null; then
                printf '!' >&2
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
                        sed -n '2,40p' "$0" | sed 's/^#//; s/^ //'
                        exit 0
                        ;;
                -net|--net)
                        NET="$2"
                        shift 2
                        ;;
                -ip|--ip)
                        ONE_IP="$2"
                        shift 2
                        ;;
                -ips|--ips)
                        IP_FILE="$2"
                        shift 2
                        ;;
                -parallel|--parallel)
                        PARALLEL="$2"
                        shift 2
                        ;;
                -quiet|--quiet)
                        QUIET="1"
                        shift
                        ;;
                *)
                        echo "[-] Unknown argument: $1" >&2
                        exit 1
                        ;;
        esac
done

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/dead-slots.XXXXXXXX")"
export WORKDIR SSH_USER SSH_KEY SSH_TIMEOUT HOST_TIMEOUT
trap 'rm -rf "${WORKDIR}"' EXIT INT TERM

# ---------------------------------------------------------------------------
# The remote probe. PROBE_TIMEOUT is baked in here rather than passed, so the
# remote side needs no argument handling.
#
# Two targets and a retry: a single dropped packet, or 1.1.1.1 itself being
# unhappy, must not condemn a slot. A false positive here costs a power cycle
# of a node carrying 16 brigades.
# ---------------------------------------------------------------------------
cat > "${WORKDIR}/probe.sh" <<EOF
T=${PROBE_TIMEOUT}
EOF

cat >> "${WORKDIR}/probe.sh" <<'EOF'
checked=0

probe () {
        ip netns exec "$1" curl -s -o /dev/null -w '%{http_code}' \
                --max-time "${T}" "$2" 2>/dev/null
}

for ns in $(ip netns list 2>/dev/null | awk '{print $1}' | grep '^nswg' | sort -V); do
        checked=$((checked + 1))

        # The namespace's public address. 100.x is the internal TLS terminator
        # and 127.x is loopback, neither is the slot's own address.
        addr="$(ip netns exec "${ns}" ip -4 -br addr 2>/dev/null \
                | awk '{print $3}' \
                | grep -v '^100\.' | grep -v '^127\.' \
                | head -n 1)"
        addr="${addr%%/*}"

        code="$(probe "${ns}" http://1.1.1.1/)"

        if [ -z "${code}" ] || [ "${code}" = "000" ]; then
                code="$(probe "${ns}" http://1.1.1.1/)"
        fi

        if [ -z "${code}" ] || [ "${code}" = "000" ]; then
                code="$(probe "${ns}" http://8.8.8.8/)"
        fi

        if [ -z "${code}" ] || [ "${code}" = "000" ]; then
                # A broken NIC and an address the provider never routed both
                # report 000 from in here, and they need opposite repairs: power
                # cycle the guest, versus take the address out of the pool.
                # Carrier plus gateway reachability separate them.
                #
                # Note that carrier stays UP while the host-side tap or bridge is
                # broken, because qemu holds the virtio link up regardless. That
                # is the common case here, and it is the one a power cycle fixes:
                # the restart recreates the qemu device and its host-side tap.
                # A gateway that answers ping proves L2 is fine, and then the
                # fault is upstream routing, which no reboot can touch.
                nic="$(ip netns exec "${ns}" ip -br link 2>/dev/null \
                        | awk '$1 != "lo" {print $1; exit}')"
                nic="${nic%%@*}"

                # sysfs, not `ip -br link`: its state column reads UNKNOWN on
                # virtio NICs, which cannot tell a working link from a dead one.
                # carrier is the real signal, and sysfs is netns-aware.
                carrier="$(ip netns exec "${ns}" cat "/sys/class/net/${nic}/carrier" 2>/dev/null)"
                oper="$(ip netns exec "${ns}" cat "/sys/class/net/${nic}/operstate" 2>/dev/null)"

                case "${carrier}" in
                        1) state="carrier-up" ;;
                        0) state="NO-CARRIER" ;;
                        *) state="link-${oper:-unknown}" ;;
                esac

                gw="$(ip netns exec "${ns}" ip -4 route show default 2>/dev/null \
                        | awk '{print $3; exit}')"

                # ARP, not ping. Verified 2026-10-02 on 10.30.17.19: the
                # gateway answers no ICMP at all, so every healthy slot "fails"
                # a ping and the result carries zero information. The gateway's
                # NIC still answers ARP regardless of its ICMP policy, so the
                # neighbour state is the real test of whether layer 2 works.
                if [ -z "${gw}" ]; then
                        gws="l2-noroute"
                else
                        # Provoke resolution, then read the state; the ping is
                        # expected to fail and its exit code is ignored.
                        ip netns exec "${ns}" ping -c 1 -W 1 "${gw}" >/dev/null 2>&1 || true

                        nstate="$(ip netns exec "${ns}" ip -4 neigh show "${gw}" 2>/dev/null \
                                  | awk '{print $NF; exit}')"

                        case "${nstate}" in
                                REACHABLE|STALE|DELAY|PROBE) gws="l2-ok" ;;
                                FAILED|INCOMPLETE)           gws="l2-fail" ;;
                                *)                           gws="l2-unknown" ;;
                        esac
                fi

                echo "DEAD ${ns} ${addr:-none} link=${state:-?} ${gws}"
        fi
done

echo "__CHECKED ${checked}"
EOF

# ---------------------------------------------------------------------------
# Build the host list. The endpoint node is always control_ip + 1.
# ---------------------------------------------------------------------------
if [ -n "${ONE_IP}" ]; then
        echo "${ONE_IP}" > "${WORKDIR}/eps.txt"
elif [ -n "${IP_FILE}" ]; then
        # Re-probing a known set of nodes, e.g. the ones a previous sweep
        # flagged, is far cheaper than another full pass. Still resolve the
        # control IPs so the report can name the pair.
        if [ ! -s "${IP_FILE}" ]; then
                echo "[-] Empty or missing: ${IP_FILE}" >&2
                exit 1
        fi

        grep -oE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' "${IP_FILE}" | sort -u > "${WORKDIR}/eps.txt"

        awk '{print $1}' "${WORKDIR}/eps.txt" \
                | awk -F. '{print $1"."$2"."$3"."$4-1"|"$0}' > "${WORKDIR}/pairs.txt"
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
echo "[i] Progress: . clean  ! dead slots  ? unreachable" >&2

# Piped rather than xargs -a, which is a GNU extension.
xargs -P "${PARALLEL}" -I{} "${SELF}" --probe-one {} < "${WORKDIR}/eps.txt"

echo >&2
echo >&2

# ---------------------------------------------------------------------------
# Collect. Walk the host list in order so the report is stable.
# ---------------------------------------------------------------------------
: > "${WORKDIR}/dead.txt"
: > "${WORKDIR}/unreachable.txt"

answered=0
slots_checked=0

while read -r ep; do
        out="${WORKDIR}/${ep}.out"

        if [ ! -s "${out}" ] || grep -q '^__UNREACHABLE' "${out}" 2>/dev/null; then
                echo "${ep}" >> "${WORKDIR}/unreachable.txt"

                continue
        fi

        answered=$((answered + 1))
        n="$(awk '/^__CHECKED /{print $2}' "${out}")"
        slots_checked=$((slots_checked + ${n:-0}))

        if grep -q '^DEAD ' "${out}"; then
                ctrl="$(awk -F'|' -v e="${ep}" '$2 == e {print $1}' "${WORKDIR}/pairs.txt" 2>/dev/null || true)"

                echo "== ${ep}  ctrl ${ctrl:-?}  ${n} slots checked"

                awk -v e="${ep}" '/^DEAD /{print e"|"$2"|"$3"|"$4"|"$5}' "${out}" >> "${WORKDIR}/dead.txt"

                # Name the repair rather than just the symptom. A power cycle
                # cannot fix an unrouted address, and disabling the address
                # cannot fix a NIC that is down.
                awk '/^DEAD /{
                        v = "unknown"
                        if ($4 == "link=NO-CARRIER" || $4 == "link=link-down")
                                v = "no carrier -> POWER CYCLE the VM"
                        else if ($5 == "l2-fail")
                                v = "gateway does not answer ARP -> NIC/tap broken -> POWER CYCLE the VM"
                        else if ($5 == "l2-ok")
                                v = "layer 2 works, no route out -> upstream routing, power cycle will NOT help"
                        else if ($5 == "l2-noroute")
                                v = "no default route in the namespace -> config lost, not a hardware fault"
                        else if ($5 == "l2-unknown")
                                v = "ARP state unreadable -> inconclusive, probe this node by hand"
                        printf "   %-8s %-16s %-22s %s\n", $2, $3, $4" "$5, v
                }' "${out}"
        elif [ -z "${QUIET}" ]; then
                echo "   ok ${ep}  ${n} slots" >&2
        fi
done < "${WORKDIR}/eps.txt"

dead="$(wc -l < "${WORKDIR}/dead.txt" | tr -d ' ')"
unreach="$(wc -l < "${WORKDIR}/unreachable.txt" | tr -d ' ')"

# ---------------------------------------------------------------------------
# Annotate every dead address from the database, so an empty slot is never
# confused with a brigade that has users on it right now.
# ---------------------------------------------------------------------------
if [ "${dead}" -gt 0 ]; then
        {
                echo
                echo "DEAD SLOTS, annotated"
        }

        values="$(cut -d'|' -f3 "${WORKDIR}/dead.txt" \
                  | grep -v '^none$' \
                  | sort -u \
                  | awk '{printf "%s(%c%s%c::inet)", (NR>1 ? "," : ""), 39, $1, 39}')"

        if [ -n "${values}" ]; then
                # </dev/null so this probe can never consume the caller's stdin.
                if psql -d "${DBNAME}" -qtAc \
                        "SELECT 1 FROM ${STATS_SCHEMA}.brigades_stats LIMIT 1" \
                        >/dev/null 2>&1 </dev/null
                then
                        # The schema name is interpolated by the shell, not by
                        # psql: psql substitutes a variable once and does not
                        # re-scan the result, so a nested :"stats_schema" inside
                        # :stats_join would reach the server unexpanded.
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
                                      NULL::timestamp AS last_seen) s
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
       coalesce(bi.instances, 0)                     AS inst,
       coalesce(s.total_users_count, 0)              AS users,
       coalesce(s.active_users_count, 0)             AS active,
       to_char(s.last_seen, 'YYYY-MM-DD HH24:MI')    AS last_activity,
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
# Per-node blast radius. Repairing a dead NIC means power-cycling the guest,
# which drops EVERY brigade on that node for the boot, not just the dead one.
# So the number that decides whether a repair is cheap is how many brigades the
# node carries, and that belongs next to the dead count.
# ---------------------------------------------------------------------------
if [ "${dead}" -gt 0 ]; then
        awk -F'|' '{c[$1]++} END {for (n in c) print n"|"c[n]}' "${WORKDIR}/dead.txt" \
                | sort > "${WORKDIR}/deadcount.txt"

        nvalues="$(cut -d'|' -f1 "${WORKDIR}/dead.txt" | sort -u \
                   | awk '{printf "%s(%c%s%c::inet)", (NR>1 ? "," : ""), 39, $1, 39}')"

        # brigades only, no stats join: this has to work for an operator who
        # cannot read the stats schema.
        psql -d "${DBNAME}" -qtA -F'|' -v ON_ERROR_STOP=1 \
             -v brigades_schema="${BRIGADES_SCHEMA}" \
             -v pairs_schema="${PAIRS_SCHEMA}" \
             -v nvalues="${nvalues}" <<'EOSQL' | sort > "${WORKDIR}/nodebrigades.txt"
WITH n(ep) AS (VALUES :nvalues)
SELECT host(n.ep),
       count(*) FILTER (WHERE b.main),
       count(b.brigade_id)
FROM n
LEFT JOIN :"pairs_schema".pairs p ON p.control_ip + 1 = n.ep
LEFT JOIN :"brigades_schema".brigades b ON b.pair_id = p.pair_id
GROUP BY 1;
EOSQL

        echo
        echo "POWER-CYCLE BLAST RADIUS, per affected node"
        printf '%-16s %5s %10s %11s\n' "endpoint node" "dead" "brigades" "instances"
        join -t'|' "${WORKDIR}/deadcount.txt" "${WORKDIR}/nodebrigades.txt" \
                | awk -F'|' '{printf "%-16s %5s %10s %11s\n", $1, $2, $3, $4}'
        echo
        echo "  dead      = slots on that node with no egress"
        echo "  brigades  = live mains that a power cycle would interrupt"
        echo "  instances = all brigade rows on the node, parked included"
fi

# ---------------------------------------------------------------------------
# Summary. The coverage line is the point of it: a sweep that reached 40 of 48
# nodes has not cleared the other 8.
# ---------------------------------------------------------------------------
echo
echo "[i] Nodes:  ${total} asked, ${answered} answered, ${unreach} unreachable"
echo "[i] Slots:  ${slots_checked} probed, ${dead} dead"

if [ "${unreach}" -gt 0 ]; then
        echo
        echo "[-] UNREACHABLE, status unknown, NOT cleared by this sweep:"
        sed 's/^/      /' "${WORKDIR}/unreachable.txt"
fi

if [ "${dead}" -gt 0 ]; then
        exit 1
fi

exit 0
