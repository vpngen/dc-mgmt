#!/bin/sh
# brigade-diag.sh -- read-only diagnosis of one brigade for a support ticket, in the order of
# context/vip_cases/TECHNICAL.md section 4: database, domain, brigade.json, endpoint slot, the
# user's VLESS key (by sid and pbk only, never the uuid), real logins, neighbour slots.
#
# Run as vgadmin on the head node:
#   ./brigade-diag.sh <domain> [<vless sid> <vless pbk>]
# Prints no secret. Writes and restarts nothing. The censor's view still needs keycheck
# (monitor.baza-info.org/keycheck) and, as vgmigr, `migr-one-blocked.sh <domain> -n`.

KEY=${KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
SSHO="-o IdentitiesOnly=yes -o IdentityFile=${KEY} -o BatchMode=yes -o ConnectTimeout=10"
D="$1"; SID="${2:-}"; PBK="${3:-}"
[ -n "${D}" ] || { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
echo "${D}" | grep -Eq '^[A-Za-z0-9.-]+$' || { echo "[-] bad domain" >&2; exit 1; }
echo "${SID}" | grep -Eq '^[0-9a-fA-F]*$' || { echo "[-] bad sid" >&2; exit 1; }
echo "${PBK}" | grep -Eq '^[A-Za-z0-9_-]*$' || { echo "[-] bad pbk" >&2; exit 1; }

q() { psql -d vgrealm -X -q -t -A -F' ' -c "$1"; }
ep() { echo "$1" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}'; }

echo "== database"
q "SELECT CASE WHEN b.main THEN 'main' ELSE 'parked' END, host(b.endpoint_ipv4), host(p.control_ip), b.brigade_id FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.brigade_id = (SELECT brigade_id FROM brigades.brigades WHERE domain_name = '${D}' AND main) ORDER BY b.main DESC" | sed 's/^/   /'
set -- $(q "SELECT host(b.endpoint_ipv4), host(p.control_ip), b.brigade_id FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.main AND b.domain_name = '${D}'")
NIP=$1; CTL=$2; BID=$3
[ -n "${NIP}" ] || { echo "[-] no main brigade with domain ${D}"; exit 1; }
NEP=$(ep "${CTL}")
DIR=$(python3 -I -c "import base64, uuid, sys; print(base64.b32encode(uuid.UUID(sys.argv[1]).bytes).decode().rstrip('='))" "${BID}")
SRV=$(echo "${CTL}" | cut -d. -f3)
echo "   server 10.30.${SRV}, control ${CTL}, endpoint ${NEP}, dir ${DIR}"

echo "== domain"
A=$(dig +short "${D}" | sort | tr '\n' ' ')
Z=${D#*.}
NS=$(dig +short NS "${Z}" | sort | tr '\n' ' ')
echo "   A: ${A}-> $(echo " ${A}" | grep -q " ${NIP} " && echo "OK (matches the DB)" || echo "MISMATCH: DB says ${NIP}")"
echo "   NS ${Z}: ${NS}-> $(echo "${NS}" | grep -q "ns1.${Z}" && echo own || echo "FOREIGN (parked or moved?)")"
curl -sL --max-time 15 "https://rdap.org/domain/${Z}" | python3 -I -c 'import sys, json
try:
    d = json.load(sys.stdin); e = {x["eventAction"]: x["eventDate"][:10] for x in d.get("events", [])}
    print("   RDAP: expires", e.get("expiration", "?"), "status", ", ".join(d.get("status", [])) or "-")
except Exception:
    print("   RDAP: no answer")'

echo "== brigade.json"
ssh ${SSHO} "ubuntu@${CTL}" "sudo sh -s -- ${DIR} $(date -u -d '-1 day' +%F) $(date -u -d '-7 days' +%F)" <<'EOS'
{
f=/home/$1/brigade.json
[ -s "$f" ] || { echo "   no brigade.json"; exit 0; }
jq -r --arg d1 "$2" --arg d7 "$3" '
  def last: (.quotas.last_activity.total // "0001")[0:10];
  "   vip=\(.vip // 0) users=\(.users | length) with_vless_secret=\([.users[] | select((.proto0_secret_router_enc // "") != "")] | length) blocked=\([.users[] | select(.is_blocked)] | length) outline_port=\(.outline_port)",
  "   brigadier created \([.users[] | select(.is_brigadier) | .created_at[0:10]] | join(",")); users active 1d=\([.users[] | select(last >= $d1)] | length) 7d=\([.users[] | select(last >= $d7)] | length)"' "$f"
}
EOS

echo "== endpoint"
ssh ${SSHO} "ubuntu@${NEP}" "sudo sh -s -- ${NIP} '${SID}' '${PBK}' $(date -u +%F) $(date -u -d '-7 days' +%F)" <<'EOS'
{
f=$(grep -lx "BRIGADE_IP=$1" /etc/wg-quick-ns.env.wg* 2>/dev/null | head -n 1); [ -n "$f" ] || f=$(grep -lx "EXT_IP=$1" /etc/wg-quick-ns.env.wg* 2>/dev/null | head -n 1)
[ -n "$f" ] || { echo "   no slot for $1"; exit 0; }
n=${f##*.}; c=/opt/xray-$n/config.json; a=/opt/xray-$n/authdb.log; ib='.inbounds[] | select(.protocol == "vless")'
[ -f "$a" ] || { echo "   (no authdb.log on this slot yet)"; a=/dev/null; }
echo "   host $(hostname): up $(uptime -p | sed 's/^up //'), load $(cut -d' ' -f1-3 /proc/loadavg), cpus $(nproc), failed units $(systemctl list-units --failed --no-legend | wc -l)"
echo "   slot $n: $(for s in wg-quick-ns xray-ns nginx-ns outline-ss-ns; do printf '%s=%s ' $s "$(systemctl is-active $s@$n)"; done)"
echo "   xray restarts $(systemctl show -p NRestarts --value xray-ns@$n) since $(systemctl show -p ActiveEnterTimestamp --value xray-ns@$n | cut -c5-20), config: $(/usr/sbin/xray run -test -c $c 2>&1 | tail -n 1 | cut -c1-40), dest $(jq -r "$ib | .streamSettings.realitySettings.dest" $c)"
if [ -n "$2" ]; then
	e=$(jq -r --arg s "$2" "$ib | .settings.clients[] | select(.shortId == \$s) | .email" $c)
	pub=$(/usr/sbin/xray x25519 -i "$(jq -r "$ib | .streamSettings.realitySettings.privateKey" $c)" 2>/dev/null | awk -F': ' '/Public key|Password/ {print $2; exit}')
	echo "   key: client with this sid $([ -n "$e" ] && echo present || echo MISSING), sid in shortIds $(jq --arg s "$2" "[$ib | .streamSettings.realitySettings.shortIds[] | select(. == \$s)] | length" $c), pbk $([ -z "$3" ] && echo "not given" || { [ "$pub" = "$3" ] && echo matches || echo "DOES NOT MATCH"; })"
	[ -n "$e" ] && echo "   this user: logins today $(awk -v e="$e" -v d=$4 '$1 == e && $2 >= d' $a | wc -l), last $(awk -v e="$e" '$1 == e {t = $2} END {print t ? t : "never"}' $a)"
fi
echo "   brigade VLESS: users today $(awk -v d=$4 '$2 >= d && !($1 in s) {s[$1] = 1; c++} END {print c + 0}' $a), 7d $(awk -v d=$5 '$2 >= d && !($1 in s) {s[$1] = 1; c++} END {print c + 0}' $a), last $(tail -n 1 $a 2>/dev/null | awk '{print $2}')"
echo "   neighbours (slot address last-VLESS-login, oldest first):"
for x in /opt/xray-wg*/authdb.log; do m=${x%/authdb.log}; m=${m##*-}; printf '     %-5s %-16s %s\n' "$m" "$(sed -n 's/^BRIGADE_IP=//p; s/^EXT_IP=//p' /etc/wg-quick-ns.env.$m | head -n 1)" "$(tail -n 1 $x | awk '{print $2}')"; done | sort -k3
}
EOS
echo "== next: keycheck the ticket's keys; as vgmigr: ./migr-one-blocked.sh ${D} -n (monitor verdict)"
