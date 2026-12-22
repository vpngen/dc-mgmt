# ru-switch-trickle.sh -- move brigades from one RU entry node to another, slowly: every -every seconds ONE brigade
# per NEW entry address gets its relay DNS line rewritten from the old entry address to the new one.
#
# Why (22.12): vg-ru-2 (171.22.136.137) is capped by its hoster at ~220 Mbit/s again; vg-ru-1 (UFO 45.9.16.50) is idle
# and gets 850 Mbit/s. Yusup: "one minute, one brigade, for each IP". ru2-trickle.sh only ADDS lines and skips domains
# that already have one, so it cannot switch; this is its replace-only sibling (ru2-trickle.sh stays as it is).
#
# Nothing changes on either entry node: the new node's rules (gen-relay.nft of the same plan) and the demuxer keys must
# already be in place. The old node keeps its rules, so clients with a cached answer (TTL 600) still get through.
#
# Per brigade, right before its line is rewritten:
#   - exactly one line for the domain in the relay file, and its address is one of -from -> else SKIP;
#   - its key is in keys-ok (the demuxer knows it) -> else SKIP;
#   - still the main on the address the plan forwards to -> else SKIP.
# Order: -first domains first, then the plan order (MAU, biggest first), per new address.
# The relay file is backed up once at the start (<file>.bak-switch-<MMDD-HHMM> on the DNS server).
# Stop: touch the STOP file (default <plan dir>/../STOP); the script ends after the current round. Rewritten lines stay
# (roll back = cat the backup over the relay file and touch ~/domain-generate.reload, or rewrite them back).
#
# Run as root on the head node, inside screen, with entry-sync.timer stopped (its hourly run empties keys-ok):
#   sh ru-switch-trickle.sh -plan /root/ru-portmap/ru1/plan-s68 -ok /var/lib/entry-sync/keys-ok.txt \
#      -from "171.22.136.138 171.22.136.139 ..." [-first file] [-max N] [-every 60] [-n]
#   -n     dry run: prints the rounds and the lines, writes nothing
# Log: <plan dir>/switch-<UTC time>.log; rewritten lines in <plan dir>/switched.csv (domain;old;new).
# Network: one ssh per round to the DNS server (internal 192.168.255.250); psql locally.
set -eu
PLAN=""; OK=""; FIRST=""; MAX=0; EVERY=60; DRY=0; FROM=""
while [ $# -gt 0 ]; do
    case "$1" in
        -plan) PLAN=$2; shift 2 ;; -ok) OK=$2; shift 2 ;; -first) FIRST=$2; shift 2 ;; -from) FROM=$2; shift 2 ;;
        -max) MAX=$2; shift 2 ;; -every) EVERY=$2; shift 2 ;; -n) DRY=1; shift ;;
        *) sed -n '1,25p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
    esac
done
[ -s "${PLAN}/plan.tsv" ] || { echo "[-] -plan: need plan.tsv"; exit 1; }
[ -s "${OK}" ] || { echo "[-] -ok: keys-ok file required"; exit 1; }
[ -n "${FROM}" ] || { echo "[-] -from: old entry addresses required"; exit 1; }
STOP=${STOP:-$(dirname "${PLAN}")/STOP}
RELAY=domain-generate-relay-virt-bm-hz-01.csv
DNS() { sudo -u vgvpnapi -H ssh -o BatchMode=yes -o ConnectTimeout=10 domain-generate@192.168.255.250 "$@"; }
LOG=${PLAN}/switch-$(date -u +%Y%m%d-%H%M).log; DONE=${PLAN}/switched.csv; W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT INT TERM
log() { echo "$(date -u +%T) $*" | tee -a "${LOG}"; }
for f in ${FROM}; do echo "$f"; done > "$W/from"

# queue per new address: plan.tsv = ru_address domain brigade_id public_address ss_port mau (header first)
awk -F'\t' 'NR > 1 {print $1, $2, $4}' "${PLAN}/plan.tsv" > "$W/plan"
if [ -n "${FIRST}" ]; then
    awk 'NR == FNR {f[$1] = 1; next} ($2 in f)' "${FIRST}" "$W/plan" > "$W/q"
    awk 'NR == FNR {f[$1] = 1; next} ($2 in f) {next} {print}' "${FIRST}" "$W/plan" >> "$W/q"
else cp "$W/plan" "$W/q"; fi
ADDRS=$(awk '{print $1}' "$W/plan" | sort -u -V)
for a in ${ADDRS}; do awk -v a="$a" '$1 == a {print $2, $3}' "$W/q" > "$W/q.$a"; done
[ "${DRY}" = 1 ] || DNS "cp -a ${RELAY} ${RELAY}.bak-switch-$(date -u +%m%d-%H%M)" || { echo "[-] cannot back up the relay file"; exit 1; }
log "start: $(wc -l < "$W/q") brigades on $(echo ${ADDRS} | wc -w) new addresses, from $(wc -l < "$W/from") old, every ${EVERY}s, max ${MAX}, dry ${DRY}, stop file ${STOP}"

total=0
while :; do
    [ -e "${STOP}" ] && { log "STOP file found - ending"; break; }
    DNS "cat ${RELAY}" > "$W/relay" || { log "cannot read the relay file - ending"; break; }
    [ -z "$(tail -c1 "$W/relay")" ] || { log "relay file has no newline at the end - ending"; break; }
    : > "$W/batch"; left=0
    for a in ${ADDRS}; do
        while read -r dom pub; do
            sed -i '1d' "$W/q.$a"
            lines=$(grep -c "^${dom};" "$W/relay" || true)
            [ "${lines}" = 1 ] || { log "SKIP ${dom} relay lines: ${lines}"; continue; }
            old=$(grep "^${dom};" "$W/relay" | cut -d';' -f2 | tr -d '\r')
            grep -qx "${old}" "$W/from" || { log "SKIP ${dom} relay points to ${old}, not an old entry address"; continue; }
            grep -qx "${dom}" "${OK}" || { log "SKIP ${dom} no demuxer key"; continue; }
            cur=$(sudo -u vgmigr psql -d vgrealm -X -At -c "SELECT host(endpoint_ipv4) FROM brigades.brigades WHERE main AND domain_name = '${dom}'" < /dev/null)
            [ "${cur}" = "${pub}" ] || { log "SKIP ${dom} main is now ${cur:-none}, the rule forwards to ${pub}"; continue; }
            echo "${dom};${a};${old}" >> "$W/batch"; break
        done < "$W/q.$a"
        left=$((left + $(wc -l < "$W/q.$a")))
    done
    n=$(($(wc -l < "$W/batch")))
    if [ "$n" -gt 0 ]; then
        if [ "${DRY}" = 1 ]; then log "DRY would switch ${n}: $(cut -d';' -f1,2 "$W/batch" | tr '\n' ' ')"
        else
            T=$(date -u +%H%M%S)
            {
                echo "F=${RELAY}; K=${n}; L=/tmp/sw-${T}.txt"
                echo "cat > \$L <<'EOL'"; cut -d';' -f1,2 "$W/batch"; echo "EOL"
                cat <<'EOR'
n0=$(wc -l < $F)
awk -F';' 'NR == FNR {n[$1] = $2; next} ($1 in n) {print $1 ";" n[$1]; next} {print}' $L $F > $F.sw
n1=$(wc -l < $F.sw); hit=$(grep -cxFf $L $F.sw || true)
if [ "$n0" -eq "$n1" ] && [ "$hit" -eq "$K" ]; then cat $F.sw > $F && touch ~/domain-generate.reload && echo "ok $hit $n1"; else echo "STOP lines $n0 -> $n1, switched $hit of $K - nothing changed"; fi
rm -f $F.sw $L
EOR
            } | DNS 'sh -s' > "$W/res" || { log "switch FAILED (ssh) - ending"; break; }
            case "$(cat "$W/res")" in
                ok*) awk -F';' '{print $1 ";" $3 ";" $2}' "$W/batch" >> "${DONE}"
                     log "switched ${n} (relay $(awk '{print $NF}' "$W/res") lines): $(cut -d';' -f1,2 "$W/batch" | tr '\n' ' ')" ;;
                *) log "$(cat "$W/res") - ending"; break ;;
            esac
        fi
        total=$((total + n))
    fi
    [ "${left}" -eq 0 ] && { log "queue empty - done, ${total} switched"; break; }
    [ "${MAX}" -gt 0 ] && [ "${total}" -ge "${MAX}" ] && { log "max ${MAX} reached - ending, ${left} left"; break; }
    [ "${DRY}" = 1 ] || sleep "${EVERY}"
done
log "end: ${total} lines this run"
