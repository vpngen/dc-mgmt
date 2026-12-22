# vip-ticket-recheck.sh -- recheck every brigade of a VIP ticket list in one pass and say OK or what is wrong.
# Read-only. Input: lines "VG-NNNN;domain[;...]" (the vip-replies CSV works as is; rows without a domain are skipped).
#
# Per brigade: main row in vgrealm, slot on its endpoint, xray active, config one JSON document, SS port listening,
# RUNNING xray holds the same VLESS users as config.json (15.12 STALE), the brigadier (brigade.json is_brigadier) is a
# VLESS client, the address is not blocked while DNS points straight at it, and somebody logged in during the last 24 h.
# OK = none of those failed: such a ticket can get "check how it works now".
#
# Run as root on the head node:  sh vip-ticket-recheck.sh <list file>   -> table on stdout and in $OUT/check.tsv
# Network: per brigade 1 DNS query to our DNS server, 1 ssh to its control and 1 to its endpoint (internal 10.30.x).
set -u
IN=${1:?list file}
OUT=${OUT:-/root/vip-recheck/$(date -u +%m%d-%H%M)}; mkdir -p "$OUT"
P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
kv() { printf '%s\n' "$R" | tr ' ' '\n' | sed -n "s/^$1=//p" | head -n 1; }
printf 'ticket\tdomain\tstate\treasons\tsrv\taddr\tdns\tverdict\tusers24h\tlast\tbrigadier\n' > "$OUT/check.tsv"
grep -E '^VG-[0-9]+;' "$IN" | while IFS=';' read -r T D rest; do
	case "$D" in ""|brigadier) continue ;; esac
	set -- $(sudo -u vgmigr psql -d vgrealm -X -At -F' ' -c "SELECT b.brigade_id, host(b.endpoint_ipv4), host(p.control_ip), split_part(host(p.control_ip), '.', 3), coalesce(r.latest_verdict, '-') FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id LEFT JOIN stats.endpoint_reachability_recent r ON r.endpoint_ipv4 = b.endpoint_ipv4 WHERE b.domain_name = '$D' AND b.main" < /dev/null)
	if [ "$#" -ne 5 ]; then printf '%s\t%s\tPROBLEM\tNO_MAIN\n' "$T" "$D" | tee -a "$OUT/check.tsv"; continue; fi
	BID=$1; IP=$2; CTL=$3; SRV=$4; V=$5
	EP=$(echo "$CTL" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')
	B32=$(python3 -I -c "import base64,uuid,sys;print(base64.b32encode(uuid.UUID(sys.argv[1]).bytes).decode().rstrip('='))" "$BID")
	DNS=$(dig +short "$D" @167.235.19.231 | tail -n 1)
	BR=$(ssh -n $P "ubuntu@$CTL" "sudo jq -r '[.users[] | select(.is_brigadier == true) | [.wg_public_key, (.name | gsub(\" \"; \"_\"))] | @tsv][0] // empty' /home/$B32/brigade.json" 2>/dev/null)
	BW=$(printf '%s' "$BR" | cut -f1); BN=$(printf '%s' "$BR" | cut -f2)
	R=$(ssh $P "ubuntu@$EP" "sudo sh -s -- $IP $BW" 2>/dev/null <<'EOS'
IP=$1; BW=${2:-none}; BU=$(printf '%s' "$BW" | tr '+/' '-_')
E=$(grep -lE "^(PUBLIC_IP|BRIGADE_IP|EXT_IP)=$IP\$" /etc/wg-quick-ns.env.wg* 2>/dev/null | head -n 1)
[ -n "$E" ] || { echo "slot=none"; exit 0; }
N=${E##*.}; C=/opt/xray-$N/config.json
PORT=$(sed -n 's/^OUTLINE_SS_PORT=//p' "$E" | head -n 1)
x=$(systemctl is-active "xray-ns@$N")
d=$(jq -s length "$C" 2>/dev/null || echo 0)
l=$(ip netns exec "ns$N" ss -lntH "sport = :${PORT:-0}" 2>/dev/null | wc -l)
bv=$(jq --arg a "$BW" --arg b "$BU" '[.inbounds[] | select(.protocol == "vless") | .settings.clients[] | select(.email == $a or .email == $b)] | length' "$C" 2>/dev/null || echo 0)
A=$(jq -r '[.inbounds[] | select(.tag == "api") | "\(.listen // "127.0.0.1"):\(.port)"][0] // empty' "$C" 2>/dev/null)
fv=$(jq -r '.inbounds[] | select(.tag == "vless_tls") | .settings.clients[] | "\(.email) \(.id)"' "$C" 2>/dev/null | sort | md5sum | cut -c1-12)
av=$(ip netns exec "ns$N" /usr/sbin/xray api inbounduser -s "$A" -tag vless_tls 2>/dev/null | jq -r '.users[]? | "\(.email) \(.account.id)"' 2>/dev/null | sort | md5sum | cut -c1-12)
if [ "$fv" = "$av" ]; then st=same; else st=DIFF; fi
L=/opt/xray-$N/authdb.log
u=$(awk -v s="$(date -u -d '-24 hours' +%FT%T)" '$2 >= s {print $1}' "$L" 2>/dev/null | sort -u | wc -l)
last=$(tail -n 1 "$L" 2>/dev/null | awk '{print substr($2, 1, 16)}')
echo "slot=$N xray=$x docs=$d listen=$l bv=$bv stale=$st u24=$u last=${last:--}"
EOS
)
	[ -n "$R" ] || R="slot=unreachable"
	RS=""
	case "$(kv slot)" in none) RS="$RS NO_SLOT" ;; unreachable) RS="$RS EP_UNREACHABLE" ;; esac
	if [ -z "$RS" ]; then
		[ "$(kv xray)" = active ] || RS="$RS XRAY_DOWN"
		[ "$(kv docs)" = 1 ] || RS="$RS CONFIG_BROKEN"
		[ "$(kv listen)" = 0 ] && RS="$RS SS_NOT_LISTENING"
		[ "$(kv stale)" = DIFF ] && RS="$RS STALE_XRAY"
		[ "$(kv bv)" = 0 ] && RS="$RS NO_BRIGADIER_VLESS"
		[ "$(kv u24)" = 0 ] && RS="$RS NO_LOGINS_24H"
	fi
	[ -n "$BW" ] || RS="$RS NO_BRIGADIER"
	[ "$V" = blocked_ru ] && [ "$DNS" = "$IP" ] && RS="$RS BLOCKED_DIRECT"
	if [ -z "$RS" ]; then S=OK; else S=PROBLEM; fi
	case "$DNS" in "$IP") DV=direct ;; 45.9.16.*) DV=entry ;; *) DV="${DNS:-none}" ;; esac
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$T" "$D" "$S" "${RS# }" "$SRV" "$IP" "$DV" "$V" "$(kv u24)" "$(kv last)" "${BN:--}" | tee -a "$OUT/check.tsv"
done
echo "--- $(grep -c '	OK	' "$OUT/check.tsv") OK, $(grep -c '	PROBLEM	' "$OUT/check.tsv") PROBLEM; table: $OUT/check.tsv"
