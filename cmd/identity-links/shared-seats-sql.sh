#!/bin/sh
#
# Turn an endpoint's /etc/wg-front.map into SQL for pairs.shared_seats, so DNS
# publishes the shared public address for brigades on a virtual identity.
#
#   shared-seats-sql.sh add <wg-front.map>   upsert every "V X" line (V != X)
#   shared-seats-sql.sh del <wg-front.map>   delete those identities again
#
# Prints SQL only; pipe it into psql on the head node. "X X" lines (the primary
# seat) and comments are skipped. "add" refuses the whole file, nothing written,
# unless every V and X is a slot of the SAME pair.

set -e

usage() {
        echo "Usage: $0 add|del <wg-front.map>" >&2
        exit 1
}

[ $# -eq 2 ] || usage
MODE="$1"
MAP="$2"
[ -s "${MAP}" ] || { echo "no map file: ${MAP}" >&2; exit 1; }

ip4='^[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+$'

values="$(awk -v re="${ip4}" '
        /^[[:space:]]*(#|$)/ { next }
        NF != 2 || $1 !~ re || $2 !~ re { printf "bad line %d: %s\n", NR, $0 > "/dev/stderr"; bad = 1; next }
        $1 == $2 { next }
        { printf "%s(%s::inet, %s::inet)", sep, "\047" $1 "\047", "\047" $2 "\047"; sep = ",\n        " }
        END { exit bad }
' "${MAP}")"

[ -n "${values}" ] || { echo "no second-seat lines in ${MAP}" >&2; exit 1; }

case "${MODE}" in
add)
        cat <<EOF
BEGIN;

CREATE TEMP TABLE seat_map (identity_ipv4 inet PRIMARY KEY, public_ipv4 inet NOT NULL) ON COMMIT DROP;
INSERT INTO seat_map VALUES
        ${values};

DO \$\$
DECLARE
        want int;
        ok int;
BEGIN
        SELECT count(*) INTO want FROM seat_map;
        SELECT count(*) INTO ok
        FROM seat_map s
        JOIN pairs.pairs_endpoints_ipv4 v ON v.endpoint_ipv4 = s.identity_ipv4
        JOIN pairs.pairs_endpoints_ipv4 x ON x.endpoint_ipv4 = s.public_ipv4 AND x.pair_id = v.pair_id;
        IF ok <> want THEN
                RAISE EXCEPTION 'only % of % map lines have V and X as slots of one pair; nothing written', ok, want;
        END IF;
END
\$\$;

INSERT INTO pairs.shared_seats (identity_ipv4, public_ipv4)
SELECT identity_ipv4, public_ipv4 FROM seat_map
ON CONFLICT (identity_ipv4) DO UPDATE
        SET public_ipv4 = EXCLUDED.public_ipv4, update_time = now() AT TIME ZONE 'UTC';

SELECT ss.identity_ipv4, ss.public_ipv4, d.domain_name
FROM pairs.shared_seats ss
LEFT JOIN brigades.domains_endpoints_ipv4 d ON d.endpoint_ipv4 = ss.identity_ipv4
WHERE ss.identity_ipv4 IN (SELECT identity_ipv4 FROM seat_map)
ORDER BY ss.identity_ipv4;

COMMIT;
EOF
        ;;
del)
        cat <<EOF
BEGIN;

DELETE FROM pairs.shared_seats
WHERE (identity_ipv4, public_ipv4) IN (VALUES
        ${values})
RETURNING identity_ipv4, public_ipv4;

COMMIT;
EOF
        ;;
*)
        usage
        ;;
esac
