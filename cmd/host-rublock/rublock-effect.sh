# rublock-effect.sh -- does the RU-services block (vg-rublock) lower how often our addresses get blocked?
# Read-only. For every live server and week: address-days that were ok/partial the day before ("at risk"),
# how many of those turned blocked_ru the next day ("new blocks"), and the daily block rate in %.
# Compare a server's weeks before and after its block went on, and servers with the block against servers without.
#
# Block on (UTC dates): 5 = 2026-12-02; 7 (server07) = 12-10; 67, 69 = 12-11; 3, 21, 66, 68, 70 = 12-15;
# 6 (Swify) = on since it was built (early 12.); 4 = off (Yandex resolver in the list).
# Source: stats.endpoint_reachability (one verdict per address and day from the RU monitor). Address -> server by the
# pair it belongs to now. Only days that follow a monitored day count (gaps are skipped).
#
# Run as root on the head node:  sh rublock-effect.sh [from date, default 2026-11-15]
# Network: none (local DB only).
set -u
FROM=${1:-2026-11-15}
sudo -u vgmigr psql -d vgrealm -X -v from="$FROM" <<'SQL'
WITH a AS (
  SELECT DISTINCT b.endpoint_ipv4, split_part(host(p.control_ip), '.', 3)::int AS srv
  FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id
  UNION
  SELECT DISTINCT s.endpoint_ipv4, split_part(host(s.control_ip), '.', 3)::int
  FROM brigades.slots s),
d AS (
  SELECT e.endpoint_ipv4, e.observed_on, e.verdict,
         lag(e.verdict) OVER w AS prev, lag(e.observed_on) OVER w AS prev_on
  FROM stats.endpoint_reachability e
  WHERE e.observed_on >= (:'from')::date
  WINDOW w AS (PARTITION BY e.endpoint_ipv4 ORDER BY e.observed_on))
SELECT a.srv,
       CASE WHEN a.srv IN (3, 5, 6, 7, 21, 66, 67, 68, 69, 70) THEN 'on' ELSE 'off' END AS block_now,
       date_trunc('week', d.observed_on)::date AS week,
       count(*) FILTER (WHERE d.prev IN ('ok', 'partial')) AS at_risk,
       count(*) FILTER (WHERE d.prev IN ('ok', 'partial') AND d.verdict = 'blocked_ru') AS new_blocks,
       round(100.0 * count(*) FILTER (WHERE d.prev IN ('ok', 'partial') AND d.verdict = 'blocked_ru')
             / nullif(count(*) FILTER (WHERE d.prev IN ('ok', 'partial')), 0), 2) AS pct_per_day
FROM d JOIN a ON a.endpoint_ipv4 = d.endpoint_ipv4
WHERE d.prev_on = d.observed_on - 1 AND a.srv IN (3, 4, 5, 6, 7, 21, 66, 67, 68, 69, 70)
GROUP BY 1, 2, 3 ORDER BY 1, 3;
SQL
