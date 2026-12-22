#!/bin/sh
#
# blocking-today.sh -- how many main brigades are blocked_ru / partial right now, per server, and the last
# days from the daily ingest. Read-only: one GET to our monitor's status API (the same call the 14:00 ingest
# makes), a temp table in psql, nothing written.
#
# The daily rows (stats.endpoint_reachability) appear only after the 14:00 UTC ingest; before that "today"
# exists only in the live snapshot, which is what the first part prints.
#
# Run as root on the head node:  sh blocking-today.sh [days of history, default 7]
# Verdicts are about the brigade's OWN address: a brigade behind the RU entry (69 since 10.12) is reached by
# its users through the entry, so its own address being blocked no longer cuts them off.

set -e

CONFDIR=${CONFDIR:-"/etc/vg-dc-stats"}
if [ -r "${CONFDIR}/endpoints-feed.env" ]; then
	. "${CONFDIR}/endpoints-feed.env"
fi
set -u
DAYS=${1:-7}
STATUS_URL=${STATUS_URL:-"${API_URL}/status?select=problems&nodes=1"}
PSQL=${PSQL:-"sudo -u vgstats psql -d vgrealm"}
[ -n "${API_TOKEN:-}" ] || { echo "[-] API_TOKEN not set (${CONFDIR}/endpoints-feed.env)" >&2; exit 1; }

W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT INT TERM
curl -sS -f -m 60 -H "Authorization: Bearer ${API_TOKEN}" "${STATUS_URL}" > "${W}/s.json"
echo "[i] monitor snapshot $(jq -r '.generated_at' < "${W}/s.json"), median probe age $(jq -r '[.addresses[].reach.nodes[]? | select(.age_seconds != null) | .age_seconds] | sort | if length == 0 then "?" else (.[length/2 | floor] / 3600 | floor | tostring) + "h" end' < "${W}/s.json")"
echo "[i] monitor counts: $(jq -r '.counts | to_entries | map("\(.key)=\(.value)") | join(" ")' < "${W}/s.json")"
jq -r '.addresses[] | [.ip, .verdict] | @csv' < "${W}/s.json" > "${W}/live.csv"
chmod 644 "${W}/live.csv"; chmod 755 "${W}"

${PSQL} -q -v ON_ERROR_STOP=1 -v days="${DAYS}" <<EOSQL
\pset footer off
CREATE TEMP TABLE live (ip inet PRIMARY KEY, verdict text);
\copy live FROM '${W}/live.csv' WITH (FORMAT csv)
CREATE TEMP TABLE m AS
SELECT b.brigade_id, b.endpoint_ipv4 AS ip, split_part(host(p.control_ip), '.', 3)::int AS srv,
       coalesce(st.active_users_count, 0) AS au
FROM brigades.brigades b
JOIN pairs.pairs p ON p.pair_id = b.pair_id
LEFT JOIN stats.brigades_stats st ON st.brigade_id = b.brigade_id AND st.instance_id = b.instance_id
WHERE b.main;

\echo '=== NOW (live snapshot), main brigades by verdict of their own address'
SELECT coalesce(l.verdict, 'ok') AS verdict, count(*) AS brigades, count(DISTINCT m.ip) AS addresses,
       sum(m.au) AS active_users
FROM m LEFT JOIN live l ON l.ip = m.ip
GROUP BY 1 ORDER BY 2 DESC;

\echo '=== NOW per server (10.30.N), main brigades'
SELECT m.srv AS server, count(*) AS mains,
       count(*) FILTER (WHERE l.verdict = 'blocked_ru') AS blocked_ru,
       count(*) FILTER (WHERE l.verdict = 'partial') AS partial,
       count(*) FILTER (WHERE l.verdict NOT IN ('blocked_ru', 'partial')) AS other_bad,
       round(100.0 * count(*) FILTER (WHERE l.verdict IN ('blocked_ru', 'partial')) / count(*)) AS bad_pct,
       coalesce(sum(m.au) FILTER (WHERE l.verdict IN ('blocked_ru', 'partial')), 0) AS users_on_bad
FROM m LEFT JOIN live l ON l.ip = m.ip
GROUP BY 1 ORDER BY 1;

\echo '=== DAILY (ingest rows, addresses of TODAY''s mains): fleet and servers 69 / 67 / 5'
WITH a AS (SELECT DISTINCT ip, srv FROM m)
SELECT r.observed_on AS day,
       count(*) FILTER (WHERE r.verdict = 'blocked_ru') AS blk_all,
       count(*) FILTER (WHERE r.verdict = 'partial') AS prt_all,
       count(*) FILTER (WHERE a.srv = 69 AND r.verdict = 'blocked_ru') AS blk_69,
       count(*) FILTER (WHERE a.srv = 69 AND r.verdict = 'partial') AS prt_69,
       count(*) FILTER (WHERE a.srv = 69) AS all_69,
       count(*) FILTER (WHERE a.srv = 67 AND r.verdict = 'blocked_ru') AS blk_67,
       count(*) FILTER (WHERE a.srv = 67 AND r.verdict = 'partial') AS prt_67,
       count(*) FILTER (WHERE a.srv = 5 AND r.verdict = 'blocked_ru') AS blk_5,
       count(*) FILTER (WHERE a.srv = 5 AND r.verdict = 'partial') AS prt_5
FROM stats.endpoint_reachability r
JOIN a ON a.ip = r.endpoint_ipv4
WHERE r.observed_on > (now() AT TIME ZONE 'UTC')::date - (:'days')::int
GROUP BY 1 ORDER BY 1;
EOSQL
