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


Sep 29 07:25:13 vg-hz-head-baremetal migr-rotate.sh[1419108]: -> info.neartrever.cyou  (91 users, on 166.88.180.23, free 1036)
Sep 29 07:26:12 vg-hz-head-baremetal migr-rotate.sh[1419460]:    moved -> 5.253.237.214
Sep 29 07:26:12 vg-hz-head-baremetal migr-rotate.sh[1419466]: -> webdisk.basedpello.cc  (91 users, on 87.239.249.178, free 1036)
Sep 29 07:26:23 vg-hz-head-baremetal migr-rotate.sh[1419585]:    refused: monitor says the address is not blocked right now
Sep 29 07:26:23 vg-hz-head-baremetal migr-rotate.sh[1419591]: -> start.molarenkar.observer  (91 users, on 107.181.151.83, free 1036)
Sep 29 07:26:33 vg-hz-head-baremetal migr-rotate.sh[1419715]:    refused: monitor says the address is not blocked right now
Sep 29 07:26:33 vg-hz-head-baremetal migr-rotate.sh[1419721]: -> webmail.jumpymarei.link  (88 users, on 193.124.17.205, free 1036)
Sep 29 07:27:35 vg-hz-head-baremetal migr-rotate.sh[1420080]:    moved -> 5.253.237.230
Sep 29 07:27:35 vg-hz-head-baremetal migr-rotate.sh[1420086]: -> webmail.dirtyyouss.cfd  (87 users, on 46.249.109.28, free 1036)
Sep 29 07:28:37 vg-hz-head-baremetal migr-rotate.sh[1420523]:    moved -> 5.253.237.7
Sep 29 07:28:37 vg-hz-head-baremetal migr-rotate.sh[1420529]: -> forum.punyowe.top  (84 users, on 87.239.252.151, free 1036)
Sep 29 07:29:34 vg-hz-head-baremetal migr-rotate.sh[1420868]:    moved -> 5.253.237.23
Sep 29 07:29:35 vg-hz-head-baremetal migr-rotate.sh[1420874]: -> mail.loftyhyseni.top  (83 users, on 194.58.155.112, free 1036)
Sep 29 07:30:33 vg-hz-head-baremetal migr-rotate.sh[1421371]:    moved -> 5.253.237.39
Sep 29 07:30:33 vg-hz-head-baremetal migr-rotate.sh[1421377]: -> lists.scantbimbo.monster  (83 users, on 193.124.17.90, free 1036)
Sep 29 07:31:21 vg-hz-head-baremetal migr-rotate.sh[1421720]:    moved -> 5.253.237.87
Sep 29 07:31:21 vg-hz-head-baremetal migr-rotate.sh[1421726]: -> test.vapidcorni.pictures  (80 users, on 62.76.237.229, free 1036)
Sep 29 07:32:13 vg-hz-head-baremetal migr-rotate.sh[1422075]:    moved -> 5.253.237.119
Sep 29 07:32:13 vg-hz-head-baremetal migr-rotate.sh[1422081]: -> search.weepyvadims.cfd  (80 users, on 194.87.255.91, free 1036)
Sep 29 07:33:10 vg-hz-head-baremetal migr-rotate.sh[1422430]:    moved -> 5.253.237.135
Sep 29 07:33:11 vg-hz-head-baremetal migr-rotate.sh[1422436]: -> server.bowedpinkie.monster  (80 users, on 172.252.162.244, free 1036)
Sep 29 07:34:14 vg-hz-head-baremetal migr-rotate.sh[1422801]:    moved -> 5.253.237.151
Sep 29 07:34:15 vg-hz-head-baremetal migr-rotate.sh[1422808]: -> demo.proudnasra.icu  (79 users, on 45.39.107.185, free 1036)
Sep 29 07:35:16 vg-hz-head-baremetal migr-rotate.sh[1423383]:    moved -> 5.253.237.167
Sep 29 07:35:16 vg-hz-head-baremetal migr-rotate.sh[1423389]: -> mx2.snugsuny.xyz  (78 users, on 166.1.157.11, free 1034)
Sep 29 07:36:12 vg-hz-head-baremetal migr-rotate.sh[1423738]:    moved -> 5.253.237.183
Sep 29 07:36:12 vg-hz-head-baremetal migr-rotate.sh[1423744]: -> dev.mothyleela.cfd  (76 users, on 194.58.154.227, free 1034)
Sep 29 07:37:11 vg-hz-head-baremetal migr-rotate.sh[1424084]:    moved -> 5.253.237.199
Sep 29 07:37:11 vg-hz-head-baremetal migr-rotate.sh[1424090]: -> mail.sixthvela.monster  (76 users, on 193.124.17.21, free 1034)
Sep 29 07:38:11 vg-hz-head-baremetal migr-rotate.sh[1424451]:    moved -> 5.253.237.215
Sep 29 07:38:11 vg-hz-head-baremetal migr-rotate.sh[1424457]: -> pop3.fumedhus.icu  (75 users, on 62.76.237.26, free 1034)
Sep 29 07:39:19 vg-hz-head-baremetal migr-rotate.sh[1424815]:    moved -> 5.253.237.231
Sep 29 07:39:19 vg-hz-head-baremetal migr-rotate.sh[1424821]: -> demo.direbirhat.xyz  (75 users, on 107.181.151.124, free 1034)
Sep 29 07:39:30 vg-hz-head-baremetal migr-rotate.sh[1424944]:    refused: monitor says the address is not blocked right now
Sep 29 07:39:30 vg-hz-head-baremetal migr-rotate.sh[1424950]: -> api.lankyakup.cfd  (75 users, on 193.124.17.20, free 1034)
Sep 29 07:39:40 vg-hz-head-baremetal migr-rotate.sh[1425067]:    refused: monitor says the address is not blocked right now
Sep 29 07:39:40 vg-hz-head-baremetal migr-rotate.sh[1425073]: -> server.lefturania.org  (75 users, on 104.239.12.158, free 1034)
Sep 29 07:40:39 vg-hz-head-baremetal migr-rotate.sh[1425516]:    moved -> 5.253.237.55
Sep 29 07:40:39 vg-hz-head-baremetal migr-rotate.sh[1425522]: -> dns1.woodyxander.pictures  (74 users, on 104.253.216.232, free 1034)
Sep 29 07:41:43 vg-hz-head-baremetal migr-rotate.sh[1425874]:    moved -> 5.253.237.71
Sep 29 07:41:43 vg-hz-head-baremetal migr-rotate.sh[1425880]: -> mobile.bushramush.one  (73 users, on 194.58.155.84, free 1034)
Sep 29 07:42:41 vg-hz-head-baremetal migr-rotate.sh[1426240]:    moved -> 5.253.237.103
Sep 29 07:42:41 vg-hz-head-baremetal migr-rotate.sh[1426246]: -> live.civicodd.icu  (72 users, on 104.253.216.102, free 1034)
Sep 29 07:43:41 vg-hz-head-baremetal migr-rotate.sh[1426590]:    moved -> 5.253.237.8
Sep 29 07:43:41 vg-hz-head-baremetal migr-rotate.sh[1426592]: ------------------------------------------------------------
Sep 29 07:43:41 vg-hz-head-baremetal migr-rotate.sh[1426598]: summary: moved 36, moved-unverified 0, still-blocked 0, refused 4, failed 0; stopped: finished
Sep 29 07:43:41 vg-hz-head-baremetal migr-rotate.sh[1426600]: free non-VIP slots on active pairs now: 1034
Sep 29 07:43:41 vg-hz-head-baremetal migr-rotate.sh[1426602]: journal: /home/vgmigr/migr-logs/blocked-migr-journal.tsv
Sep 29 07:43:41 vg-hz-head-baremetal migr-rotate.sh[1426604]: report:  /home/vgmigr/migr-logs/rotate-20260929-063541.report