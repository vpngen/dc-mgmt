BEGIN;

SELECT _v.assert_user_is_superuser();

SELECT _v.register_patch( '050-pro-brigades', ARRAY[  '001-init', '002-roles', '003-stats', '004-stats', '005-stats', '006-stats', '007-stats', '008-domains', '009-domains', '010-viewfixes', '011-collectsnaps', '012-brigades-instance', '013-slot-flags', '014-viewfixes', '015-stats', '016-viewfixes', '017-viewfixes', '018-viewfixes', '019-ctrl-keys', '020-viewfixes', '021-vgmigr-role', '022-fix-brigades', '023-fix-brigades2', '024-fix-stats', '025-orders', '026-vgs-roles', '027-zones', '028-orders-ref', '029-nameservers', '030-viewsfixes', '031-socket-gen', '032-socket-gen-fix', '033-socket-gen-fix', '034-isolation-groups', '035-stats-add-lastseen', '036-stats-add-instance_created_at', '037-replications', '038-stats-protection', '039-stats-migr-carryforward-grant', '040-endpoint-reachability', '041-endpoint-reachability-provenance', '042-slot-reclaim']);

-- The realm's own copy of the ministry's PRO decision per brigade.
--
-- PRO lives in the ministry (head.brigadier_pro); the realm learns about it
-- only through the proon/prooff relay (turnon-pro). turnon-pro writes every
-- relay here, so the PRO mover (pro-batch-move.sh) and pro-outside-scan.sh
-- can find PRO brigades (state trial or paid) that live outside the PRO
-- control networks (PRO_INTERNAL_NETWORKS) with one local query instead of
-- an ssh fan-out over the fleet. A brigade whose PRO ended stays where it is
-- (decision 2026-12-22); its row just records the last state.
--
-- No foreign key on purpose: a brigade can be deleted on the realm while the
-- ministry still relays; the row is informational.
CREATE TABLE :"schema_brigades_name".pro_brigades (
        brigade_id      uuid PRIMARY KEY,
        state           text NOT NULL,
        until           timestamp without time zone,
        updated_at      timestamp without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'UTC')
);

CREATE INDEX pro_brigades_state_idx ON :"schema_brigades_name".pro_brigades (state);

-- turnon-pro runs in the vpnapi context (writes); the mover runs as vgadmin
-- and vgmigr (reads).
GRANT SELECT, INSERT, UPDATE ON :"schema_brigades_name".pro_brigades TO :"brigades_dbuser";
GRANT SELECT ON :"schema_brigades_name".pro_brigades TO :"pairs_dbuser";
GRANT SELECT ON :"schema_brigades_name".pro_brigades TO :"migr_dbuser";

COMMIT;
