-- Dark brigades: keydesk reporting, nobody served.
--
-- Supersedes dark-after-migration.sql, which had two defects that both
-- inflated the "froze at migration" bucket:
--   1. last_seen = '0001-01-01' (never any activity) passes IS NOT NULL and
--      trivially satisfies last_seen <= instance_created_at.
--   2. last_seen <= instance_created_at + 2h also matches brigades that were
--      ALREADY dark long before we moved them, and for same-day migrations it
--      overlaps "still alive" (that is why D3 showed 140 + 94 > 195).
--
-- Baseline: last_seen is stats.LastActivity reported by the brigade itself and
-- overwritten every collection (cmd/collectstats/main.go:354). A stale value in
-- a FRESH sample is a positive statement that nothing happened - that pairing is
-- what makes it diagnostic. All protocols feed it, so it cannot isolate xray.

\set fresh   '(now() AT TIME ZONE ''utc'') - interval ''2 days'''
\set darkcut '(now() AT TIME ZONE ''utc'') - interval ''7 days'''
\set epoch   '''1970-01-01''::timestamp'

-- E1. Clean census. 'never used' is split out instead of polluting the rest.
SELECT CASE
         WHEN bs.last_seen IS NULL OR bs.last_seen < :epoch        THEN '0. never used'
         WHEN bs.instance_created_at > :fresh                      THEN '1. moved <2d ago (too early to judge)'
         WHEN bs.last_seen BETWEEN bs.instance_created_at - interval '1 hour'
                               AND bs.instance_created_at + interval '6 hours'
                                                                   THEN '2. FROZE AT THE MOVE'
         WHEN bs.last_seen < bs.instance_created_at - interval '1 day'
                                                                   THEN '3. was already dark when we moved it'
         ELSE                                                           '4. went dark on its own'
       END                                                             AS kind,
       COALESCE(er.latest_verdict, 'not_monitored')                    AS verdict,
       count(*)                                                        AS brigades,
       sum(bs.total_users_count)                                       AS keys_at_stake
FROM stats.brigades_stats bs
JOIN brigades.brigades b ON b.brigade_id = bs.brigade_id
                        AND b.instance_id IS NOT DISTINCT FROM bs.instance_id
LEFT JOIN stats.endpoint_reachability_recent er ON er.endpoint_ipv4 = b.endpoint_ipv4
WHERE b.main
  AND bs.update_time > :fresh
  AND bs.total_users_count > 0
  AND (bs.last_seen IS NULL OR bs.last_seen < :darkcut)
GROUP BY 1, 2
ORDER BY 1, keys_at_stake DESC;

-- E2. Genuinely froze at the move. Migration must be settled (>3d) so that a
--     healthy same-day migration cannot qualify.
SELECT b.domain_name,
       host(b.endpoint_ipv4)                                           AS endpoint,
       host(p.control_ip)                                              AS control_node,
       bs.total_users_count                                            AS keys,
       bs.instance_created_at                                          AS moved_at,
       bs.last_seen,
       COALESCE(er.latest_verdict, 'not_monitored')                    AS verdict
FROM stats.brigades_stats bs
JOIN brigades.brigades b ON b.brigade_id = bs.brigade_id
                        AND b.instance_id IS NOT DISTINCT FROM bs.instance_id
JOIN pairs.pairs p       ON p.pair_id = b.pair_id
LEFT JOIN stats.endpoint_reachability_recent er ON er.endpoint_ipv4 = b.endpoint_ipv4
WHERE b.main
  AND bs.update_time > :fresh
  AND bs.total_users_count > 0
  AND bs.last_seen >= :epoch
  AND bs.instance_created_at < (now() AT TIME ZONE 'utc') - interval '3 days'
  AND bs.last_seen BETWEEN bs.instance_created_at - interval '1 hour'
                       AND bs.instance_created_at + interval '6 hours'
ORDER BY bs.total_users_count DESC;

-- E3. THE BIG ONE: dark, green, not blocked, has users, nothing to do with a
--     move. D1 counted 422 of these holding 9,128 keys.
SELECT b.domain_name,
       host(b.endpoint_ipv4)                                           AS endpoint,
       host(p.control_ip)                                              AS control_node,
       bs.total_users_count                                            AS keys,
       bs.active_users_count                                           AS active_tail,
       bs.last_seen,
       ((now() AT TIME ZONE 'utc')::date - bs.last_seen::date)         AS dark_days,
       bs.instance_created_at::date                                    AS moved_on
FROM stats.brigades_stats bs
JOIN brigades.brigades b ON b.brigade_id = bs.brigade_id
                        AND b.instance_id IS NOT DISTINCT FROM bs.instance_id
JOIN pairs.pairs p       ON p.pair_id = b.pair_id
JOIN stats.endpoint_reachability_recent er ON er.endpoint_ipv4 = b.endpoint_ipv4
WHERE b.main
  AND bs.update_time > :fresh
  AND bs.total_users_count > 0
  AND bs.last_seen >= :epoch
  AND bs.last_seen < :darkcut
  AND er.latest_verdict = 'ok'
  AND NOT (bs.last_seen BETWEEN bs.instance_created_at - interval '1 hour'
                            AND bs.instance_created_at + interval '6 hours')
ORDER BY bs.total_users_count DESC
LIMIT 80;

-- E4. Identical last_seen across different brigades = one event, not N faults.
--     Six of the 2026-08-29 batch share 2026-08-27 11:54-11:55.
SELECT date_trunc('minute', bs.last_seen)                              AS same_minute,
       count(*)                                                        AS brigades,
       count(DISTINCT p.control_ip)                                    AS control_nodes,
       sum(bs.total_users_count)                                       AS keys,
       string_agg(DISTINCT host(p.control_ip), ', ')                   AS nodes
FROM stats.brigades_stats bs
JOIN brigades.brigades b ON b.brigade_id = bs.brigade_id
                        AND b.instance_id IS NOT DISTINCT FROM bs.instance_id
JOIN pairs.pairs p       ON p.pair_id = b.pair_id
WHERE b.main
  AND bs.update_time > :fresh
  AND bs.total_users_count > 0
  AND bs.last_seen >= :epoch
  AND bs.last_seen < :darkcut
GROUP BY 1
HAVING count(*) > 2
ORDER BY brigades DESC
LIMIT 30;

-- E5. Die-off waves, grouped on the axis that actually matters.
--     Correction to E4: that grouped by control_ip and concluded "many nodes,
--     so not one event". Wrong axis - blocking follows the ENDPOINT /24, and the
--     control node is unrelated to which endpoint range a slot sits in. Also
--     buckets to the hour, because last_seen resolution is bounded by the stats
--     pass (wg re-handshakes ~2 min, so a connected user stamps pass-time +/- 2 min)
--     and minute-grouping splits one event into several.
SELECT date_trunc('hour', bs.last_seen)                                AS wave,
       count(*)                                                        AS brigades,
       sum(bs.total_users_count)                                       AS keys,
       count(DISTINCT network(set_masklen(b.endpoint_ipv4, 24)))       AS endpoint_24s,
       count(DISTINCT p.control_ip)                                    AS control_nodes,
       count(*) FILTER (WHERE er.latest_verdict = 'blocked_ru')        AS blocked,
       count(*) FILTER (WHERE er.latest_verdict = 'ok')                AS green,
       count(*) FILTER (WHERE er.latest_verdict IS NULL)               AS unmonitored
FROM stats.brigades_stats bs
JOIN brigades.brigades b ON b.brigade_id = bs.brigade_id
                        AND b.instance_id IS NOT DISTINCT FROM bs.instance_id
JOIN pairs.pairs p       ON p.pair_id = b.pair_id
LEFT JOIN stats.endpoint_reachability_recent er ON er.endpoint_ipv4 = b.endpoint_ipv4
WHERE b.main
  AND bs.update_time > :fresh
  AND bs.total_users_count > 0
  AND bs.last_seen >= :epoch
  AND bs.last_seen < :darkcut
GROUP BY 1
HAVING count(*) > 4
ORDER BY brigades DESC
LIMIT 25;

-- E6. For the biggest waves: are the victims concentrated in a few /24s?
--     Concentrated  -> range sweep, expected, nothing to fix.
--     Scattered     -> something fleet-wide of ours broke; that IS a fault.
SELECT date_trunc('hour', bs.last_seen)                                AS wave,
       host(network(set_masklen(b.endpoint_ipv4, 24)))                 AS endpoint_24,
       count(*)                                                        AS brigades,
       sum(bs.total_users_count)                                       AS keys,
       string_agg(DISTINCT COALESCE(er.latest_verdict,'none'), ', ')   AS verdicts
FROM stats.brigades_stats bs
JOIN brigades.brigades b ON b.brigade_id = bs.brigade_id
                        AND b.instance_id IS NOT DISTINCT FROM bs.instance_id
LEFT JOIN stats.endpoint_reachability_recent er ON er.endpoint_ipv4 = b.endpoint_ipv4
WHERE b.main
  AND bs.update_time > :fresh
  AND bs.total_users_count > 0
  AND bs.last_seen >= :epoch
  AND bs.last_seen < :darkcut
  AND date_trunc('day', bs.last_seen) IN ('2026-09-22', '2026-09-12', '2026-10-02')
GROUP BY 1, 2
ORDER BY 1, brigades DESC;
