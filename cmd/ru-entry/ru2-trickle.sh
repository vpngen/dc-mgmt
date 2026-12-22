#!/bin/sh
# ru2-trickle.sh -- put the brigades of a portmap plan behind the RU entry slowly: every minute ONE brigade per entry
# address gets its DNS line (domain;ru_address) in the relay file on the DNS server (Yusup 17.12: "not all at one time,
# 1 brigade on each ru ip address in 1 minute"). Nothing changes on the entry node: its rules (gen-relay.nft of the
# same plan) and the demuxer keys must already be in place - this script only moves DNS.
#
# Per brigade, right before its line goes in:
#   - still the main on the address the plan forwards to (a rotation move since the plan = stale rule) -> else SKIP;
#   - its key is in keys-ok (the demuxer knows it, or its VLESS would land on the fallback) -> else SKIP;
#   - no line for the domain in the relay file yet -> else SKIP.
# Order: domains listed in -first (e.g. Discours) first, then the plan order (MAU, biggest first), per address.
# The relay file is backed up once at the start (<file>.bak-ru2-<MMDD-HHMM> on the DNS server).
# Stop: touch the STOP file (default <plan dir>/../STOP); the script ends after the current minute. Lines already added
# stay (roll back = remove them from the relay file, see the log).
#
# Run as root on the head node, inside screen:
#   sh ru2-trickle.sh -plan /root/ru-portmap/ru2/plan1 -ok /var/lib/entry-sync/keys-ok.txt [-first discours.txt]
#                     [-max N] [-every 60] [-n]
#   -n     dry run: prints the minutes and the lines, writes nothing
# Log: <plan dir>/trickle-<UTC time>.log (one line per minute + every SKIP); added lines also in <plan dir>/added.csv.
# Network: one ssh per minute to the DNS server (internal 192.168.255.250); psql locally.
set -eu
PLAN=""; OK=""; FIRST=""; MAX=0; EVERY=60; DRY=0
while [ $# -gt 0 ]; do
	case "$1" in
		-plan) PLAN=$2; shift 2 ;; -ok) OK=$2; shift 2 ;; -first) FIRST=$2; shift 2 ;;
		-max) MAX=$2; shift 2 ;; -every) EVERY=$2; shift 2 ;; -n) DRY=1; shift ;;
		*) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
	esac
done
[ -s "${PLAN}/plan.tsv" ] && [ -s "${PLAN}/dns-lines.csv" ] || { echo "[-] -plan: need plan.tsv and dns-lines.csv"; exit 1; }
[ -s "${OK}" ] || { echo "[-] -ok: keys-ok file required"; exit 1; }
STOP=${STOP:-$(dirname "${PLAN}")/STOP}
RELAY=domain-generate-relay-virt-bm-hz-01.csv
DNS() { sudo -u vgvpnapi -H ssh -o BatchMode=yes -o ConnectTimeout=10 domain-generate@192.168.255.250 "$@"; }
LOG=${PLAN}/trickle-$(date -u +%Y%m%d-%H%M).log; ADDED=${PLAN}/added.csv; W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT INT TERM
log() { echo "$(date -u +%T) $*" | tee -a "${LOG}"; }

# queue per address: plan.tsv = ru_address domain brigade_id public_address ss_port mau (header first)
awk -F'\t' 'NR > 1 {print $1, $2, $4}' "${PLAN}/plan.tsv" > "$W/plan"
if [ -n "${FIRST}" ]; then
	awk 'NR == FNR {f[$1] = 1; next} ($2 in f)' "${FIRST}" "$W/plan" > "$W/q"
	awk 'NR == FNR {f[$1] = 1; next} !($2 in f)' "${FIRST}" "$W/plan" >> "$W/q"
else cp "$W/plan" "$W/q"; fi
ADDRS=$(awk '{print $1}' "$W/plan" | sort -u -V)
for a in ${ADDRS}; do awk -v a="$a" '$1 == a {print $2, $3}' "$W/q" > "$W/q.$a"; done
[ "${DRY}" = 1 ] || DNS "cp -a ${RELAY} ${RELAY}.bak-ru2-$(date -u +%m%d-%H%M)" || { echo "[-] cannot back up the relay file"; exit 1; }
log "start: $(wc -l < "$W/q") brigades on $(echo ${ADDRS} | wc -w) addresses, every ${EVERY}s, max ${MAX}, dry ${DRY}, stop file ${STOP}"

total=0
while :; do
	[ -e "${STOP}" ] && { log "STOP file found - ending"; break; }
	DNS "cat ${RELAY}" > "$W/relay" || { log "cannot read the relay file - ending"; break; }
	[ -z "$(tail -c1 "$W/relay")" ] || { log "relay file has no newline at the end - ending"; break; }
	: > "$W/batch"; left=0
	for a in ${ADDRS}; do
		while read -r dom pub; do
			sed -i '1d' "$W/q.$a"
			if grep -q "^${dom};" "$W/relay"; then log "SKIP ${dom} already in the relay file"; continue; fi
			if ! grep -qx "${dom}" "${OK}"; then log "SKIP ${dom} no demuxer key"; continue; fi
			cur=$(sudo -u vgmigr psql -d vgrealm -X -At -c "SELECT host(endpoint_ipv4) FROM brigades.brigades WHERE main AND domain_name = '${dom}'" < /dev/null)
			if [ "${cur}" != "${pub}" ]; then log "SKIP ${dom} main is now ${cur:-none}, the rule forwards to ${pub}"; continue; fi
			echo "${dom};${a}" >> "$W/batch"; break
		done < "$W/q.$a"
		left=$((left + $(wc -l < "$W/q.$a")))
	done
	n=$(wc -l < "$W/batch")
	if [ "$n" -gt 0 ]; then
		if [ "${DRY}" = 1 ]; then log "DRY would add ${n}: $(tr '\n' ' ' < "$W/batch")"
		else
			DNS "F=${RELAY}; cat >> \$F && touch ~/domain-generate.reload && wc -l < \$F" < "$W/batch" > "$W/res" \
				|| { log "append FAILED - ending"; break; }
			cat "$W/batch" >> "${ADDED}"
			log "added ${n} (relay file now $(cat "$W/res") lines): $(tr '\n' ' ' < "$W/batch")"
		fi
		total=$((total + n))
	fi
	[ "${left}" -eq 0 ] && { log "queue empty - done, ${total} added"; break; }
	[ "${MAX}" -gt 0 ] && [ "${total}" -ge "${MAX}" ] && { log "max ${MAX} reached - ending, ${left} left"; break; }
	[ "${DRY}" = 1 ] || sleep "${EVERY}"
done
log "end: ${total} lines this run"
