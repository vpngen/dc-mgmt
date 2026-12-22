#!/bin/sh
# release-server-17.sh -- remove server 17 (tulyev-es-1, incus, two seats per address) from vgrealm so
# Oleg can take the machine back (16.11). Same pattern as 40-cleanup-old-17.sh of 03.11, for the rebuilt
# 17: its addresses are the X seats on 94.131.124/127 and the V identities 198.18.5/6, so every address
# set here is taken from the pairs of 10.30.17, never from a hard-coded range. Run as vgadmin on the head
# node, only after `migr-evacuate-to-seats.sh carry` (vgmigr) and an accepted seat-vless-audit of 17.
#
#   release-server-17.sh        dry run: exports the rows to files, runs the whole transaction, prints
#                               the counts, then ROLLBACK -- the database is unchanged
#   release-server-17.sh -y     the same, then COMMIT
#
# What goes: the parked brigade rows on 10.30.17 (every one must have its main elsewhere), domain rows
# on 17 addresses that no brigade references, orphaned and replicated rows of those addresses, the
# shared_seats rows, the address rows and the pair rows. Guards abort if a main brigade, an active
# pair, a parked row without a main, a referenced domain or a reservation is found.
# Exports first (new files): ~/release-17-<date>/db-17-<table>.csv
set -eu
LAN=${LAN:-10.30.17.0/24}
B=${HOME}/release-17-$(date -u +%Y%m%d-%H%M); mkdir -p "$B"; chmod 700 "$B"
MODE=ROLLBACK; [ "${1:-}" = "-y" ] && MODE=COMMIT

q() { psql -d vgrealm -X -q -t -A -c "$1"; }
die() { echo "!!! $*" >&2; exit 1; }

PAIRS="SELECT pair_id FROM pairs.pairs WHERE control_ip <<= '${LAN}'::inet"
ADDR="SELECT endpoint_ipv4 FROM pairs.pairs_endpoints_ipv4 WHERE pair_id IN (${PAIRS})"

echo "== guards"
[ "$(q "SELECT count(*) FROM pairs.pairs WHERE control_ip <<= '${LAN}'::inet")" -gt 0 ] || die "no pairs on ${LAN} -- nothing to release"
[ "$(q "SELECT count(*) FROM brigades.brigades WHERE main AND pair_id IN (${PAIRS})")" = 0 ] || die "MAIN brigades on ${LAN} -- stop"
[ "$(q "SELECT count(*) FROM pairs.pairs WHERE control_ip <<= '${LAN}'::inet AND is_active")" = 0 ] || die "active pairs on ${LAN} -- deactivate them first"
[ "$(q "SELECT count(*) FROM brigades.brigades o WHERE NOT o.main AND o.pair_id IN (${PAIRS}) AND NOT EXISTS (SELECT 1 FROM brigades.brigades m WHERE m.brigade_id = o.brigade_id AND m.main)")" = 0 ] || die "a parked row on ${LAN} has no main elsewhere -- stop"
[ "$(q "SELECT count(*) FROM brigades.domains_endpoints_ipv4 d JOIN brigades.brigades b ON b.domain_name = d.domain_name AND b.main WHERE d.endpoint_ipv4 IN (${ADDR})")" = 0 ] || die "a main brigade still references a domain on a 17 address -- stop"
[ "$(q "SELECT count(*) FROM brigades.reserved_endpoints_ipv4 WHERE endpoint_ipv4 IN (${ADDR})")" = 0 ] || die "reservations on 17 addresses -- release them first"
[ "$(q "SELECT count(*) FROM brigades.brigades WHERE pair_id NOT IN (${PAIRS}) AND endpoint_ipv4 IN (${ADDR})")" = 0 ] || die "a brigade of another pair uses a 17 address -- stop"
echo "   all guards passed: $(q "SELECT count(*) FROM pairs.pairs WHERE control_ip <<= '${LAN}'::inet") pairs, $(q "${ADDR}" | wc -l) addresses, $(q "SELECT count(*) FROM brigades.brigades WHERE pair_id IN (${PAIRS})") parked rows"

echo "== export to $B (new files)"
psql -d vgrealm -X -q -c "\\copy (SELECT * FROM brigades.brigades WHERE pair_id IN (${PAIRS})) TO '$B/db-17-brigades.csv' CSV HEADER"
psql -d vgrealm -X -q -c "\\copy (SELECT * FROM brigades.domains_endpoints_ipv4 WHERE endpoint_ipv4 IN (${ADDR})) TO '$B/db-17-domains.csv' CSV HEADER"
psql -d vgrealm -X -q -c "\\copy (SELECT * FROM brigades.orphaned_endpoints_ipv4 WHERE endpoint_ipv4 IN (${ADDR})) TO '$B/db-17-orphaned.csv' CSV HEADER"
psql -d vgrealm -X -q -c "\\copy (SELECT * FROM pairs.shared_seats WHERE identity_ipv4 IN (${ADDR}) OR public_ipv4 IN (${ADDR})) TO '$B/db-17-shared_seats.csv' CSV HEADER"
psql -d vgrealm -X -q -c "\\copy (SELECT * FROM pairs.pairs_endpoints_ipv4 WHERE pair_id IN (${PAIRS})) TO '$B/db-17-pairs_endpoints.csv' CSV HEADER"
psql -d vgrealm -X -q -c "\\copy (SELECT * FROM pairs.pairs WHERE control_ip <<= '${LAN}'::inet) TO '$B/db-17-pairs.csv' CSV HEADER"
wc -l "$B"/db-17-*.csv | sed 's/^/   /'

echo "== transaction ($MODE)"
psql -d vgrealm -X -v ON_ERROR_STOP=1 <<SQL
BEGIN;
CREATE TEMP TABLE rel_addr ON COMMIT DROP AS ${ADDR};
WITH d AS (DELETE FROM brigades.brigades WHERE NOT main AND pair_id IN (${PAIRS}) RETURNING 1) SELECT 'parked brigade rows' AS deleted, count(*) FROM d;
WITH d AS (DELETE FROM brigades.domains_endpoints_ipv4 WHERE endpoint_ipv4 IN (SELECT endpoint_ipv4 FROM rel_addr) AND domain_name NOT IN (SELECT domain_name FROM brigades.brigades WHERE domain_name IS NOT NULL) RETURNING 1) SELECT 'domain rows', count(*) FROM d;
WITH d AS (DELETE FROM brigades.orphaned_endpoints_ipv4 WHERE endpoint_ipv4 IN (SELECT endpoint_ipv4 FROM rel_addr) RETURNING 1) SELECT 'orphaned addresses', count(*) FROM d;
WITH d AS (DELETE FROM brigades.replicated_endpoints_ipv4 WHERE endpoint_ipv4 IN (SELECT endpoint_ipv4 FROM rel_addr) RETURNING 1) SELECT 'replicated rows', count(*) FROM d;
WITH d AS (DELETE FROM pairs.shared_seats WHERE identity_ipv4 IN (SELECT endpoint_ipv4 FROM rel_addr) OR public_ipv4 IN (SELECT endpoint_ipv4 FROM rel_addr) RETURNING 1) SELECT 'shared_seats rows', count(*) FROM d;
WITH d AS (DELETE FROM pairs.pairs_endpoints_ipv4 WHERE pair_id IN (${PAIRS}) RETURNING 1) SELECT 'address rows', count(*) FROM d;
WITH d AS (DELETE FROM pairs.pairs WHERE control_ip <<= '${LAN}'::inet RETURNING 1) SELECT 'pair rows', count(*) FROM d;
SELECT 'left on ${LAN}: pairs' AS check, count(*) FROM pairs.pairs WHERE control_ip <<= '${LAN}'::inet;
SELECT 'left: brigades on released addresses', count(*) FROM brigades.brigades WHERE endpoint_ipv4 IN (SELECT endpoint_ipv4 FROM rel_addr);
${MODE};
SQL
echo "== ${MODE} done$( [ "${MODE}" = ROLLBACK ] && echo ' -- nothing changed; rerun with -y on the go')"
