#!/bin/sh
# demux-keys.sh -- collect the REALITY key of each brigade for reality-demux, straight from the endpoints.
#
# Input: a list file, one brigade per line: `domain slot_address public_address control_address`
# (portmap-plan.sh: brigades.tsv joined with plan.tsv; test brigades can be added by hand).
# stdout: the demuxer config, one line per brigade: `domain private_key shortids public:443 domain`.
# THE OUTPUT HOLDS PRIVATE KEYS: pipe it straight to the demux host, never into a file here or a terminal.
# stderr: counts and the domains whose key was not found. -ok FILE: the domains whose key WAS found (no
# secrets) - only these may get a DNS line to the entry, or their VLESS would land on the fallback.
#
# Run as root on the head node (reads endpoints as ubuntu with the vgadmin key, one ssh per endpoint):
#   sh demux-keys.sh -ok /root/ru-portmap/<run>/keys-ok.txt list.txt | ssh <demux host> 'umask 077; cat > ...'
set -eu
OK=""; [ "${1:-}" = -ok ] && { OK=$2; shift 2; }
LIST=${1:?usage: demux-keys.sh [-ok file] list.txt}
[ -s "${LIST}" ] || { echo "[-] empty list ${LIST}" >&2; exit 1; }
SSH_KEY=${SSH_KEY:-/home/vgadmin/.ssh/id_ecdsa.preprod}
SSHO="-i ${SSH_KEY} -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
[ -z "${OK}" ] || : > "${OK}"
# on the endpoint: for each (domain slot public) find the slot by its address, print the key line
remote() {
	ssh ${SSHO} "ubuntu@$1" "sudo sh -s -- $2" <<'EOS'
while [ $# -ge 3 ]; do
	d=$1; ip=$2; pub=$3; shift 3
	N=$(grep -lwF "$ip" /etc/wg-quick-ns.env.wg* 2>/dev/null | sed 's/.*\.//' | head -n 1)
	[ -n "$N" ] && [ -f /opt/xray-$N/config.json ] || { echo "MISSING $d"; continue; }
	jq -r --arg d "$d" --arg pub "$pub" 'first(.inbounds[] | select(.protocol == "vless" and .streamSettings.security == "reality"))
		| .streamSettings.realitySettings | ((.shortIds // []) | join(",")) as $s
		| "\($d) \(.privateKey) \(if $s == "" then "-" else $s end) \($pub):443 \($d)"' /opt/xray-$N/config.json 2>/dev/null \
		| grep -E '^[^ ]+ [A-Za-z0-9_-]{43} ' || echo "MISSING $d"
done
EOS
}
total=0; found=0
for C in $(awk 'NF >= 4 {print $4}' "${LIST}" | sort -u -V); do
	E=$(echo "${C}" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')
	args=$(awk -v c="${C}" '$4 == c {printf "%s %s %s ", $1, $2, $3}' "${LIST}")
	n=$(awk -v c="${C}" '$4 == c' "${LIST}" | wc -l); total=$((total + n))
	out=$(remote "${E}" "${args}" 2>/dev/null) || true
	echo "${out}" | grep -v '^MISSING ' | grep . | awk 'c[$1]++ == 0' || true   # 14.12: one brigade came out twice
	echo "${out}" | sed -n 's/^MISSING /[!] no key: /p' >&2
	k=$(echo "${out}" | grep -v '^MISSING ' | awk 'NF && c[$1]++ == 0' | grep -c . || true); found=$((found + k))
	[ -z "${OK}" ] || echo "${out}" | grep -v '^MISSING ' | awk 'NF && c[$1]++ == 0 {print $1}' >> "${OK}"
	[ -n "${out}" ] || echo "[!] endpoint ${E} unreadable (${n} brigades)" >&2
done
echo "[i] keys: ${found} of ${total}" >&2
