#!/bin/sh
# backup-all.sh -- backup-server.sh for every server that carries a brigade, one after another (daily timer).
#
# Servers = third octets of the 10.30.N.0/24 control networks with at least one brigade row (main or
# parked), so a new server is picked up by itself and a released one drops out. A server already backed
# up today is skipped (a failed one is still reported as failed), a hung one is cut after an hour. Run as vgadmin, next to backup-server.sh:
#   ./backup-all.sh              every server, newest 7 good backups kept per server (KEEP=7)
#   ./backup-all.sh 33 53        only these
# Servers with an active pair go first, so the live fleet is saved before hours of timeouts on dead hosts
# (23.11: 21 Hostkey servers off, ~600 dead pairs took 3-4 h). ~/backup-skip.txt (server numbers, any
# whitespace, # comments) leaves servers out entirely; their last good backups stay, nothing is pruned.
# One summary line per server on stdout (the journal under the timer), details in ~/tmp/backup-<srv>.log.
# Exit 1 if any server failed; nobody is alerted, read `systemctl status vg-backup-all` or the journal.
KEEP=${KEEP:-7}; export KEEP
cd "$(dirname "$0")" || exit 1
mkdir -p "${HOME}/tmp"
D=$(date -u +%Y%m%d)
servers=${*:-$(psql -d vgrealm -X -q -t -A -c "SELECT s FROM (SELECT split_part(host(p.control_ip), '.', 3)::int AS s, bool_or(p.is_active) AS act FROM pairs.pairs p WHERE p.control_ip <<= '10.30.0.0/16'::inet AND EXISTS (SELECT 1 FROM brigades.brigades b WHERE b.pair_id = p.pair_id) GROUP BY 1) t ORDER BY act DESC, s")}
if [ $# -eq 0 ] && [ -s "${HOME}/backup-skip.txt" ]; then
	skip=" $(sed 's/#.*//' "${HOME}/backup-skip.txt" | tr -s ' \t\n' ' ') "
	keep=""; for s in $servers; do case "$skip" in *" $s "*) echo "server ${s}: SKIPPED (backup-skip.txt)";; *) keep="${keep} ${s}";; esac; done
	servers=$keep
fi
[ -n "$servers" ] || { echo "no servers from the DB" >&2; exit 1; }
failed=""
for s in $servers; do
	b="${HOME}/backup-${s}-${D}"
	# a folder of today's failed run stays failed until removed by hand, so a rerun must not report it as fine
	if [ -e "$b/.backup-server" ] && [ ! -e "$b/.backup-server-ok" ]; then
		failed="${failed} ${s}"; echo "server ${s}: FAILED earlier today, ${b} is not good; move it aside to redo"; continue
	fi
	if [ -e "$b" ]; then echo "server ${s}: SKIP, ${b} exists"; continue; fi
	if timeout 3600 ./backup-server.sh "$s" >> "${HOME}/tmp/backup-${s}.log" 2>&1; then
		grep "Z server ${s}: " "${HOME}/tmp/backup-${s}.log" | tail -1
	else
		rc=$?; failed="${failed} ${s}"
		echo "server ${s}: FAILED (rc ${rc}, 124 = cut after 1 h), see ${HOME}/tmp/backup-${s}.log"
	fi
done
echo "$(date -u +%FT%TZ) done: $(echo $servers | wc -w) servers, failed:${failed:- none}; head node $(df -h "${HOME}" | awk 'NR==2{print $4" free, "$5" used"}')"
[ -z "$failed" ]
