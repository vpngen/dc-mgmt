-- fleet-status.sql -- brigades and MAU by server tier, servers needed to rescue the blocked tier, MAU at stake.
-- Read-only. vgmigr on the head node:  psql -d vgrealm -f fleet-status.sql
--
-- Tiers (edit the two lists when servers change):
--   1 blocked  Hostkey (all 19) + 38 + 17 (17 holds only parked copies since 10.11)
--   2 at risk  21 and 10.30.3 (Tulyev / the provider of throttled 10.30.2), 55 (Hostkey, incus)
--   3 healthy  everything else (ColoCenter 66/67/69/70, PrivateLayer 68)
-- MAU = sum(active_users_count) of main brigades (30-day rolling; matched the reported MAU to 0.3 %).
-- "pre-ban" = the larger of today's active count and the 15.10 snapshot (stats.brigades_stats_snap_20261015),
-- because blocked users age out of the 30-day window and make a big blocked brigade look small.
-- Servers: 506 addresses per server (10.30.3: 32 pairs); one brigade per IP = 506, two per IP = 1,012.

\pset footer off
\echo '== 1. brigades, keys and MAU by tier and server'
WITH m AS (
	SELECT b.brigade_id,
	       network(set_masklen(p.control_ip, 24)) AS srv,
	       CASE WHEN network(set_masklen(p.control_ip, 24)) <<= ANY (ARRAY['10.30.14.0/24','10.30.17.0/24','10.30.18.0/24','10.30.20.0/24','10.30.22.0/24','10.30.24.0/24','10.30.26.0/24','10.30.27.0/24','10.30.29.0/24','10.30.30.0/24','10.30.32.0/24','10.30.33.0/24','10.30.34.0/24','10.30.37.0/24','10.30.38.0/24','10.30.51.0/24','10.30.52.0/24','10.30.53.0/24','10.30.54.0/24','10.30.59.0/24','10.30.60.0/24']::cidr[]) THEN '1 blocked'
	            WHEN network(set_masklen(p.control_ip, 24)) <<= ANY (ARRAY['10.30.3.0/24','10.30.21.0/24','10.30.55.0/24']::cidr[]) THEN '2 at risk'
	            ELSE '3 healthy' END AS tier,
	       coalesce(bs.active_users_count, 0) AS au, coalesce(bs.total_users_count, 0) AS keys, bs.last_seen
	FROM brigades.brigades b
	JOIN pairs.pairs p ON p.pair_id = b.pair_id
	LEFT JOIN stats.brigades_stats bs ON bs.brigade_id = b.brigade_id AND bs.instance_id IS NOT DISTINCT FROM b.instance_id
	WHERE b.main
)
SELECT tier, srv AS server, count(*) AS brigades,
       count(*) FILTER (WHERE last_seen > (now() AT TIME ZONE 'utc') - interval '7 days') AS seen_7d,
       sum(keys) AS keys, sum(au) AS mau
FROM m GROUP BY ROLLUP (tier, srv) ORDER BY tier NULLS LAST, srv NULLS FIRST;

\echo '== 2. servers needed to rescue the BLOCKED tier, by brigade size (active users)'
WITH m AS (
	SELECT b.brigade_id, coalesce(bs.active_users_count, 0) AS au
	FROM brigades.brigades b
	JOIN pairs.pairs p ON p.pair_id = b.pair_id
	LEFT JOIN stats.brigades_stats bs ON bs.brigade_id = b.brigade_id AND bs.instance_id IS NOT DISTINCT FROM b.instance_id
	WHERE b.main AND network(set_masklen(p.control_ip, 24)) <<= ANY (ARRAY['10.30.14.0/24','10.30.17.0/24','10.30.18.0/24','10.30.20.0/24','10.30.22.0/24','10.30.24.0/24','10.30.26.0/24','10.30.27.0/24','10.30.29.0/24','10.30.30.0/24','10.30.32.0/24','10.30.33.0/24','10.30.34.0/24','10.30.37.0/24','10.30.38.0/24','10.30.51.0/24','10.30.52.0/24','10.30.53.0/24','10.30.54.0/24','10.30.59.0/24','10.30.60.0/24']::cidr[])
), s AS (
	SELECT brigade_id, max(active_users_count) AS au FROM stats.brigades_stats_snap_20261015 WHERE main GROUP BY 1
), j AS (
	SELECT m.au AS now_au, GREATEST(m.au, coalesce(s.au, 0)) AS pre_au FROM m LEFT JOIN s ON s.brigade_id = m.brigade_id
)
SELECT th || '+' AS active_users,
       count(*) FILTER (WHERE now_au >= th) AS brigades_now,
       ceil(count(*) FILTER (WHERE now_au >= th) / 506.0) AS servers_1_per_ip,
       ceil(count(*) FILTER (WHERE now_au >= th) / 1012.0) AS servers_2_per_ip,
       sum(now_au) FILTER (WHERE now_au >= th) AS mau_now,
       count(*) FILTER (WHERE pre_au >= th) AS brigades_preban,
       ceil(count(*) FILTER (WHERE pre_au >= th) / 506.0) AS srv_1ip_preban,
       ceil(count(*) FILTER (WHERE pre_au >= th) / 1012.0) AS srv_2ip_preban,
       sum(pre_au) FILTER (WHERE pre_au >= th) AS mau_preban
FROM j, (VALUES (1), (5), (10), (15), (20)) v(th)
GROUP BY th ORDER BY th;

\echo '== 3. MAU: now vs pre-ban, what the blocked tier still counts, and what getwasted can delete soon'
WITH m AS (
	SELECT CASE WHEN network(set_masklen(p.control_ip, 24)) <<= ANY (ARRAY['10.30.14.0/24','10.30.17.0/24','10.30.18.0/24','10.30.20.0/24','10.30.22.0/24','10.30.24.0/24','10.30.26.0/24','10.30.27.0/24','10.30.29.0/24','10.30.30.0/24','10.30.32.0/24','10.30.33.0/24','10.30.34.0/24','10.30.37.0/24','10.30.38.0/24','10.30.51.0/24','10.30.52.0/24','10.30.53.0/24','10.30.54.0/24','10.30.59.0/24','10.30.60.0/24']::cidr[]) THEN '1 blocked'
	            WHEN network(set_masklen(p.control_ip, 24)) <<= ANY (ARRAY['10.30.3.0/24','10.30.21.0/24','10.30.55.0/24']::cidr[]) THEN '2 at risk'
	            ELSE '3 healthy' END AS tier,
	       coalesce(bs.active_users_count, 0) AS au, bs.protected_until AS prot
	FROM brigades.brigades b
	JOIN pairs.pairs p ON p.pair_id = b.pair_id
	LEFT JOIN stats.brigades_stats bs ON bs.brigade_id = b.brigade_id AND bs.instance_id IS NOT DISTINCT FROM b.instance_id
	WHERE b.main
)
SELECT tier, count(*) AS brigades, sum(au) AS mau_now,
       round(100.0 * sum(au) / (SELECT sum(au) FROM m), 1) AS mau_share_pct,
       count(*) FILTER (WHERE au < 5 AND (prot IS NULL OR prot < (now() AT TIME ZONE 'utc') + interval '7 days')) AS deletable_within_7d,
       sum(au) FILTER (WHERE au < 5 AND (prot IS NULL OR prot < (now() AT TIME ZONE 'utc') + interval '7 days')) AS their_mau,
       count(*) FILTER (WHERE prot BETWEEN (now() AT TIME ZONE 'utc') AND (now() AT TIME ZONE 'utc') + interval '7 days') AS protection_ends_7d,
       min(prot) FILTER (WHERE prot > (now() AT TIME ZONE 'utc')) AS next_protection_end
FROM m GROUP BY ROLLUP (tier) ORDER BY tier NULLS LAST;

\echo '== pre-ban baseline (15.10 snapshot, mains)'
SELECT count(*) AS brigades, sum(active_users_count) AS mau FROM stats.brigades_stats_snap_20261015 WHERE main;
