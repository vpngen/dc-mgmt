#!/bin/sh
# zones-watch.sh -- daily manual check of the problematic brigade zones (context/DOMAINS.md).
#
# For every zone in the watch list it asks DNS for the NS and rdap.org for the registration status,
# classifies the zone, keeps the day's result and prints what CHANGED since the previous run. The
# line to wait for is FREE (the registry dropped the name → register it again at once, same NS) and
# OK (NS are back → run seat-cert-kick for its brigades if they live on seats).
#
# Read-only. Run as vgadmin on the head node (rdap.org answers from there, not from the Mac):
#   ./zones-watch.sh                      checks ~/zones-watch.txt (one zone per line, '#' comments)
#   ./zones-watch.sh -add <zone> [note]   appends a zone to the list
#   ./zones-watch.sh -history <zone>      every recorded state of one zone
#
# States: OK · AUTO_RENEW (registry renewed, registrar unpaid → normal renewal brings it back) ·
# REDEMPTION (buy back, fee) · PENDING_DELETE (cannot be paid; wait for FREE) · FREE (no RDAP record →
# register now, only on a real HTTP 404) · NO_NS (registered and paid, NS missing → registrar panel) ·
# ERR_<code> (RDAP rate-limited/failed — re-run later, it is NOT free).

LIST=${LIST:-"${HOME}/zones-watch.txt"}
DIR=${DIR:-"${HOME}/zones-watch"}
DNS=${DNS:-1.1.1.1}
mkdir -p "${DIR}"
TAB="$(printf '\t')"

case "$1" in
	-add) [ -n "$2" ] || { echo "usage: $0 -add <zone> [note]" >&2; exit 1; }
	      shift; z="$1"; shift; printf '%s\t%s\n' "${z}" "$*" >> "${LIST}"; echo "added ${z}"; exit 0 ;;
	-history) [ -n "$2" ] || { echo "usage: $0 -history <zone>" >&2; exit 1; }
	      grep -h "^$2${TAB}" "${DIR}"/*.tsv 2>/dev/null | cut -f1-5 | sort -u; exit 0 ;;
	"") ;;
	*) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
[ -s "${LIST}" ] || { echo "no watch list: ${LIST} (one zone per line)" >&2; exit 1; }

TODAY="${DIR}/$(date -u +%Y%m%d).tsv"
PREV=$(ls -1 "${DIR}"/*.tsv 2>/dev/null | grep -v "^${TODAY}$" | sort | tail -n 1)
: > "${TODAY}.part"

classify() { # $1 ns, $2 http code of the RDAP call, $3 rdap json
	_ns="$1"; _code="$2"; _j="$3"
	if [ -n "${_ns}" ]; then
		echo "${_ns}" | grep -qiE 'parktons|parkingcrew|sedoparking|bodis|afternic|hugedomains' && { echo PARKED; return; }
		echo OK; return
	fi
	# FREE only on a real 404 from the registry's RDAP; anything else that is not a 200 with a
	# status list is ERR (rate limit 429, timeouts, empty answers) — never a false "register now"
	[ "${_code}" = 404 ] && { echo FREE; return; }
	[ "${_code}" = 200 ] || { echo "ERR_${_code:-0}"; return; }
	_st=$(printf '%s' "${_j}" | jq -r '(.status // []) | join(",")' 2>/dev/null)
	[ -n "${_st}" ] || { echo ERR_nostatus; return; }
	case "${_st}" in
		*"pending delete"*|*pendingDelete*) echo PENDING_DELETE ;;
		*"redemption"*|*redemptionPeriod*)  echo REDEMPTION ;;
		*"auto renew"*|*autoRenewPeriod*)   echo AUTO_RENEW ;;
		*) echo NO_NS ;;
	esac
}

rdap() { # $1 zone → sets CODE and JSON; one retry after a pause on 429/5xx/timeout
	_z="$1"; _try=0
	while :; do
		_try=$((_try + 1))
		CODE=$(curl -sL --max-time 12 -o "${DIR}/.rdap.json" -w '%{http_code}' "https://rdap.org/domain/${_z}" 2>/dev/null)
		JSON=$(cat "${DIR}/.rdap.json" 2>/dev/null)
		case "${CODE}" in 200|404) return ;; esac
		[ "${_try}" -ge 2 ] && return
		sleep 5
	done
}

while IFS="${TAB}" read -r zone note; do
	zone=$(echo "${zone}" | tr -d ' '); case "${zone}" in ''|'#'*) continue ;; esac
	ns=$(dig +short +time=3 +tries=2 NS "${zone}" "@${DNS}" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')
	CODE=""; JSON=""; st="-"; exp="-"
	if [ -z "${ns}" ]; then
		rdap "${zone}"; sleep 1
		st=$(printf '%s' "${JSON}" | jq -r '(.status // []) | join(",")' 2>/dev/null); [ -n "${st}" ] || st="-"
		exp=$(printf '%s' "${JSON}" | jq -r '((.events // [])[] | select(.eventAction == "expiration") | .eventDate) // empty' 2>/dev/null | head -n 1); [ -n "${exp}" ] || exp="-"
	fi
	state=$(classify "${ns}" "${CODE}" "${JSON}")
	printf '%s\t%s\t%s\t%s\t%s\t%s\n' "${zone}" "${state}" "${st}" "${exp}" "${ns:--}" "${note}" >> "${TODAY}.part"
done < "${LIST}"
mv "${TODAY}.part" "${TODAY}"; rm -f "${DIR}/.rdap.json"

echo "== $(date -u +%Y-%m-%d) — $(wc -l < "${TODAY}") zones (prev: ${PREV:-none})"
awk -F'\t' '{ printf "%-15s %-24s %s%s\n", $2, $1, $3, ($6 != "" ? "   # " $6 : "") }' "${TODAY}" | sort
echo "== changes since the previous run"
if [ -n "${PREV}" ]; then
	awk -F'\t' 'NR == FNR { p[$1] = $2; next } { if (!($1 in p)) printf "NEW     %-24s %s\n", $1, $2; else if (p[$1] != $2) printf "CHANGED %-24s %s -> %s\n", $1, p[$1], $2 }' "${PREV}" "${TODAY}"
else
	echo "(first run)"
fi
awk -F'\t' '$2 == "FREE" { f = f " " $1 } $2 == "OK" { o = o " " $1 } END { if (f != "") print "*** FREE — register NOW with our NS:" f; if (o != "") print "OK (NS back):" o }' "${TODAY}"
