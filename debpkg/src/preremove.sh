#!/bin/sh

remove() {
        printf "Pre Remove of a normal remove\n"

        printf "Stop the service unit\n"
        systemctl stop --force vg-dc-vgsocket.service ||:
        systemctl stop --force vg-dc-vgsbrigades.service ||:
        systemctl stop --force vg-dc-stats.timer ||:
        systemctl stop --force vg-dc-stats.service ||:
        systemctl stop --force vg-dc-gfsn.service ||:
        systemctl stop --force vg-dc-snaps.timer ||:
        systemctl stop --force vg-dc-snaps.service ||:
        systemctl stop --force vg-dc-replication.timer ||:
        systemctl stop --force vg-dc-replication.service ||:
        systemctl stop --force vg-dc-migr-rotate.timer ||:
        systemctl stop --force vg-dc-migr-rotate.service ||:

}

upgrade() {
    printf "\033[32m Pre Remove of an upgrade\033[0m\n"
}

echo "$@"

action="$1"

case "$action" in
  "0" | "remove")
    remove
    ;;
  "1" | "upgrade")
    upgrade
    ;;
  "failed-upgrade")
    upgrade
    ;;
  *)
    printf "\033[32m Alpine\033[0m"
    remove
    ;;
esac
