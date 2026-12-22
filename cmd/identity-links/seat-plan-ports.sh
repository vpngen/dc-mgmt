#!/bin/sh
# seat-plan-ports.sh -- before "migr-evacuate-to-seats.sh run": find the X/V couples of a plan
# whose two brigades would share a WireGuard or Outline port on one public address.
#
# Each brigade picks its ports on its own (keydesk createbrigade: random endpoint_port and
# outline_port, only distinct from each other). On a shared address the second brigade with an
# equal port is refused by our wg-mng guard (code 162 "port already used on shared-ip"), the
# restore fails, the chain stops and leaves debris (dev.sulkyphia.monster, 30.10: 51820 twice).
# The planner does not know the ports (they are not in the database), so this reads them from
# brigade.json on every SOURCE control named in the plan and compares the two brigades of each
# public address. Cross matches count too: the WG port of one against the Outline port of the
# other is the same listener clash on the front.
#
# Read-only. Prints no secret. Run as vgadmin on the head node (the control key lives there):
#   ./seat-plan-ports.sh /tmp/evac-21.plan
# (root copies the plan from /home/vgmigr/evac-plans/ to /tmp, 0644, as for the .certs list)
#
# Plan rows are tab-separated: pair role seat public brigade_id domain src src_ctrl users.
# Output: one line per couple "OK|CLASH <public> <X domain> wg/ss <V domain> wg/ss [why]", then
# "UNKNOWN" lines for brigades whose brigade.json could not be read, then a TOTAL line.
# Exit 0 = no clash and nothing unknown; 1 = clashes; 2 = unknown ports (do not treat as OK).
#
# What to do with a CLASH: drop that V row from a COPY of the plan and move the brigade alone
# afterwards with "migr-evacuate-to-seats.sh move <src> <pair> <free X>" (as sulkyphia), or
# couple it by hand with another partner.

PLAN="$1"
[ -s "${PLAN}" ] || { echo "usage: $0 <plan file>" >&2; exit 2; }
KEY=${KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
SSH=${SSH:-ssh}
SSHO="-o IdentitiesOnly=yes -o IdentityFile=${KEY} -o BatchMode=yes -o ConnectTimeout=8"
TAB="$(printf '\t')"
W=$(mktemp -d) || exit 2
trap 'rm -rf "${W}"' EXIT

# one ssh per source control: brigade_id, wg port, outline port of every readable brigade.json
cat > "${W}/ports.sh" <<'EOF'
{
for f in /home/*/brigade.json; do
	[ -s "$f" ] || continue
	jq -r '[(.brigade_id // "-"), (.endpoint_port // 0), (.outline_port // 0)] | @tsv' "$f" 2>/dev/null
done
exit 0
}
EOF

# brigade.json carries brigade_id in base32 (the home dir name); the plan carries the UUID
b32() { python3 -c 'import base64,uuid,sys; print(base64.b32encode(uuid.UUID(sys.argv[1]).bytes).decode().rstrip("="))' "$1" 2>/dev/null || echo "$1"; }
norm() { echo "$1" | tr 'a-z' 'A-Z' | tr -d '='; }

: > "${W}/ports.tsv"
unreadable=0
for ctl in $(cut -f8 "${PLAN}" | grep -E '^[0-9.]+$' | sort -u); do
	if ! timeout 60 ${SSH} ${SSHO} "ubuntu@${ctl}" "sudo sh -s" < "${W}/ports.sh" > "${W}/one" 2>/dev/null; then
		echo "UNREADABLE control ${ctl}" >&2; unreadable=$((unreadable + 1)); continue
	fi
	while IFS="${TAB}" read -r bid wg ss; do
		[ -n "${bid}" ] && printf '%s\t%s\t%s\n' "$(norm "${bid}")" "${wg}" "${ss}" >> "${W}/ports.tsv"
	done < "${W}/one"
done

# join the plan with the ports: public role domain src wg ss
: > "${W}/joined.tsv"; : > "${W}/unknown.txt"
while IFS="${TAB}" read -r pair role seat pub bid dom src sctl users; do
	[ -n "${pub}" ] || continue
	nb=$(norm "$(b32 "${bid}")")
	line=$(awk -F'\t' -v b="${nb}" '$1 == b { print $2 "\t" $3; exit }' "${W}/ports.tsv")
	if [ -z "${line}" ]; then
		echo "UNKNOWN ${dom} ${src} (ctrl ${sctl}): no readable brigade.json" >> "${W}/unknown.txt"
		line="?${TAB}?"
	fi
	printf '%s\t%s\t%s\t%s\t%s\n' "${pub}" "${role}" "${dom}" "${src}" "${line}" >> "${W}/joined.tsv"
done < "${PLAN}"

awk -F'\t' '
{ k = $1; n[k]++; r[k, n[k]] = $0; if (n[k] == 1) order[++m] = k }
END {
	for (i = 1; i <= m; i++) {
		k = order[i]
		if (n[k] < 2) { single++; continue }
		split(r[k, 1], a, "\t"); split(r[k, 2], b, "\t")
		if (a[2] != "X") { tmp = r[k, 1]; r[k, 1] = r[k, 2]; r[k, 2] = tmp; split(r[k, 1], a, "\t"); split(r[k, 2], b, "\t") }
		why = ""
		if (a[5] == "?" || b[5] == "?") why = "ports unknown"
		else {
			if (a[5] == b[5]) why = why "wg=wg " a[5] " "
			if (a[6] == b[6]) why = why "ss=ss " a[6] " "
			if (a[5] == b[6]) why = why "wg(X)=ss(V) " a[5] " "
			if (a[6] == b[5]) why = why "ss(X)=wg(V) " a[6] " "
		}
		couples++
		if (why == "") printf "OK    %s  %s %s/%s  %s %s/%s\n", k, a[3], a[5], a[6], b[3], b[5], b[6]
		else if (why == "ports unknown") { unknown++; printf "?     %s  %s %s/%s  %s %s/%s  %s\n", k, a[3], a[5], a[6], b[3], b[5], b[6], why }
		else { clash++; printf "CLASH %s  %s %s/%s  %s %s/%s  %s\n", k, a[3], a[5], a[6], b[3], b[5], b[6], why }
	}
	printf "TOTAL couples=%d clash=%d unknown=%d single=%d\n", couples, clash, unknown, single
	exit (clash > 0) ? 1 : (unknown > 0 ? 2 : 0)
}' "${W}/joined.tsv"
rc=$?
[ -s "${W}/unknown.txt" ] && cat "${W}/unknown.txt"
[ "${unreadable}" -gt 0 ] && { echo "UNREADABLE controls: ${unreadable}"; [ "${rc}" -eq 0 ] && rc=2; }
exit "${rc}"
