#!/bin/sh
# entry-sync.sh -- hourly guard of the RU entry: catch brigades behind the entry whose data changed under the snapshot
# the entry works from, and keep the demuxer's key file fresh. Run by entry-sync.timer on the head node (root).
#
#   1. entry-verify.sh: every pm: rule still matches the relay DNS line, the brigade's main address (vgrealm) and its
#      slot's SS port - a MOVED / PORT / DNS line means the node's rule is stale: fix it by hand (Kostya's node: a
#      changes/ record + gen-relay-apply2.sh), this script never touches the node.
#   2. demux-keys.sh reads every brigade's REALITY key from its slot and pipes it straight to the demuxer host
#      (brigades.conf.sync, never stored here); there it is compared with the live brigades.conf by name: a changed
#      key or target = the slot was rebuilt or the brigade moved (reported); shortId changes alone are routine.
#   3. mode sync: when the new file is complete (one line per list entry, keys 43 chars, no duplicate names) and differs,
#      it replaces brigades.conf (backup .bak-sync-<time>, last 48 kept) and the demuxer reloads without a restart; a
#      failed reload puts the backup back on disk at once (the demuxer keeps the old keys in memory).
#
# Run as root on the head node:  sh entry-sync.sh [check|sync]      (check = report only, default)
# Settings (optional): /etc/default/entry-sync - RUN, NFT, LIST, TOOLS, K, DEMUX, KNOCK, STATE.
# Result: one line on stdout (the journal) and in $STATE/last.txt; exit 1 when anything needs a human.
# Network per run: entry-verify and demux-keys = one ssh per endpoint holding entry brigades (internal 10.30.x, ~65,
# sequential, twice), one ssh to the DNS server, two ssh to the demuxer host (each after its port knock).
set -u
[ -r /etc/default/entry-sync ] && . /etc/default/entry-sync
RUN=${RUN:-/root/ru-portmap/spread4}
NFT=${NFT:-$RUN/plan3/gen-relay.nft}
LIST=${LIST:-$RUN/demux-list.txt}
TOOLS=${TOOLS:-/root/ru-portmap}
K=${K:-/root/kvm-terraform-common/.bare-ssh-keys/id_ecdsa}
DEMUX=${DEMUX:-root@5.39.184.92}
DDIR=${DDIR:-/root/reality-demux}
KNOCK=${KNOCK:-22222}
STATE=${STATE:-/var/lib/entry-sync}
MODE=${1:-check}
case "$MODE" in check|sync) ;; *) echo "usage: entry-sync.sh [check|sync]" >&2; exit 2 ;; esac
mkdir -p "$STATE" && chmod 700 "$STATE"
exec 9> "$STATE/lock"
flock -n 9 || { echo "entry-sync: previous run still going"; exit 0; }
S7="ssh -i $K -o BatchMode=yes -o ConnectTimeout=10 $DEMUX"
knock() { nc -z -w 3 "${DEMUX#*@}" "$KNOCK" > /dev/null 2>&1; }
need=0; msg=""

# 1. the map
sh "$TOOLS/entry-verify.sh" "$NFT" > "$STATE/verify.tsv" 2> "$STATE/verify.sum"
sum=$(grep '^\[=\]' "$STATE/verify.sum" | sed 's/^\[=\] //')
prob=$(grep '^\[!\]' "$STATE/verify.sum" | sed 's/^\[!\] //' | tr '\n' ';')
[ -n "$sum" ] || { sum="entry-verify gave no summary"; need=1; }
[ -n "$prob" ] && need=1
msg="map: ${sum%%;*}${prob:+ PROBLEMS: $prob}"

# 2. the keys
N=$(awk 'NF {n++} END {print n + 0}' "$LIST")
sh "$TOOLS/demux-keys.sh" -ok "$STATE/keys-ok.txt" "$LIST" 2> "$STATE/keys.err" | { knock; $S7 "umask 077; cat > $DDIR/brigades.conf.sync"; }
OK=$(awk 'NF {n++} END {print n + 0}' "$STATE/keys-ok.txt" 2> /dev/null); OK=${OK:-0}
cat > "$STATE/remote.sh" <<'EOS'
D=$1; N=$2; MODE=$3; C=$D/brigades.conf; S=$D/brigades.conf.sync
[ -s "$S" ] || { echo "result=no-new-file"; exit 0; }
lines=$(awk 'NF {n++} END {print n + 0}' "$S"); badlen=$(awk 'length($2) != 43 {n++} END {print n + 0}' "$S")
dup=$(awk '{print $1}' "$S" | sort | uniq -d | awk 'END {print NR}')
chg=$(awk 'NR == FNR {o[$1] = $2 " " $4; next} ($1 in o) && o[$1] != $2 " " $4 {print $1}' "$C" "$S" | tr '\n' ',')
new=$(awk 'NR == FNR {o[$1] = 1; next} ($1 in o) == 0 {n++} END {print n + 0}' "$C" "$S")
gone=$(awk 'NR == FNR {o[$1] = 1; next} ($1 in o) == 0 {n++} END {print n + 0}' "$S" "$C")
if cmp -s "$C" "$S"; then same=yes; else same=no; fi
r="lines=$lines/$N badlen=$badlen dup=$dup new=$new gone=$gone key_or_target_changed=${chg:-none} same=$same"
if [ "$MODE" = sync ] && [ "$same" = no ]; then
	if [ "$lines" = "$N" ] && [ "$badlen" = 0 ] && [ "$dup" = 0 ]; then
		B=$C.bak-sync-$(date -u +%m%d%H%M)
		cp -a "$C" "$B" && cp "$S" "$C" && chmod 600 "$C" && systemctl reload reality-demux && sleep 2
		got=$(journalctl -u reality-demux --no-pager -q --since '-1 min' | grep -oE 'reloaded: [0-9]+ brigades|reload failed' | tail -n 1)
		case "$got" in
		"reloaded: $N brigades") r="$r installed=yes" ;;
		*) cp -a "$B" "$C"; r="$r installed=FAILED(${got:-no log line}) old-file-back" ;;
		esac
		ls -t "$C".bak-sync-* 2> /dev/null | tail -n +49 | xargs -r rm -f
	else
		r="$r installed=no(incomplete)"
	fi
fi
rm -f "$S"
echo "result=$r"
EOS
knock
res=$($S7 "sh -s $DDIR $N $MODE" < "$STATE/remote.sh" 2>&1)
res=$(echo "$res" | sed -n 's/^result=//p' | tail -n 1)
[ -n "$res" ] || { res="demuxer host did not answer"; need=1; }
[ "$OK" = "$N" ] || { need=1; res="$res keys_found=$OK/$N"; }
case "$res" in *"key_or_target_changed=none"*) ;; *) need=1 ;; esac
case "$res" in *FAILED*|*"installed=no"*|*no-new-file*) need=1 ;; esac
line="$(date -u +%FT%H:%MZ) mode=$MODE need_human=$need | $msg | demux: $res"
echo "$line" | tee "$STATE/last.txt"
[ "$need" = 0 ]
