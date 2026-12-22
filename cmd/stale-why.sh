# stale-why.sh -- for every STALE / XRAYDOWN line of an ss-listen-sweep.sh hits file, say WHAT differs, so that only the
# slots a plain xray restart can cure are restarted. Read-only.
#
# Why (15.12): the first STALE sweep flagged 64 slots, among them every slot rebuilt with replay -r: there Outline serves
# SS (outline=active, listen=outline-ss-serv) while config.json still holds the shadowsocks_aead inbound, so the SS part
# differs from the running xray by design. Restarting xray there risks a bind conflict on the SS port (xray then does not
# start at all and VLESS dies too).
#
# Run as root on the head node:  sh stale-why.sh <hits.txt>  > why.txt
# Line per slot: <verdict> <endpoint> <slot> <domain> <main/parked> vless=<same|DIFF|NOHANDLER> ss=<same|DIFF|-> outline=<state>
#   ss_owner=<process on the SS port> xray=<state> -> <ACTION>
# ACTION: RESTART (VLESS differs, nobody else on the SS port), OUTLINE-SS (only SS differs and Outline serves it: leave),
#   OK (running xray = file again), LOOK (anything else, by hand).
# Network: one ssh per hit, internal 10.30.x only.
set -u
H=${1:?hits file}
P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
grep -E '^(STALE|XRAYDOWN) ' "$H" | while read -r V EP N A DOM MAIN; do
	R=$(ssh $P "ubuntu@$EP" "sudo sh -s -- $N" 2>/dev/null <<'EOS'
n=$1; C=/opt/xray-$n/config.json; E=/etc/wg-quick-ns.env.$n
A=$(jq -r '[.inbounds[] | select(.tag == "api") | "\(.listen // "127.0.0.1"):\(.port)"][0] // empty' "$C")
fv=$(jq -r '.inbounds[] | select(.tag == "vless_tls") | .settings.clients[] | "\(.email) \(.id)"' "$C" | sort | md5sum | cut -c1-12)
o=$(ip netns exec "ns$n" /usr/sbin/xray api inbounduser -s "$A" -tag vless_tls 2>&1)
if echo "$o" | grep -q 'handler not found'; then v=NOHANDLER
else av=$(echo "$o" | jq -r '.users[]? | "\(.email) \(.account.id)"' 2>/dev/null | sort | md5sum | cut -c1-12); if [ "$fv" = "$av" ]; then v=same; else v=DIFF; fi; fi
s=-
if [ -f "/opt/xray-$n/xray-only" ]; then
	fs=$(jq -r '.inbounds[] | select(.tag == "shadowsocks_aead") | .settings.clients[] | .email' "$C" | sort | md5sum | cut -c1-12)
	as=$(ip netns exec "ns$n" /usr/sbin/xray api inbounduser -s "$A" -tag shadowsocks_aead 2>/dev/null | jq -r '.users[]? | .email' 2>/dev/null | sort | md5sum | cut -c1-12)
	if [ "$fs" = "$as" ]; then s=same; else s=DIFF; fi
fi
PORT=$(sed -n 's/^OUTLINE_SS_PORT=//p' "$E" | head -n 1)
own=$(ip netns exec "ns$n" ss -lntpH 2>/dev/null | awk -v p=":$PORT" '$4 ~ p"$" {split($NF, a, "\""); print a[2]}' | sort -u | tr '\n' ',')
echo "vless=$v ss=$s outline=$(systemctl is-active "outline-ss-ns@$n") ss_owner=${own:-none} xray=$(systemctl is-active "xray-ns@$n")"
EOS
) || R="UNREACHABLE"
	case "$R" in
	*"xray=active"*"vless=DIFF"*|*"vless=DIFF"*"xray=active"*|*"vless=NOHANDLER"*) case "$R" in *ss_owner=outline*) act=LOOK ;; *) act=RESTART ;; esac ;;
	*"vless=same"*"ss=DIFF"*"outline=active"*"ss_owner=outline"*) act=OUTLINE-SS ;;
	*"vless=same ss=same"*"xray=active"*|*"vless=same ss=-"*"xray=active"*) act=OK ;;
	*) act=LOOK ;;
	esac
	echo "$V $EP $N $DOM $MAIN $R -> $act"
done
