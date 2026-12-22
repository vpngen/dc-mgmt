-- dead-free-slots.sql -- free usable addresses on the dead Hostkey servers: can 18 be emptied onto them (dead -> dead)?
-- Read-only. vgmigr:  psql -d vgrealm -f dead-free-slots.sql
-- free = brigades.slots on an active pair with an enabled address (same definition as pool-state.sql item 01).
\pset footer off
WITH srv AS (SELECT unnest(ARRAY[14,20,22,24,26,27,29,30,32,34,37,51,52,54,59,60]) AS n),
f AS (
	SELECT network(set_masklen(p.control_ip, 24)) AS net, count(*) AS free
	FROM brigades.slots sl
	JOIN pairs.pairs p ON p.pair_id = sl.pair_id
	JOIN pairs.pairs_endpoints_ipv4 pe ON pe.endpoint_ipv4 = sl.endpoint_ipv4
	WHERE p.is_active AND pe.enabled GROUP BY 1
),
b AS (
	SELECT network(set_masklen(p.control_ip, 24)) AS net, count(*) FILTER (WHERE b.main) AS mains, count(*) FILTER (WHERE NOT b.main) AS parked
	FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id GROUP BY 1
)
SELECT s.n AS server, coalesce(b.mains, 0) AS mains, coalesce(b.parked, 0) AS parked, coalesce(f.free, 0) AS free_usable
FROM srv s
LEFT JOIN f ON f.net = ('10.30.' || s.n || '.0/24')::cidr
LEFT JOIN b ON b.net = ('10.30.' || s.n || '.0/24')::cidr
UNION ALL
SELECT NULL, sum(coalesce(b.mains, 0)), sum(coalesce(b.parked, 0)), sum(coalesce(f.free, 0))
FROM srv s
LEFT JOIN f ON f.net = ('10.30.' || s.n || '.0/24')::cidr
LEFT JOIN b ON b.net = ('10.30.' || s.n || '.0/24')::cidr
ORDER BY 1 NULLS LAST;
