#!/bin/sh
# seat-vless-restore-file.sh -- seat-vless-restore.sh for a brigade whose parked copy is DEAD: the VLESS
# clients that the move dropped are taken from a saved xray config.json (a host backup, e.g. the 20.11
# tar backups of the Hostkey servers) instead of from the live parked endpoint.
#
# Case 95 (28.11): db.tapedkam.cyou restored from the Hostkey freeze; 8 users had their VLESS secret only in
# xray (not in brigade.json), so the restore dropped them (fp only_old=8) and the old copy is on dead 30.
#
# One brigade (-domain), same safety as seat-vless-restore.sh: only users that the main's brigade.json still
# holds, not blocked or being deleted, with no proto0 secret; clients are matched by email = wg public key.
#   1. main control: those users' wg public keys; brigade.json must name the main's address;
#   2. HERE (head node): their clients and shortIds from the -cfg file;
#   3. main endpoint: merge into config.json (backup config.json.bak-restore once), reload the VLESS inbound
#      through the xray API (restart only if the API fails);
#   4. main control: proto0-adopt on the merged settings, so the next move keeps them.
#
# Run as vgadmin on the head node:
#   ./seat-vless-restore-file.sh -domain db.tapedkam.cyou -cfg ~/tmp/taped-old-config.json -n   dry run
#   ./seat-vless-restore-file.sh -domain db.tapedkam.cyou -cfg ~/tmp/taped-old-config.json
KEY=${KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
SSHO="-o IdentitiesOnly=yes -o IdentityFile=${KEY} -o BatchMode=yes -o ConnectTimeout=8"
BIN=${BIN:-/opt/vgkeydesk-test/proto0-adopt}
CFG=""; DOM=""; DRY=""
while [ $# -gt 0 ]; do
	case "$1" in
		-cfg)    CFG="$2"; shift 2 ;;
		-domain) DOM="$2"; shift 2 ;;
		-n)      DRY="1"; shift ;;
		*)       echo "[-] unknown argument: $1" >&2; exit 1 ;;
	esac
done
[ -n "${CFG}" ] && [ -n "${DOM}" ] || { sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
echo "${DOM}" | grep -Eq '^[A-Za-z0-9.-]+$' || { echo "[-] bad domain" >&2; exit 1; }
jq -e '[.inbounds[] | select(.protocol == "vless")][0].settings.clients | length > 0' "${CFG}" >/dev/null 2>&1 \
	|| { echo "[-] ${CFG}: not an xray config with VLESS clients" >&2; exit 1; }

W="$(mktemp -d)"
trap 'rm -rf "${W}"' EXIT
chmod 700 "${W}"

psql -d vgrealm -X -q -t -A -F' ' -c "SELECT m.brigade_id, m.domain_name, host(m.endpoint_ipv4), host(mp.control_ip)
FROM brigades.brigades m JOIN pairs.pairs mp ON mp.pair_id = m.pair_id
WHERE m.main AND m.domain_name = '${DOM}';" > "${W}/q" || exit 1
[ -s "${W}/q" ] || { echo "no main brigade with domain ${DOM}"; exit 0; }

# the brigade's home dir on the control is its id in unpadded base32
python3 -I - "${W}/q" > "${W}/rows" <<'EOF' || exit 1
import sys, base64, uuid
for l in open(sys.argv[1]):
    f = l.split()
    print(base64.b32encode(uuid.UUID(f[0]).bytes).decode().rstrip("="), *f[1:])
EOF
echo "brigades: $(wc -l < "${W}/rows")${DRY:+ (dry run)}"

# step 1, on the main control: $1 = brigade dir, $2 = main address
cat > "${W}/need.sh" <<'EOS'
f=/home/$1/brigade.json
[ -s "$f" ] || { echo "ERR no brigade.json"; exit 0; }
[ "$(jq -r '.endpoint_ipv4 // ""' "$f")" = "$2" ] || { echo "ERR brigade.json is not for $2"; exit 0; }
jq -r '.users[] | select((.proto0_secret_router_enc // "") == "" and (.is_blocked | not)
	and (.delayed_deletion | not) and (.delayed_blocking | not)) | .wg_public_key' "$f" | sed 's/^/K /'
EOS

# slot of an address: BRIGADE_IP on a shared-address slot, EXT_IP on a classic one
SLOT='f=$(grep -lx "BRIGADE_IP=$1" /etc/wg-quick-ns.env.wg* 2>/dev/null | head -n 1)
[ -n "$f" ] || f=$(grep -lx "EXT_IP=$1" /etc/wg-quick-ns.env.wg* 2>/dev/null | head -n 1)
[ -n "$f" ] || { echo "RESULT ERROR no slot for $1"; exit 0; }
n=${f##*.}; c=/opt/xray-$n/config.json'

# step 2, here: NEED (json array of wg public keys) against the saved config
old_clients() {
	jq -c --argjson need "$1" '
	(($need | map({(.): true}) | add) // {}) as $n
	| [.inbounds[] | select(.protocol == "vless")][0].settings.clients
	| map(select($n[.email | gsub("-"; "+") | gsub("_"; "/")]))
	| {clients: ., sids: (map(.shortId) | unique)}' "${CFG}"
}

# step 3, on the main endpoint: $1 = main address, $2 = dry; ADD is prepended
{ echo "${SLOT}"; cat <<'EOS'; } > "${W}/new.sh"
CNT='[.inbounds[] | select(.protocol == "vless") | .settings.clients[]] | length'
DEST='.inbounds[] | select(.protocol == "vless") | .streamSettings.realitySettings.dest'
before=$(jq "$CNT" "$c")
t=$(mktemp); printf '%s' "$ADD" > "$t"
jq --slurpfile add "$t" '
	(.inbounds[] | select(.protocol == "vless")) |= (
		((.settings.clients | map({(.email): true}) | add) // {}) as $have
		| .settings.clients += [ $add[0].clients[] | select($have[.email] | not) ]
		| .streamSettings.realitySettings.shortIds |= ((. + $add[0].sids) | unique)
	)' "$c" > "$c.restore" || { rm -f "$c.restore" "$t"; echo "RESULT ERROR jq merge failed"; exit 0; }
rm -f "$t"
after=$(jq "$CNT" "$c.restore" 2>/dev/null)
case "$after" in ""|*[!0-9]*) rm -f "$c.restore"; echo "RESULT ERROR merged file unreadable"; exit 0 ;; esac
if [ "$after" -le "$before" ]; then rm -f "$c.restore"; echo "RESULT nothing $n clients=$before"; exit 0; fi
if [ -n "$2" ]; then rm -f "$c.restore"; echo "RESULT dry $n clients=$before->$after"; exit 0; fi
[ -e "$c.bak-restore" ] || cp -p "$c" "$c.bak-restore"
chown --reference="$c" "$c.restore" && chmod --reference="$c" "$c.restore" && mv "$c.restore" "$c"
tag=$(jq -r '[.inbounds[] | select(.protocol == "vless")][0].tag' "$c")
ip netns exec "ns$n" /usr/sbin/xray api rmi -s 127.0.0.1:10444 "$tag" </dev/null >/dev/null 2>&1
if jq --arg t "$tag" '{inbounds: [.inbounds[] | select(.tag == $t)]}' "$c" \
	| ip netns exec "ns$n" /usr/sbin/xray api adi -s 127.0.0.1:10444 >/dev/null 2>&1; then
	how=api
else
	d0=$(jq -r "$DEST" "$c"); systemctl restart "xray-ns@$n" </dev/null; sleep 3
	how="restart dest=$d0->$(jq -r "$DEST" "$c")"
fi
echo "RESULT fixed $n clients=$before->$after xray=$(systemctl is-active "xray-ns@$n") via=$how"
EOS

# step 4 input: the main slot's merged settings, as proto0-adopt reads them
{ echo "${SLOT}"; echo "jq -c '[.inbounds[] | select(.protocol == \"vless\")][0].settings' \"\$c\""; } > "${W}/live.sh"

# sh -s reads its script from stdin as it runs: wrap each one in { } so it is parsed whole
# before anything in it can read stdin and swallow the rest
for f in need new live; do { echo "{"; cat "${W}/${f}.sh"; echo "}"; } > "${W}/${f}.x" && mv "${W}/${f}.x" "${W}/${f}.sh"; done

ep() { echo "$1" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}'; }

fixed=0; dry=0; nothing=0; errs=0; added=0; adopted=0
while read -r dir dom nip nctl; do
	nep=$(ep "${nctl}")
	res=""

	if ! timeout 60 ssh ${SSHO} "ubuntu@${nctl}" "sudo sh -s -- ${dir} ${nip}" < "${W}/need.sh" > "${W}/need" 2>/dev/null; then
		printf '%-34s ERROR control %s unreachable\n' "${dom}" "${nctl}"; errs=$((errs + 1)); continue
	fi
	if grep -q '^ERR' "${W}/need"; then
		printf '%-34s ERROR control %s: %s\n' "${dom}" "${nctl}" "$(sed -n 's/^ERR //p' "${W}/need" | head -n 1)"; errs=$((errs + 1)); continue
	fi
	nn=$(grep -c '^K ' "${W}/need")
	[ "${nn}" -gt 0 ] || { nothing=$((nothing + 1)); continue; }
	need=$(sed -n 's/^K //p' "${W}/need" | awk 'BEGIN {printf "["} {printf "%s\"%s\"", (NR > 1 ? "," : ""), $0} END {printf "]"}')

	old_clients "${need}" > "${W}/add" 2>/dev/null
	if ! grep -q '^{"clients"' "${W}/add"; then
		printf '%-34s ERROR saved config %s: %s\n' "${dom}" "${CFG}" "$(head -c 80 "${W}/add")"; errs=$((errs + 1)); continue
	fi
	found=$(grep -o '"email"' "${W}/add" | wc -l)
	[ "${found}" -gt 0 ] || { nothing=$((nothing + 1)); continue; }

	res=$({ printf "ADD='%s'\n" "$(cat "${W}/add")"; cat "${W}/new.sh"; } \
		| timeout 120 ssh ${SSHO} "ubuntu@${nep}" "sudo sh -s -- ${nip} '${DRY}'" 2>&1 | sed -n 's/^RESULT //p' | tail -n 1)

	b=$(echo "${res}" | sed -n 's/.*clients=\([0-9]*\)->.*/\1/p'); a=$(echo "${res}" | sed -n 's/.*->\([0-9]*\).*/\1/p')
	case "${res}" in
		nothing*) nothing=$((nothing + 1)); continue ;;
		dry*)     dry=$((dry + 1)); added=$((added + ${a:-0} - ${b:-0})) ;;
		fixed*)
			fixed=$((fixed + 1)); added=$((added + ${a:-0} - ${b:-0}))
			ar=$(timeout 60 ssh ${SSHO} "ubuntu@${nep}" "sudo sh -s -- ${nip}" < "${W}/live.sh" 2>/dev/null \
				| timeout 60 ssh ${SSHO} "ubuntu@${nctl}" "test -x ${BIN} || { echo NOBIN; exit 0; }; cd /tmp && sudo -u ${dir} ${BIN} -" 2>&1 \
				| grep -E '^(RESULT|NOBIN)' | tail -n 1)
			case "${ar}" in
				RESULT*) a=$(echo "${ar}" | sed -n 's/.* adopted=\([0-9]*\) .*/\1/p'); adopted=$((adopted + ${a:-0})); res="${res} adopted=${a:-?}" ;;
				*)       res="${res} adopt=${ar:-no answer}"; errs=$((errs + 1)) ;;
			esac
			;;
		*) errs=$((errs + 1)); res="ERROR ${res:-no answer from ${nep}}" ;;
	esac
	printf '%-34s need=%d found=%d %s\n' "${dom}" "${nn}" "${found}" "${res}"
done < "${W}/rows"

echo "TOTAL fixed=${fixed} would_fix=${dry} nothing=${nothing} clients_added${DRY:+_would}=${added} adopted=${adopted} errors=${errs}"
[ "${errs}" -eq 0 ]
