#!/bin/sh
# backup-server.sh -- daily off-host copy of every brigade on one server (all its pairs).
#
# Incus snapshots would sit on the same disk as the containers (the `dir` pool makes full copies,
# and a dead disk takes them along), so they do not protect a single-disk host like 21 after the
# sdc removal. This does the only thing that does: it pulls, over ssh, what a brigade IS — the
# control's /home/<brigade> (brigade.json with every user secret, keydesk state, certificates) and
# the endpoint's slot configs (env files, wireguard, xray, outline) — into a dated folder on the head
# node. 401 brigades ≈ 205 MB (04.11), so once a day is cheap. Restore = recreate the pair, untar
# the homes on the control, replay keydesk → endpoint (/opt/vgkeydesk/replay -r), cert kick.
# The same contents the migration tooling snapshots, minus its keydesk lock: a brigade being edited
# at that second may be caught mid-write, which the next day's run heals.
# It also exports this server's DB rows (pairs, addresses, domains, brigades) into db/: the DB stays on
# the head node when a server goes, but the cleanup after a dismissal deletes those rows, and without
# them nothing says which home was which brigade on which address.
#
# Read-only on the servers and the DB. Run as vgadmin on the head node:
#   ./backup-server.sh 21            → ~/backup-21-<date>/ctl-<ip>.tgz + ep-<ip>.tgz per pair + db/*.csv
#   KEEP=7 ./backup-server.sh 21     also keep only the newest 7 good backups of this server (no KEEP: no pruning)
# Pruning runs only after a fully good run and only counts good backups, so a server that went dark
# keeps its last 7 good ones forever instead of having them pushed out by daily failures. It touches
# only folders this script made (marker .backup-server), never hand-made exports with a similar name.
# Exit 1 if any archive or export failed or is suspiciously small. Pairs come from the DB, so a server
# has to be registered (30-setup) before its brigades can be backed up.
S=${1:?usage: backup-server.sh <server third octet, e.g. 21>}
KEEP=${KEEP:-}
KEY=${KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
# ServerAlive cuts a session that connected and then stalled (seen on flapping sshd), else it waits for the 1 h cap
SSHO="-o IdentitiesOnly=yes -o IdentityFile=${KEY} -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4"
D=$(date -u +%Y%m%d); B="${HOME}/backup-${S}-${D}"
exec 9>"${HOME}/.backup-server-${S}.lock"
flock -n 9 || { echo "another backup of server ${S} is running" >&2; exit 1; }
[ -e "$B" ] && { echo "$B exists — not touching it; remove it by hand to redo today" >&2; exit 1; }
mkdir -p "$B/db" && chmod 700 "$B" && touch "$B/.backup-server"
bad=0
# tar rc 1 = a file changed while being read (a live keydesk writes all the time): the archive is complete,
# the file is in it as it was a moment earlier. Anything else (ssh 255 = unreachable, tar 2) is a failure.
chk() {
	f="$B/$2-$3.tgz"
	[ "$1" = 0 ] && return
	if [ "$1" = 1 ] && gzip -t "$f" 2>/dev/null; then echo "WARN $2 $3: tar rc 1 (a file changed while read), archive intact"; return; fi
	echo "FAILED $2 $3 (rc $1)"; bad=1
}
# only pairs that carry a brigade (main or parked): an empty control has nothing in /home, and tar
# refuses an empty archive, which would read as a failure every day on a half-filled server
for c in $(psql -d vgrealm -X -q -t -A -c "SELECT host(p.control_ip) FROM pairs.pairs p WHERE p.control_ip <<= '10.30.${S}.0/24'::inet AND EXISTS (SELECT 1 FROM brigades.brigades b WHERE b.pair_id = p.pair_id) ORDER BY p.control_ip"); do
	e=$(echo "$c" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')
	ssh -n ${SSHO} "ubuntu@$c" 'cd /home && sudo tar -czf - $(ls -d [A-Z2-7]* 2>/dev/null)' > "$B/ctl-$c.tgz" 2>/dev/null
	chk $? ctl "$c"
	# only the paths that exist: a slot without a certificate yet has no /etc/dehydrated/certs, and tar
	# exits 2 on a missing path although it packed everything else
	ssh -n ${SSHO} "ubuntu@$e" 'sudo sh -c '\''tar -czf - $(ls -d /etc/wg-quick-ns.env.wg* /opt/xray-wg* /opt/outline-ss-wg* /etc/wireguard /etc/nginx.wg*.sni_list /etc/dehydrated/certs 2>/dev/null)'\'' 2>/dev/null' > "$B/ep-$e.tgz" 2>/dev/null
	chk $? ep "$e"
done
# the DB rows of this server, all pairs (also empty ones), as CSV with a header
dbx() {
	psql -d vgrealm -X -q -v ON_ERROR_STOP=1 -c "\\copy ($2) TO '$B/db/$1.csv' CSV HEADER" > /dev/null 2> "$B/db/$1.err" &&
		rm -f "$B/db/$1.err" || { echo "FAILED db $1: $(head -1 "$B/db/$1.err")"; bad=1; }
}
P="SELECT pair_id FROM pairs.pairs WHERE control_ip <<= '10.30.${S}.0/24'::inet"
dbx pairs "SELECT * FROM pairs.pairs WHERE pair_id IN ($P) ORDER BY control_ip"
dbx endpoints "SELECT * FROM pairs.pairs_endpoints_ipv4 WHERE pair_id IN ($P) ORDER BY endpoint_ipv4"
dbx domains "SELECT d.* FROM brigades.domains_endpoints_ipv4 d JOIN pairs.pairs_endpoints_ipv4 e ON e.endpoint_ipv4 = d.endpoint_ipv4 WHERE e.pair_id IN ($P) ORDER BY d.endpoint_ipv4"
dbx brigades "SELECT * FROM brigades.brigades WHERE pair_id IN ($P) ORDER BY endpoint_ipv4"
n=$(ls "$B" | grep -c 'tgz$'); size=$(du -sh "$B" | cut -f1)
small=$(find "$B" -name '*.tgz' -size -1k | wc -l)
# every brigade row should have its home (/home/<base32 of the brigade_id>) in the archive of its own pair's control;
# extra homes are leftovers of deleted brigades and harmless, a row without a home is a brigade whose data is not in
# this backup. Matched per control: one brigade has a row per copy (main + parked, often on two pairs of one server)
for f in "$B"/ctl-*.tgz; do
	c=${f##*/ctl-}; c=${c%.tgz}
	[ -s "$f" ] && tar -tzf "$f" 2>/dev/null | cut -d/ -f1 | sort -u | sed "s/^/$c /"
done > "$B/db/homes-found.txt"
psql -d vgrealm -X -q -t -A -F' ' -c "SELECT b.brigade_id, CASE WHEN b.main THEN 'main' ELSE 'parked' END, host(b.endpoint_ipv4), host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.pair_id IN ($P)" |
	while read -r id kind ip ctl; do echo "$(echo "$id" | tr -d '-' | xxd -r -p | base32 | tr -d '=') $kind $ip $ctl $id"; done | sort > "$B/db/homes-expected.txt"
awk 'NR == FNR {h[$1 " " $2] = 1; next} !(($4 " " $1) in h)' "$B/db/homes-found.txt" "$B/db/homes-expected.txt" > "$B/db/homes-missing.txt"
rows=$(grep -c . "$B/db/homes-expected.txt"); homes=$(cut -d' ' -f2 "$B/db/homes-found.txt" | sort -u | grep -c .)
nohome=$(grep -c . "$B/db/homes-missing.txt"); nohome_main=$(grep -c ' main ' "$B/db/homes-missing.txt")
echo "$(date -u +%FT%TZ) server ${S}: ${n} archives, ${size}, ${small} small (<1k), ${homes} homes / ${rows} brigade rows, without a home: ${nohome} (main ${nohome_main}) -> ${B}"
[ "$nohome" -gt 0 ] && sed 's/^/  NO_HOME /' "$B/db/homes-missing.txt"
[ "$small" -gt 0 ] && { find "$B" -name '*.tgz' -size -1k | sed 's/^/  SMALL /'; bad=1; }
[ "$bad" = 0 ] && touch "$B/.backup-server-ok"
# prune, only when asked and only after a good run: keep the newest KEEP good backups of this server,
# drop everything (good or failed) older than the oldest kept one
if [ -n "${KEEP}" ] && [ "$bad" = 0 ]; then
	k=0
	for d in $(ls -d "${HOME}/backup-${S}-"[0-9]* 2>/dev/null | sort -r); do
		[ -e "$d/.backup-server" ] || continue
		if [ "$k" -lt "${KEEP}" ]; then [ -e "$d/.backup-server-ok" ] && k=$((k + 1)); continue; fi
		echo "prune $d"; rm -rf "$d"
	done
fi
exit "$bad"
