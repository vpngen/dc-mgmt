#!/bin/sh
# backup-db.sh -- daily pg_dump of the realm DB (pairs, addresses, domains, brigades, reservations, stats),
# newest KEEP kept.
#
# The DB lives on the head node, not on the servers, so losing a server loses no rows by itself. What
# loses them is the cleanup afterwards (release, delbrigade, getwasted) or a bad hand-written UPDATE, and a
# brigade backup cannot be restored without its rows. ~9 MB per dump (07.11). Same disk as the DB: this
# protects against our own mistakes, not against losing the head node.
# Run as postgres on the head node:
#   sudo -u postgres ./backup-db.sh                    -> /var/backups/vg-db-daily/vgrealm-<date>.dump
#   DBS="vgrealm vgstats" KEEP=7 DIR=... ./backup-db.sh
# Check a dump: pg_restore -l <file> | head. Exit 1 if any dump failed.
DBS=${DBS:-vgrealm}; KEEP=${KEEP:-7}; DIR=${DIR:-/var/backups/vg-db-daily}
D=$(date -u +%Y%m%d)
mkdir -p "$DIR" && chmod 700 "$DIR" || exit 1
bad=0
for db in $DBS; do
	f="$DIR/$db-$D.dump"
	[ -e "$f" ] && { echo "$f exists - skipped"; continue; }
	if pg_dump -Fc -f "$f.part" "$db" && pg_restore -l "$f.part" > /dev/null && mv "$f.part" "$f"; then
		echo "$(date -u +%FT%TZ) $db: $(du -h "$f" | cut -f1) -> $f"
		ls "$DIR/$db"-[0-9]*.dump | sort -r | tail -n +$((KEEP + 1)) | while read -r old; do echo "prune $old"; rm -f "$old"; done
	else
		echo "FAILED $db"; rm -f "$f.part"; bad=1
	fi
done
exit "$bad"
