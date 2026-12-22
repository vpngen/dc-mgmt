#!/bin/sh
# vip-parked-audit.sh -- which parked (main = false) copies on the VIP pairs can be freed.
#
# A copy is FREE only when all of these hold:
#   - its address is not blocked: latest monitor verdict ok, and ok on every day of the window
#   - the address is not reserved, and the brigade has exactly one main
#   - the main is healthy: brigade.json present and valid on its control (F37), keydesk active,
#     and real logins on its slot in the last 7 days (authdb.log, VLESS or SS)
#   - no VLESS secret is lost: every client of the copy's xray is on the main's xray with the same
#     id and shortId, and the main's brigade.json holds a secret for every client its xray serves
#   - no secret is lost in brigade.json either: no user who has a secret in the copy's brigade.json
#     and is still in the main's brigade.json lacks it there
#   - nobody uses the copy: no login on its slot in the last 7 days, and stats active_users_count 0
#     (reclaim-slots refuses active > 0 anyway)
# Everything else is KEEP with the reasons. Read-only on the servers and the DB.
#
# Step 1, as vgmigr (stats is not readable by vgadmin): the candidate list, see the command in
#   context/vip_cases/TECHNICAL.md or the chat of 18.11; it writes /tmp/vip-parked-<date>.txt
# Step 2, as vgadmin on the head node:
#   ./vip-parked-audit.sh /tmp/vip-parked-<date>.txt     -> one line per copy + TOTAL,
#                                                        FREE addresses in ~/tmp/vip-parked-free.txt
# Input columns (space separated): copy_ctrl copy_ip brigade_id copy_instance verdict ok_days days
#   copy_active copy_last_seen main_ctrl main_ip main_domain mains reserved
# Secrets never leave the servers: ids and shortIds are hashed there, only hashes are compared.
IN=${1:?usage: vip-parked-audit.sh <candidate file from step 1>}
KEY=${KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
SSHO="-o IdentitiesOnly=yes -o IdentityFile=${KEY} -o BatchMode=yes -o ConnectTimeout=10"
OUT=${OUT:-"${HOME}/tmp/vip-parked-free.txt"}
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT; chmod 700 "$W"
D1=$(date -u -d '-1 day' +%F); D7=$(date -u -d '-7 days' +%F)
ep() { echo "$1" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}'; }
b32() { echo "$1" | tr -d - | xxd -r -p | base32 | tr -d =; }

# on an endpoint (control + 1): the slot of an address, its logins, and hashed VLESS clients
slot() {
	timeout 60 ssh ${SSHO} "ubuntu@$(ep "$1")" "sudo sh -s -- $2 $D1 $D7" <<'EOS'
{
f=$(grep -lx "BRIGADE_IP=$1" /etc/wg-quick-ns.env.wg* 2>/dev/null | head -n 1); [ -n "$f" ] || f=$(grep -lx "EXT_IP=$1" /etc/wg-quick-ns.env.wg* 2>/dev/null | head -n 1)
[ -n "$f" ] || { echo "NOSLOT"; exit 0; }
n=${f##*.}; c=/opt/xray-$n/config.json
cat /opt/xray-$n/authdb.log /opt/outline-ss-$n/authdb.log 2>/dev/null > /tmp/.vpa.$$
echo "SLOT $n u1=$(awk -v d=$2 '$2 >= d && !($1 in s) {s[$1] = 1; c++} END {print c + 0}' /tmp/.vpa.$$) u7=$(awk -v d=$3 '$2 >= d && !($1 in s) {s[$1] = 1; c++} END {print c + 0}' /tmp/.vpa.$$) last=$(awk '$2 > t {t = $2} END {print t ? substr(t, 1, 10) : "never"}' /tmp/.vpa.$$)"
rm -f /tmp/.vpa.$$
jq -r '.inbounds[] | select(.protocol == "vless") | .settings.clients[] | [.email, (.id | ascii_downcase | gsub("-"; "")), ((.shortId // "") | ascii_downcase)] | @tsv' "$c" 2>/dev/null |
while IFS="$(printf '\t')" read -r e i s; do echo "C $(printf '%s' "$e" | sha256sum | cut -c1-16) $(printf '%s|%s' "$i" "$s" | sha256sum | cut -c1-16)"; done
}
EOS
}

# on a control: brigade.json state, users, users with a VLESS secret, keydesk unit
ctl() {
	timeout 60 ssh ${SSHO} "ubuntu@$1" "sudo sh -s -- $2" <<'EOS'
{
f=/home/$1/brigade.json
if [ ! -e "$f" ]; then printf 'missing - -'; elif [ ! -s "$f" ]; then printf 'empty - -'
else jq -r '["ok", (.users | length), ([.users[] | select((.proto0_secret_router_enc // "") != "")] | length)] | @tsv' "$f" 2>/dev/null | tr '\t' ' ' | tr -d '\n' | grep . || printf 'badjson - -'; fi
echo " $(systemctl is-active vgkeydesk@$1.service)"
}
EOS
}

# on a control: hashed user ids of a brigade.json, "A" for every user, "S" for those with a VLESS secret
ids() {
	timeout 60 ssh ${SSHO} "ubuntu@$1" "sudo sh -s -- $2" <<'EOS'
{
f=/home/$1/brigade.json
[ -s "$f" ] || { echo NOJSON; exit 0; }
jq -r '.users[] | [.user_id, ((.proto0_secret_router_enc // "") != "")] | @tsv' "$f" 2>/dev/null |
while IFS="$(printf '\t')" read -r u s; do h=$(printf '%s' "$u" | sha256sum | cut -c1-16); echo "A $h"; [ "$s" = true ] && echo "S $h"; done
true
}
EOS
}

free=0; keep=0; : > "$W/free"
while read -r cc cip bid cinst verdict okd days cact cseen mc mip mdom mains res; do
	echo "$bid" | grep -qE '^[0-9a-f-]{36}$' || continue
	why=""
	[ "$verdict" = ok ] && [ "$okd" = "$days" ] || why="$why blocked(verdict=$verdict ok=$okd/$days)"
	[ "$res" = n ] || why="$why reserved"
	[ "$mains" = 1 ] || why="$why mains=$mains"
	m_json=-; m_users=-; m_sec=-; m_svc=-; m_u7=-; c_u7=-; c_last=-; lost=-; m_cl=-; c_cl=-
	if [ "$mains" = 1 ]; then
		set -- $(ctl "$mc" "$(b32 "$bid")" 2>/dev/null)
		m_json=${1:-unreadable}; m_users=${2:--}; m_sec=${3:--}; m_svc=${4:--}
		[ "$m_json" = ok ] || why="$why main_json=$m_json"
		[ "$m_svc" = active ] || why="$why main_keydesk=$m_svc"
		slot "$mc" "$mip" > "$W/m" 2>/dev/null; slot "$cc" "$cip" > "$W/c" 2>/dev/null
		if ! grep -q '^SLOT ' "$W/m"; then why="$why main_slot=$(head -n 1 "$W/m" | grep . || echo unreadable)"
		else
			m_u7=$(sed -n 's/^SLOT .* u7=\([0-9]*\) .*/\1/p' "$W/m"); m_cl=$(grep -c '^C ' "$W/m")
			[ "$m_u7" -gt 0 ] || why="$why main_no_logins_7d"
			[ "$m_sec" != - ] && [ "$m_sec" -ge "$m_cl" ] || why="$why main_secrets=$m_sec<clients=$m_cl"
		fi
		if ! grep -q '^SLOT ' "$W/c"; then why="$why copy_slot=$(head -n 1 "$W/c" | grep . || echo unreadable)"
		else
			c_u7=$(sed -n 's/^SLOT .* u7=\([0-9]*\) .*/\1/p' "$W/c"); c_last=$(sed -n 's/^SLOT .* last=\(.*\)$/\1/p' "$W/c"); c_cl=$(grep -c '^C ' "$W/c")
			[ "$c_u7" -eq 0 ] || why="$why copy_used_7d=$c_u7"
			grep -q '^SLOT ' "$W/m" && { lost=$(awk 'FNR == NR { if ($1 == "C") m[$2] = $3; next } $1 == "C" && m[$2] != $3 { n++ } END { print n + 0 }' "$W/m" "$W/c"); [ "$lost" -eq 0 ] || why="$why vless_lost=$lost"; }
		fi
	fi
	[ "$cact" = 0 ] || why="$why copy_stats_active=$cact"
	# only for copies that pass everything else: a user whose secret the copy's brigade.json still has,
	# who is still in the main's brigade.json, but without a secret there = the copy holds his only secret
	jlost=-
	if [ -z "$why" ]; then
		ids "$cc" "$(b32 "$bid")" > "$W/cj" 2>/dev/null; ids "$mc" "$(b32 "$bid")" > "$W/mj" 2>/dev/null
		if grep -q '^NOJSON' "$W/cj"; then jlost=0
		elif ! grep -q '^A ' "$W/mj"; then why="$why main_ids_unreadable"
		else jlost=$(awk 'FNR == NR { if ($1 == "A") a[$2] = 1; if ($1 == "S") s[$2] = 1; next } $1 == "S" && ($2 in a) && !($2 in s) { n++ } END { print n + 0 }' "$W/mj" "$W/cj")
			[ "$jlost" -eq 0 ] || why="$why json_secret_lost=$jlost"
		fi
	fi
	line="$cc $cip ${mdom} main=$mip json=$m_json users=$m_users secrets=$m_sec main_clients=$m_cl keydesk=$m_svc main_u7=$m_u7 copy_clients=$c_cl lost=$lost json_lost=$jlost copy_u7=$c_u7 copy_last=$c_last copy_active=$cact"
	if [ -z "$why" ]; then echo "FREE $line"; echo "$cip" >> "$W/free"; free=$((free + 1))
	else echo "KEEP $line:$why"; keep=$((keep + 1)); fi
done < "$IN"
mkdir -p "$(dirname "$OUT")"; cp "$W/free" "$OUT"
echo "TOTAL free=$free keep=$keep -> $OUT"
