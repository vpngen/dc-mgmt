BEGIN;

SELECT _v.assert_user_is_superuser();

SELECT _v.register_patch( '043-shared-seats', ARRAY[ '001-init', '002-roles', '003-stats', '004-stats', '005-stats', '006-stats', '007-stats', '008-domains', '009-domains', '010-viewfixes', '011-collectsnaps', '012-brigades-instance', '013-slot-flags', '014-viewfixes', '015-stats', '016-viewfixes', '017-viewfixes', '018-viewfixes', '019-ctrl-keys', '020-viewfixes', '021-vgmigr-role', '022-fix-brigades', '023-fix-brigades2', '024-fix-stats', '025-orders', '026-vgs-roles', '027-zones', '028-orders-ref', '029-nameservers', '030-viewsfixes', '031-socket-gen', '032-socket-gen-fix', '033-socket-gen-fix', '034-isolation-groups', '035-stats-add-lastseen', '036-stats-add-instance_created_at', '037-replications', '038-stats-protection', '039-stats-migr-carryforward-grant', '040-endpoint-reachability', '041-endpoint-reachability-provenance', '042-slot-reclaim']);

-- Two brigades on one purchased IPv4 ("seats"). The second brigade on a public
-- address X lives on a virtual identity V (198.18.0.0/15), which is a normal slot
-- in pairs_endpoints_ipv4 and stays brigades.endpoint_ipv4. V is not routable:
-- the endpoint's front namespace forwards X's ports to it (/etc/wg-front.map).
--
-- DNS must publish X for the domain of a brigade sitting on V. One row here per
-- virtual identity says which public address serves it. An address with no row
-- (every classic slot) is published as itself, so an empty table changes nothing.
CREATE TABLE :"schema_pairs_name".shared_seats (
        identity_ipv4 inet PRIMARY KEY
                REFERENCES :"schema_pairs_name".pairs_endpoints_ipv4 (endpoint_ipv4),
        public_ipv4 inet NOT NULL
                REFERENCES :"schema_pairs_name".pairs_endpoints_ipv4 (endpoint_ipv4),
        update_time timestamp with time zone NOT NULL DEFAULT (now() AT TIME ZONE 'UTC'),
        CHECK (family(identity_ipv4) = 4 AND masklen(identity_ipv4) = 32),
        CHECK (family(public_ipv4) = 4 AND masklen(public_ipv4) = 32),
        CHECK (identity_ipv4 <> public_ipv4)
);

CREATE INDEX shared_seats_public_ipv4_idx ON :"schema_pairs_name".shared_seats (public_ipv4);

-- Readable by everyone: the delegation list (addbrigade, delbrigade, vgsbrigades,
-- delegation-sync) joins it, and those binaries run under several OS users. Any
-- role that can read pairs.pairs today already has USAGE on the schema, so it can
-- run the new query too; a missing grant would fail the DNS sync mid-migration.
-- It holds no secret, only an address mapping. Writes stay with the pairs owner.
GRANT SELECT ON :"schema_pairs_name".shared_seats TO PUBLIC;
GRANT SELECT,INSERT,UPDATE,DELETE ON :"schema_pairs_name".shared_seats TO :"pairs_dbuser";

COMMIT;
