-- Read-only. Compares the DNS delegation list before and after 043-shared-seats:
-- "old" is the query delegation-sync ran until now, "new" is the one with the
-- shared_seats LEFT JOIN (internal/kdlib/dc-mgmt/delegation.go).
--
-- Every row printed is a difference. Expected:
--   - shared_seats empty: only the summary line;
--   - after seats are mapped: only domains of brigades on a virtual identity,
--     old = the identity (198.18.x.x), new = the shared public address.
-- kind = 'seat' for every row; the summary must say classic_changed = 0.

WITH old AS (
        SELECT d.domain_name, d.endpoint_ipv4 AS ip
        FROM brigades.domains_endpoints_ipv4 d
        JOIN pairs.pairs_endpoints_ipv4 pei ON d.endpoint_ipv4 = pei.endpoint_ipv4
        JOIN pairs.pairs p ON pei.pair_id = p.pair_id
        WHERE p.zone NOT IN ('astra', 'bfst', 'bmecte', 'feygin', 'kovcheg', 'insider', 'theins', 'zicer', 'zona', 'gena', 'headquaters', 'naki', 'dobro')
), new AS (
        SELECT d.domain_name, COALESCE(ss.public_ipv4, d.endpoint_ipv4) AS ip
        FROM brigades.domains_endpoints_ipv4 d
        JOIN pairs.pairs_endpoints_ipv4 pei ON d.endpoint_ipv4 = pei.endpoint_ipv4
        JOIN pairs.pairs p ON pei.pair_id = p.pair_id
        LEFT JOIN pairs.shared_seats ss ON ss.identity_ipv4 = d.endpoint_ipv4
        WHERE p.zone NOT IN ('astra', 'bfst', 'bmecte', 'feygin', 'kovcheg', 'insider', 'theins', 'zicer', 'zona', 'gena', 'headquaters', 'naki', 'dobro')
)
, diff AS (
        SELECT o.domain_name, o.ip AS old_ip, n.ip AS new_ip,
                CASE WHEN o.ip IN (SELECT identity_ipv4 FROM pairs.shared_seats)
                        AND n.ip = (SELECT public_ipv4 FROM pairs.shared_seats WHERE identity_ipv4 = o.ip)
                THEN 'seat' ELSE 'CLASSIC-CHANGED!' END AS kind
        FROM old o
        FULL JOIN new n USING (domain_name)
        WHERE o.ip IS DISTINCT FROM n.ip
)
SELECT domain_name, host(old_ip) AS old_ip, host(new_ip) AS new_ip, kind FROM diff
UNION ALL
SELECT '== summary: domains ' || (SELECT count(*) FROM old)
        || ', seats_mapped ' || (SELECT count(*) FROM pairs.shared_seats)
        || ', on_seats ' || count(*) FILTER (WHERE kind = 'seat')
        || ', classic_changed ' || count(*) FILTER (WHERE kind <> 'seat'),
        NULL, NULL, NULL
FROM diff;
