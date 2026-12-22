-- server-18-19.sql -- what is left on servers 18 and 19 (Oleg K 16.11: "if they are blocked, take the people off and give
-- at least one machine back"). Read-only. vgmigr on the head node:  psql -d vgrealm -f server-18-19.sql
\pset footer off
\echo '== 1. pairs registered per server (19 is not in our hypervisor map: 0 rows here = not ours)'
SELECT network(set_masklen(control_ip, 24)) AS server, count(*) AS pairs,
       count(*) FILTER (WHERE is_active) AS active_pairs
FROM pairs.pairs WHERE control_ip <<= ANY (ARRAY['10.30.18.0/24','10.30.19.0/24']::cidr[]) GROUP BY 1 ORDER BY 1;

\echo '== 2. brigades per server: mains, parked copies, how many are really used'
WITH m AS (
	SELECT network(set_masklen(p.control_ip, 24)) AS srv, b.main,
	       coalesce(bs.active_users_count, 0) AS au, bs.last_seen
	FROM brigades.brigades b
	JOIN pairs.pairs p ON p.pair_id = b.pair_id
	LEFT JOIN stats.brigades_stats bs ON bs.brigade_id = b.brigade_id AND bs.instance_id IS NOT DISTINCT FROM b.instance_id
	WHERE p.control_ip <<= ANY (ARRAY['10.30.18.0/24','10.30.19.0/24']::cidr[])
)
SELECT srv AS server,
       count(*) FILTER (WHERE main) AS mains,
       count(*) FILTER (WHERE NOT main) AS parked,
       count(*) FILTER (WHERE main AND last_seen > (now() AT TIME ZONE 'utc') - interval '1 day') AS seen_24h,
       count(*) FILTER (WHERE main AND last_seen > (now() AT TIME ZONE 'utc') - interval '7 days') AS seen_7d,
       count(*) FILTER (WHERE main AND au >= 5) AS mains_5plus,
       sum(au) FILTER (WHERE main) AS mau
FROM m GROUP BY 1 ORDER BY 1;

\echo '== 3. the same split by size: what a move would actually carry'
WITH m AS (
	SELECT network(set_masklen(p.control_ip, 24)) AS srv, coalesce(bs.active_users_count, 0) AS au, bs.last_seen
	FROM brigades.brigades b
	JOIN pairs.pairs p ON p.pair_id = b.pair_id
	LEFT JOIN stats.brigades_stats bs ON bs.brigade_id = b.brigade_id AND bs.instance_id IS NOT DISTINCT FROM b.instance_id
	WHERE b.main AND p.control_ip <<= ANY (ARRAY['10.30.18.0/24','10.30.19.0/24']::cidr[])
)
SELECT srv AS server, th || '+' AS active_users, count(*) FILTER (WHERE au >= th) AS brigades,
       count(*) FILTER (WHERE au >= th AND last_seen > (now() AT TIME ZONE 'utc') - interval '1 day') AS of_them_seen_24h,
       sum(au) FILTER (WHERE au >= th) AS mau
FROM m, (VALUES (1), (5), (10), (20)) v(th) GROUP BY srv, th ORDER BY srv, th;
