#!/bin/sh
# fix-vpnworks-rule.sh -- F38: let vip.vpn.works out of the slot instead of into the keydesk.
#
# The keydesk page loads the VIP key from https://vip.vpn.works/ (keydesk JWT claim vip_url). Slot xray configs
# route {"domain":["vpn.works"]} to keydesk80/keydesk443, and a plain xray domain string is a SUBSTRING match, so
# vip.vpn.works goes to the brigade's keydesk and dies: a VIP brigadier on VLESS never sees the VIP key. Fix =
# "full:vpn.works" (exact). Proven 20.11 on 10.30.67.51 wg12 (VGSP-3087): vip.vpn.works 200, VIP key shown.
#
# Run ON THE ENDPOINT as root, from the head node (vgadmin):
#   ssh ... ubuntu@<ep> 'sudo sh -s'           < fix-vpnworks-rule.sh    dry run: one line per slot
#   ssh ... ubuntu@<ep> 'sudo sh -s -- -y wg12' < fix-vpnworks-rule.sh   fix only wg12
#   ssh ... ubuntu@<ep> 'sudo sh -s -- -y'      < fix-vpnworks-rule.sh   fix every slot that needs it
# Per fixed slot: backup config.json.bak-f38-<time>, jq into a .json temp file, `xray run -test`, atomic mv,
# restart xray-ns@<slot> (VLESS reconnects in seconds; on xray-only slots SS too). Nothing is changed if the test
# fails. Not permanent: wg-mng recreates the old rule when a slot is rebuilt; the real fix is in wg-mng (Oleg).
# Rollback of one slot: cp -a the newest config.json.bak-f38-* back over config.json, restart xray-ns@<slot>.
Y=""; [ "$1" = "-y" ] && { Y=1; shift; }
ONLY="$*"
XRAY=/usr/sbin/xray; [ -x "$XRAY" ] || XRAY=/opt/xray-p0/xray
for c in /opt/xray-wg*/config.json; do
	[ -f "$c" ] || continue
	n=${c#/opt/xray-}; n=${n%/config.json}
	[ -n "$ONLY" ] && ! echo " $ONLY " | grep -q " $n " && continue
	bad=$(jq '[.routing.rules[]? | select(.domain == ["vpn.works"])] | length' "$c" 2>/dev/null)
	good=$(jq '[.routing.rules[]? | select(.domain == ["full:vpn.works"])] | length' "$c" 2>/dev/null)
	if [ -z "$bad" ]; then echo "$n SKIP unreadable config"; continue; fi
	if [ "$bad" = 0 ]; then echo "$n OK (full:vpn.works rules: $good)"; continue; fi
	if [ -z "$Y" ]; then echo "$n NEEDS FIX ($bad plain vpn.works rules)"; continue; fi
	b=$c.bak-f38-$(date -u +%Y%m%d%H%M%S); t=/opt/xray-$n/config.tmp-f38.json
	cp -a "$c" "$b" || { echo "$n ABORT backup"; continue; }
	jq '(.routing.rules[] | select(.domain == ["vpn.works"])).domain = ["full:vpn.works"]' "$b" > "$t" || { rm -f "$t"; echo "$n ABORT jq"; continue; }
	"$XRAY" run -test -c "$t" > /tmp/xt.$n 2>&1 || { rm -f "$t"; echo "$n ABORT test: $(tail -n 1 /tmp/xt.$n)"; continue; }
	chown --reference="$b" "$t"; chmod --reference="$b" "$t"; mv -f "$t" "$c"
	systemctl restart "xray-ns@$n"; sleep 2
	echo "$n FIXED xray=$(systemctl is-active xray-ns@$n) rules=$(jq '[.routing.rules[] | select(.domain == ["full:vpn.works"])] | length' "$c") backup=$b"
done
