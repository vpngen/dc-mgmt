#!/bin/sh
# 01-migr-one-propagade-seat.sh - a copy of 01-migr-one-propagade-x.sh for moves onto
# the seats of two-brigades-per-IPv4 pairs (Oleg-two-brigades-per-ip.md). The original
# is left untouched: the classic fleet runs it every day.
#
# Differences from the original, nothing else:
#   1. -ctrl must name one control node (<ip>/32), and it must not be the control node
#      the brigade already lives on. A restore there fails ("already exists") and the
#      switch would point the brigade at a copy that does not exist (2026-10-26).
#   2. The switch runs only after a clean restore: restoresnaps prints "ERROR: ..."
#      and still exits 0 when a control node refuses the restore.
#
# Use through migr-one-blocked.sh, unchanged:
#   PROPAGADE=/home/vgmigr/01-migr-one-propagade-seat.sh ./migr-one-blocked.sh <domain> -ctrl <ip>/32 -net <seat>/32 ...

if [ -s "${HOME}/.secret/local_migration.env" ]; then
        # shellcheck source=/dev/null
        . "${HOME}/.secret/local_migration.env"
fi
 
set -e                                                                                                                                                                                                           

if [ ! -d "${HOME}/migr-logs" ]; then
        mkdir -p "${HOME}/migr-logs"
fi

if [ ! -d "${HOME}/tmp" ]; then
        mkdir -p "${HOME}/tmp"
fi

if [ -z "${AUTHFP}" ]; then
        echo "AUTHFP not set"
        exit 1
fi

if [ -z "${REALM_FP}" ]; then
        echo "REALM_FP not set"
fi

while [ $# -gt 0 ]; do
        case "$1" in
                -h|--help)
                        echo "Usage: $0 -ip <external-ip> [-target <target_cidr>] [-ctrl <infranet_cidr>]"
                        exit 0
                        ;;
                -ip)
                        NETWORK="$2/32"
                        shift 2
                        ;;
                -ctrl)
                        INFRANET="$2"
                        shift 2
                        ;;
                -target)
                        TARGETNET="$2"
                        shift 2
                        ;;
                *)
                        break
                        ;;
        esac
done

COUNT=1

if [ -z "${NETWORK}" ]; then
        echo "no network"
        exit 1
fi

if [ -z "${TARGETNET}" ]; then
        TARGETNET="0.0.0.0/0"
fi

if [ -z "${INFRANET}" ]; then
        INFRANET="10.30.0.0/16"
fi

BASENET_INFRANET=${INFRANET%%/*}
BASENET_NETWORK=${NETWORK%%/*}
BASENET_TARGETNET=${TARGETNET%%/*}

# Allow the caller to supply its own tag so each run gets private working
# files. With BASENET unset this is byte-for-byte the previous value.
BASENET="${BASENET:-${BASENET_NETWORK}-${BASENET_INFRANET}-${BASENET_TARGETNET}}"

echo "NETWORK=${NETWORK} INFRANET=${INFRANET} TARGETNET=${TARGETNET} BASENET=${BASENET}"

# 1. never onto the brigade's own control node
DBNAME=${DBNAME:-"vgrealm"}
if [ "${INFRANET##*/}" != "32" ]; then
        echo "!!! SEAT MOVE NEEDS ONE TARGET CONTROL NODE: -ctrl <ip>/32, got ${INFRANET}" >&2

        exit 5
fi
CUR_CTRL="$(psql -d "${DBNAME}" -q -t -A -c "SELECT host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.endpoint_ipv4 = '${BASENET_NETWORK}'::inet AND b.main LIMIT 1;")"
if [ -z "${CUR_CTRL}" ]; then
        echo "!!! NO MAIN BRIGADE ON ${BASENET_NETWORK}" >&2

        exit 5
fi
if [ "${CUR_CTRL}" = "${INFRANET%%/*}" ]; then
        echo "!!! REFUSED: the brigade on ${BASENET_NETWORK} already lives on control ${CUR_CTRL}; a restore there fails and the switch would point at nothing" >&2

        exit 5
fi
echo "current control ${CUR_CTRL}, target control ${INFRANET%%/*}: ok"

MNT_TO=${MNT_TO:-"$(date -d '+7 day' +%s)"}

if [ -d "/vg-snapshots/${BASENET}-migr/" ]; then
        SNAPSHOT=${SNAPSHOT:-"$(ls /vg-snapshots/${BASENET}-migr/${BASENET}*.json | tail -n 1)"}
        if [ -n "${SNAPSHOT}" ] && [ -s "${SNAPSHOT}" ]; then
                echo "existing snapshot: ${SNAPSHOT}"
        fi
fi

if [ -z "${SNAPSHOT}" ] || [ ! -s "${SNAPSHOT}" ]; then
        echo "sudo -u vgsnaps /opt/vg-dc-snaps/collectsnaps.sh -tag \"${BASENET}-migr\" -net \"${NETWORK}\" -ad -mnt \"${MNT_TO}\""
        sudo -u vgsnaps /opt/vg-dc-snaps/collectsnaps.sh -tag "${BASENET}-migr" -net "${NETWORK}" -ad -mnt "${MNT_TO}"
        jq -r '"errors_count=\(.errors_count), total_count=\(.total_count)"' < "$(ls /vg-snapshots/${BASENET}-migr/${BASENET}*.json | tail -n 1)"
        echo "$(ls /vg-snapshots/${BASENET}-migr/${BASENET}*.json | tail -n 1)"
fi

SNAPSHOT=${SNAPSHOT:-"$(ls /vg-snapshots/${BASENET}-migr/${BASENET}*.json | tail -n 1)"}
if [ -z "${SNAPSHOT}" ] || [ ! -s "${SNAPSHOT}" ]; then
        echo "no snapshot"
        exit 1
fi

DTMARK="$(basename "${SNAPSHOT}" | sed 's/^.*\-migr\-//; s/\.json$//')"

echo "BASENET=${BASENET} NETWORK=${NETWORK} TARGETNET=${TARGETNET} INFRANET=${INFRANET}"
echo "SNAPSHOT=${SNAPSHOT}"
echo "DTMARK=${DTMARK}"
echo "COUNT=${COUNT}"


RESERVATION_CONFIG_FILE="$(ls ${HOME}/tmp/${BASENET}-migr-reserv-*.json | tail -n 1)"
if [ -n "${RESERVATION_CONFIG_FILE}" ] && [ -s "${RESERVATION_CONFIG_FILE}" ]; then
        RESERVATION="$(jq -r '.reservation_id' < "${RESERVATION_CONFIG_FILE}")"
        if [ -n "$RESERVATION" ]; then
                if ! echo "$RESERVATION" | grep -Eq '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'; then
                        echo "Invalid UUID"
                        exit 1
                fi
        fi
fi


if [ -z "${RESERVATION_CONFIG_FILE}" ] || [ ! -s "${RESERVATION_CONFIG_FILE}" ] || [ -z "$RESERVATION" ]; then
        echo "RESERVATION CREATE..."
        echo "/opt/vg-dc-snaps/create_reservation.sh create -nc -in \"${INFRANET}\" -en \"${TARGETNET}\" \"$COUNT\""

        # -en was echoed above but never passed, so -target/-net never reached the
        # reservation and a straddling pair could hand out an address outside the
        # requested range (found 2026-09-29). TARGETNET defaults to 0.0.0.0/0, which
        # is also create_reservation.sh's own default, so this is a no-op without it.
        RESERVATION="$(/opt/vg-dc-snaps/create_reservation.sh create -nc -in "${INFRANET}" -en "${TARGETNET}" "$COUNT" 2>&1 | grep "Created reservation:" | cut -f 3 -d ' ')"
        if ! echo "${RESERVATION}" | grep -Eq '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'; then
                echo "Invalid UUID"

                exit 1
        fi

        rshort="${RESERVATION%%-*}"

        echo "RESERVATION: ${NETWORK} ${RESERVATION} ($rshort) ${COUNT}"

        RESERVATION_CONFIG_FILE="${HOME}/tmp/${BASENET}-migr-reserv-${rshort}.json"

        echo "/opt/vg-dc-snaps/create_reservation.sh genconf \"${RESERVATION}\" > \"${RESERVATION_CONFIG_FILE}\""
        /opt/vg-dc-snaps/create_reservation.sh genconf "${RESERVATION}" > "${RESERVATION_CONFIG_FILE}"
fi

set -e

PREPARED_FILE="${HOME}/tmp/${BASENET}-migr-prepared-${DTMARK}.json"

if [ ! -s "${PREPARED_FILE}" ]; then
        echo "/opt/vg-dc-snaps/snap_prepare -fp \"${AUTHFP}\" < \"${SNAPSHOT}\" > \"${PREPARED_FILE}\""
        /opt/vg-dc-snaps/snap_prepare -fp "${AUTHFP}" < "${SNAPSHOT}" > "${PREPARED_FILE}"
fi

echo "PREPARE COMPLETE: ${RESERVATION_CONFIG_FILE} | ${PREPARED_FILE}"

PLAN_FILE="${HOME}/tmp/${BASENET}-migr-plan-${DTMARK}.json"

if [ ! -s "${PLAN_FILE}" ]; then
        echo "/opt/vg-dc-snaps/recodesnaps -tfp \"${REALM_FP}\" -c \"${RESERVATION_CONFIG_FILE}\" -rkeys \"/etc/vg-dc-snaps/realms_keys\" -in \"${PREPARED_FILE}\" -out \"${PLAN_FILE}\""
        /opt/vg-dc-snaps/recodesnaps -tfp "${REALM_FP}" -c "${RESERVATION_CONFIG_FILE}" -rkeys "/etc/vg-dc-snaps/realms_keys" -in "${PREPARED_FILE}" -out "${PLAN_FILE}"
fi

echo "RECODE COMPLETE: ${PLAN_FILE}"

echo "/opt/vg-dc-snaps/restoresnaps -r \"${RESERVATION}\" -f \"${PLAN_FILE}\" 2>&1"
# 2. switch only after a clean restore (exit status AND output)
RESTORE_LOG="${HOME}/tmp/${BASENET}-migr-restore-${DTMARK}.log"
RESTORE_RC=0
/opt/vg-dc-snaps/restoresnaps -r "${RESERVATION}" -f "${PLAN_FILE}" > "${RESTORE_LOG}" 2>&1 || RESTORE_RC=$?
cat "${RESTORE_LOG}"
if [ "${RESTORE_RC}" -ne 0 ] || grep -q '^ERROR:' "${RESTORE_LOG}"; then
        echo "!!! RESTORE FAILED (exit ${RESTORE_RC}), NOT SWITCHING: ${PLAN_FILE}" >&2

        exit 4
fi


echo "SWKTCH LOCAL"
echo "NETWORK=${NETWORK} BASENET=${BASENET} TARGETNET=${TARGETNET}"
echo "RESERVATION: ${RESERVATION}"
echo "DTMARK: ${DTMARK}"
echo "PLAN_FILE: ${PLAN_FILE}"
echo "PREPARED_FILE: ${PREPARED_FILE}"

echo "/opt/vg-dc-snaps/switch_local_migr.sh switch -r \"${RESERVATION}\" -f \"${PREPARED_FILE}\""
if ! /opt/vg-dc-snaps/switch_local_migr.sh switch -r "${RESERVATION}" -f "${PREPARED_FILE}"; then
        echo "!!! SWITCH LOCAL FAILED: ${PREPARED_FILE}" >&2

        exit 2
fi

echo sudo -u vgvpnapi SSH_KEY=/home/vgvpnapi/.ssh/id_ed25519 /opt/vg-dc-vpnapi/delegation-sync.sh
if ! sudo -u vgvpnapi SSH_KEY=/home/vgvpnapi/.ssh/id_ed25519 /opt/vg-dc-vpnapi/delegation-sync.sh; then
        echo "!!! SWITCH LOCAL DELEGATION SYNC FAILED: ${PREPARED_FILE}" >&2

        exit 3
fi

echo "SWITCH LOCAL COMPLETE: ${PREPARED_FILE}"
