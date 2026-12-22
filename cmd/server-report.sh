#!/bin/sh
# server-report.sh -- one line per server: provider, pairs, slots (taken by main brigades, parked copies,
# free, orphaned, reserved), keys, MAU, and how many Mbit/s its endpoints move right now.
#
# MAU = sum(active_users_count) of main brigades (30-day rolling, as fleet-status.sql). A blocked server
# keeps MAU for up to 30 days after its users stop getting through, so read MAU next to seen_7d (mains
# whose last_seen is under 7 days) and next to the throughput. Throughput is slot-throughput.sh on every
# endpoint that carries a main brigade, all endpoints of one server in the same window, servers one after
# another; tx of the slots' external interfaces is what the users download (plus what the slot uploads
# for them), so kbit/s per MAU compares servers of different size: a throttled server sits far below a
# healthy one with the same users.
#
# Read-only (one query, byte counters). The stats schema is readable by vgmigr, not by vgadmin, and the
# ssh key is vgadmin's, so the two halves run under two users on the head node:
#   vgmigr:  OUT=/tmp/server-report-db sh server-report.sh -db    database part only, no ssh (seconds)
#   vgadmin: DBTSV=/tmp/server-report-db/db.tsv ./server-report.sh   + throughput, inside screen (~45 s per server)
#   ./server-report.sh 66 69 4         only these servers (third octet of the control network)
#   SEC=60 ./server-report.sh          longer sampling window (default 30 s)
# Needs slot-throughput.sh next to it (or TP=/path/slot-throughput.sh). One ssh per endpoint, at most
# one server (<= 32 endpoints) at a time.

SEC=${SEC:-30}
TP=${TP:-"$(dirname "$0")/slot-throughput.sh"}
DBNAME=${DBNAME:-vgrealm}
DBTSV=${DBTSV:-}
DBONLY=
[ "$1" = "-db" ] && { DBONLY=1; shift; }
OUT=${OUT:-"${HOME}/server-report-$(date -u +%Y%m%d-%H%M)"}
[ -n "${DBONLY}" ] || [ -f "${TP}" ] || { echo "slot-throughput.sh not found at ${TP}; set TP=" >&2; exit 2; }
mkdir -p "${OUT}" && chmod 700 "${OUT}" || exit 2

if [ -n "${DBTSV}" ]; then
	[ -s "${DBTSV}" ] || { echo "${DBTSV} is empty or missing" >&2; exit 1; }
	cp "${DBTSV}" "${OUT}/db.tsv" || exit 1
else
psql -d "${DBNAME}" -X -q -t -A -F'	' -v ON_ERROR_STOP=1 > "${OUT}/db.tsv" <<'SQL' || { echo "db query failed" >&2; exit 1; }
WITH lab(srv, provider) AS (VALUES
	('10.30.2.0/24'::cidr, 'privatelayer incus'), ('10.30.3.0/24', 'privatelayer incus'), ('10.30.4.0/24', 'dexdc incus VIP'),
	('10.30.14.0/24', 'hostkey-nl-1'), ('10.30.17.0/24', 'tulyev-es-1'), ('10.30.18.0/24', 'hostkey-fi-3'),
	('10.30.20.0/24', 'hostkey-nl-3'), ('10.30.21.0/24', 'tulyev-es-2'), ('10.30.22.0/24', 'hostkey-nl-4'),
	('10.30.24.0/24', 'hostkey-nl-6'), ('10.30.26.0/24', 'hostkey-nl-8'), ('10.30.27.0/24', 'hostkey-nl-9'),
	('10.30.29.0/24', 'hostkey-fi-5'), ('10.30.30.0/24', 'hostkey-fi-6'), ('10.30.32.0/24', 'hostkey-nl-12'),
	('10.30.33.0/24', 'hostkey-fi-7 oldVIP'), ('10.30.34.0/24', 'hostkey-fi-8'), ('10.30.37.0/24', 'hostkey-fi-9'),
	('10.30.38.0/24', 'hostkey-fi-10'), ('10.30.51.0/24', 'hostkey-fi-11'), ('10.30.52.0/24', 'hostkey-fi-12'),
	('10.30.53.0/24', 'hostkey-nl-13 oldVIP'), ('10.30.54.0/24', 'hostkey-nl-14'), ('10.30.55.0/24', 'hostkey-nl-15 incus'),
	('10.30.59.0/24', 'hostkey-nl-16'), ('10.30.60.0/24', 'hostkey-nl-17'), ('10.30.64.0/24', 'skygroup-at-1'),
	('10.30.65.0/24', 'skygroup-lt-1'), ('10.30.66.0/24', 'colocenter-nl-1'), ('10.30.67.0/24', 'colocenter-nl-2'),
	('10.30.68.0/24', 'privatelayer-ch-1'), ('10.30.69.0/24', 'colocenter-nl-3 VIP'), ('10.30.70.0/24', 'colocenter-nl-4')
), pr AS (
	SELECT pair_id, is_active, network(set_masklen(control_ip, 24)) AS srv FROM pairs.pairs
), ad AS (
	SELECT pr.srv, count(DISTINCT pr.pair_id) AS pairs, count(DISTINCT pr.pair_id) FILTER (WHERE pr.is_active) AS pairs_on,
	       count(*) AS slots,
	       count(*) FILTER (WHERE EXISTS (SELECT 1 FROM pairs.shared_seats ss WHERE ss.identity_ipv4 = pe.endpoint_ipv4)) AS v_seats,
	       count(*) FILTER (WHERE EXISTS (SELECT 1 FROM brigades.orphaned_endpoints_ipv4 o WHERE o.endpoint_ipv4 = pe.endpoint_ipv4)) AS orphaned,
	       count(*) FILTER (WHERE EXISTS (SELECT 1 FROM brigades.reserved_endpoints_ipv4 r WHERE r.endpoint_ipv4 = pe.endpoint_ipv4)) AS reserved,
	       count(*) FILTER (WHERE NOT pe.enabled) AS disabled
	FROM pr JOIN pairs.pairs_endpoints_ipv4 pe ON pe.pair_id = pr.pair_id
	GROUP BY 1
), fr AS (
	SELECT pr.srv, count(*) FILTER (WHERE pr.is_active) AS free_open, count(*) FILTER (WHERE NOT pr.is_active) AS free_closed
	FROM brigades.slots sl JOIN pr ON pr.pair_id = sl.pair_id GROUP BY 1
), br AS (
	SELECT pr.srv, count(*) FILTER (WHERE b.main) AS mains, count(*) FILTER (WHERE NOT b.main) AS parked,
	       count(*) FILTER (WHERE b.main AND bs.last_seen > (now() AT TIME ZONE 'utc') - interval '7 days') AS seen_7d,
	       count(*) FILTER (WHERE b.main AND coalesce(bs.active_users_count, 0) >= 5) AS mains_5plus,
	       coalesce(sum(bs.total_users_count) FILTER (WHERE b.main), 0) AS keys,
	       coalesce(sum(bs.active_users_count) FILTER (WHERE b.main), 0) AS mau
	FROM brigades.brigades b JOIN pr ON pr.pair_id = b.pair_id
	LEFT JOIN stats.brigades_stats bs ON bs.brigade_id = b.brigade_id AND bs.instance_id IS NOT DISTINCT FROM b.instance_id
	GROUP BY 1
)
SELECT split_part(host(ad.srv), '.', 3), coalesce(lab.provider, '?'), ad.pairs, ad.pairs_on, ad.slots, ad.v_seats,
       coalesce(br.mains, 0), coalesce(br.parked, 0), coalesce(fr.free_open, 0), coalesce(fr.free_closed, 0),
       ad.orphaned, ad.reserved, ad.disabled,
       round(100.0 * (coalesce(br.mains, 0) + coalesce(br.parked, 0)) / nullif(ad.slots, 0)),
       coalesce(br.seen_7d, 0), coalesce(br.mains_5plus, 0), coalesce(br.keys, 0), coalesce(br.mau, 0)
FROM ad LEFT JOIN br ON br.srv = ad.srv LEFT JOIN fr ON fr.srv = ad.srv LEFT JOIN lab ON lab.srv = ad.srv
ORDER BY ad.srv;
SQL
# counts only, no secrets: readable, so the vgadmin half can take it
[ -n "${DBONLY}" ] && chmod 755 "${OUT}" && chmod 644 "${OUT}/db.tsv"
fi

# --- throughput: every endpoint (control + 1) that carries a main brigade, one server at a time ---
: > "${OUT}/tp.tsv"
if [ -z "${DBONLY}" ]; then
	SRVS="$*"
	[ -n "${SRVS}" ] || SRVS=$(awk -F'\t' '$7 > 0 { print $1 }' "${OUT}/db.tsv")
	for s in ${SRVS}; do
		eps=$(psql -d "${DBNAME}" -X -q -t -A -c "SELECT DISTINCT host(p.control_ip + 1) FROM pairs.pairs p
			WHERE p.control_ip <<= '10.30.${s}.0/24'::inet AND EXISTS (SELECT 1 FROM brigades.brigades b WHERE b.pair_id = p.pair_id AND b.main)
			ORDER BY 1")
		[ -n "${eps}" ] || continue
		echo "$(date -u +%H:%M:%S) server ${s}: $(echo ${eps} | wc -w) endpoints, ${SEC} s"
		sh "${TP}" -s "${SEC}" ${eps} > "${OUT}/tp-${s}.txt" 2>&1
		awk -v s="${s}" -v n="$(echo ${eps} | wc -w)" '
			/^TOTAL / { ok++; sl += $4; rx += $6; tx += $8 }
			END { printf "%s\t%d\t%d\t%d\t%.1f\t%.1f\n", s, n, ok, sl, rx, tx }' "${OUT}/tp-${s}.txt" >> "${OUT}/tp.tsv"
	done
fi

# --- one table ---
awk -F'\t' '
FILENAME == ARGV[1] { ep[$1] = $2; ok[$1] = $3; rx[$1] = $5; tx[$1] = $6; next }
FNR == 1 { printf "%-4s %-20s %5s %6s %5s %6s %5s %5s %6s %5s %5s %4s %7s %6s %6s %7s %6s %7s %7s %8s\n",
	"srv", "provider", "pairs", "active", "slots", "taken%", "mains", "parkd", "free_o", "frcls", "orph", "resv",
	"seen7d", "5plus", "keys", "MAU", "ep_ok", "rx_Mb/s", "tx_Mb/s", "kb/s/MAU" }
{ m = $18; t = ($1 in tx) ? tx[$1] : ""; per = (t != "" && m > 0) ? sprintf("%.1f", t * 1000 / m) : "-"
  printf "%-4s %-20s %5s %6s %5s %5s%% %5s %5s %6s %5s %5s %4s %7s %6s %6s %7s %6s %7s %7s %8s\n",
	$1, substr($2, 1, 20), $3, $4, $5, ($14 == "" ? "-" : $14), $7, $8, $9, $10, $11, $12, $15, $16, $17, $18,
	(($1 in ep) ? ok[$1] "/" ep[$1] : "-"), (($1 in rx) ? rx[$1] : "-"), (t == "" ? "-" : t), per
  P += $3; A += $4; S += $5; M += $7; K += $8; FO += $9; FC += $10; O += $11; R += $12; S7 += $15; F5 += $16; KY += $17; MU += $18
  if ($1 in tx) { RX += rx[$1]; TX += tx[$1] } }
END { printf "%-4s %-20s %5s %6s %5s %6s %5s %5s %6s %5s %5s %4s %7s %6s %6s %7s %6s %7.1f %7.1f %8s\n",
	"ALL", "", P, A, S, "", M, K, FO, FC, O, R, S7, F5, KY, MU, "", RX, TX, "" }
' "${OUT}/tp.tsv" "${OUT}/db.tsv" | tee "${OUT}/report.txt"
echo "-> ${OUT}/report.txt (raw: db.tsv, tp.tsv, tp-<server>.txt)"
