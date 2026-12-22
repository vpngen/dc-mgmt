-- SUPERSEDED 2026-10-09 by dark-brigades.sql. Kept only for the record.
--
-- Two defects, both of which inflated the "froze at migration" bucket:
--   1. last_seen = '0001-01-01' (never any activity) passes IS NOT NULL and
--      trivially satisfies last_seen <= instance_created_at. 25 of the 60 rows
--      D2 returned were that, not migration casualties.
--   2. last_seen <= instance_created_at + 2h also matches brigades already dark
--      long before the move, and for same-day migrations overlaps still_alive
--      (hence D3's top row reading 140 + 94 > 195).
-- Corrected reading of the run: 2 of 320 on 2026-09-29, 2 of 192 on 09-30.
-- Migration is not a systemic cause. Use dark-brigades.sql.

-- Бригады, которые замолчали и при этом числятся здоровыми.
--
-- Признак: статистика свежая (кейдеск жив и рапортует), а last_seen
-- (stats.LastActivity самой бригады) не двигается неделю и больше.
-- Колонка froze_at_migration показывает, совпало ли молчание с переездом:
-- если да, бригада не пережила миграцию, и никакой мониторинг этого не видит.
--
-- Найдено 2026-10-09 через №736 (crm.lefturania.org, 23.230.52.136):
-- мигрирована 29.09, LastActivity застыла в 12:40 того же дня, вердикт 'ok'.

-- D1. Сводка: сколько таких и сколько ключей в них заперто.
SELECT CASE
         WHEN bs.last_seen IS NULL                                        THEN 'никогда не видели'
         WHEN bs.last_seen <= bs.instance_created_at + interval '2 hours' THEN 'замолчала НА миграции'
         ELSE                                                                  'замолчала позже'
       END                                                                AS kind,
       COALESCE(er.latest_verdict, 'not_monitored')                       AS verdict,
       count(*)                                                           AS brigades,
       sum(bs.total_users_count)                                          AS keys_at_stake,
       sum(bs.active_users_count)                                         AS active_tail
FROM stats.brigades_stats bs
JOIN brigades.brigades b ON b.brigade_id = bs.brigade_id
                        AND b.instance_id IS NOT DISTINCT FROM bs.instance_id
LEFT JOIN stats.endpoint_reachability_recent er ON er.endpoint_ipv4 = b.endpoint_ipv4
WHERE b.main
  AND bs.update_time > (now() AT TIME ZONE 'utc') - interval '2 days'
  AND bs.total_users_count > 0
  AND (bs.last_seen IS NULL
       OR bs.last_seen < (now() AT TIME ZONE 'utc') - interval '7 days')
GROUP BY 1, 2
ORDER BY keys_at_stake DESC;

-- D2. Поимённо: те, что замолчали на миграции, самые крупные сверху.
SELECT b.domain_name,
       host(b.endpoint_ipv4)                                              AS endpoint,
       host(p.control_ip)                                                 AS control_node,
       bs.total_users_count                                               AS keys,
       bs.active_users_count                                              AS active_tail,
       bs.instance_created_at::date                                       AS migrated_on,
       bs.last_seen,
       ((now() AT TIME ZONE 'utc')::date - bs.last_seen::date)            AS dark_days,
       COALESCE(er.latest_verdict, 'not_monitored')                       AS verdict
FROM stats.brigades_stats bs
JOIN brigades.brigades b ON b.brigade_id = bs.brigade_id
                        AND b.instance_id IS NOT DISTINCT FROM bs.instance_id
JOIN pairs.pairs p       ON p.pair_id = b.pair_id
LEFT JOIN stats.endpoint_reachability_recent er ON er.endpoint_ipv4 = b.endpoint_ipv4
WHERE b.main
  AND bs.update_time > (now() AT TIME ZONE 'utc') - interval '2 days'
  AND bs.total_users_count > 0
  AND bs.last_seen IS NOT NULL
  AND bs.last_seen < (now() AT TIME ZONE 'utc') - interval '7 days'
  AND bs.last_seen <= bs.instance_created_at + interval '2 hours'
ORDER BY bs.total_users_count DESC
LIMIT 60;

-- D3. Контроль: по тем же миграционным партиям — кто переехал нормально.
--     Если в партии все тихие, виновата партия; если тихих единицы — слоты.
SELECT bs.instance_created_at::date                                       AS migrated_on,
       count(*)                                                           AS migrated,
       count(*) FILTER (
         WHERE bs.last_seen > (now() AT TIME ZONE 'utc') - interval '2 days'
       )                                                                  AS still_alive,
       count(*) FILTER (
         WHERE bs.last_seen <= bs.instance_created_at + interval '2 hours'
       )                                                                  AS dark_since_move,
       sum(bs.total_users_count) FILTER (
         WHERE bs.last_seen <= bs.instance_created_at + interval '2 hours'
       )                                                                  AS keys_lost
FROM stats.brigades_stats bs
JOIN brigades.brigades b ON b.brigade_id = bs.brigade_id
                        AND b.instance_id IS NOT DISTINCT FROM bs.instance_id
WHERE b.main
  AND bs.update_time > (now() AT TIME ZONE 'utc') - interval '2 days'
  AND bs.instance_created_at > (now() AT TIME ZONE 'utc') - interval '60 days'
GROUP BY 1
ORDER BY 1 DESC;
