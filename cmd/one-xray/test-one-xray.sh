#!/bin/sh
# test-one-xray.sh -- local checks of slot-one-xray's render, limits and stats cut (no root, no xray).
# Synthetic configs shaped like a slot's xray config.json and Outline YAML; replace them with a masked
# real template once one is collected (see README).   sh cmd/one-xray/test-one-xray.sh
set -u
D=$(cd "$(dirname "$0")" && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
export ONE_XRAY_ROOT=$W ONE_XRAY_LIB=1 XP=/usr/bin/true
. "$D/slot-one-xray.sh"
fails=0
ok() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }

key() { python3 -c 'import base64, os; print(base64.b64encode(os.urandom(32)).decode())'; }
A1=$(key); A2=$(key); B1=$(key); B2=$(key)
uid() { echo "$1" | sed 's#/#_#g; s#+#-#g'; }

mkslot() { # $1 = wgN, $2 = role, $3 = ss port, $4 = brigadier key, $5 = other key, $6 = cv6
	mkdir -p "$W/opt/xray-$1" "$W/opt/outline-ss-$1" "$W/etc"
	printf 'EXT_DEV=%sf1\nEXT_IP=172.31.%s.2\nOUTLINE_SS_PORT=%s\nPUBLIC_IP=198.51.100.7\nFRONT_DEV=eth1\nFRONT_ROLE=%s\n' "$1" "${1#wg}" "$3" "$2" > "$W/etc/wg-quick-ns.env.$1"
	# the shape of /etc/xray/config.json.tpl (10.30.3 sample, 09.12) after wg_add + peer_add of two users
	jq -n --arg b "$4" --arg o "$5" --arg cv6 "$6" --arg n "$1" '{
	  log: {loglevel: "notice"}, api: {tag: "api", services: ["RoutingService", "HandlerService", "LoggerService", "StatsService"]}, stats: {},
	  policy: {levels: {"0": {statsUserUplink: true, statsUserDownlink: true}}},
	  routing: {domainStrategy: "IPIfNonMatch", rules: [
	    {inboundTag: ["api"], outboundTag: "api", type: "field"},
	    {type: "field", ip: ["geoip:private", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "fd00::/8"], outboundTag: "block"},
	    {type: "field", port: "137,138", network: "udp", outboundTag: "block"},
	    {type: "field", port: "25,137,139", network: "tcp", outboundTag: "block"},
	    {type: "field", domain: ["vpn.works"], port: "80", network: "tcp", user: [$b], outboundTag: "keydesk80", tag: "keydesk80"},
	    {type: "field", domain: ["vpn.works"], port: "443", network: "tcp", user: [$b], outboundTag: "keydesk443", tag: "keydesk443"},
	    {type: "field", user: ["***dummy_user***"], network: "tcp", port: "1-79,81-442,444-65535", outboundTag: "block", tag: "tcpwebonly"},
	    {type: "field", user: ["***dummy_user***"], network: "udp", port: "1-52,54-442,444-65535", outboundTag: "block", tag: "udpwebonly"},
	    {type: "field", outboundTag: "bittorrent", protocol: ["bittorrent"]}]},
	  inbounds: [
	    {listen: "127.0.0.1", port: 10444, protocol: "dokodemo-door", settings: {address: "127.0.0.1"}, tag: "api", sniffing: null},
	    {port: 10444, protocol: "vless", tag: "vless_tls",
	     settings: {clients: [{id: ("11111111-0000-0000-0000-00000000000" + ($n | ltrimstr("wg"))), email: $b, flow: "xtls-rprx-vision", shortId: ("aa" + $n)},
	                          {id: ("22222222-0000-0000-0000-00000000000" + ($n | ltrimstr("wg"))), email: $o, flow: "xtls-rprx-vision", shortId: ("bb" + $n)}], decryption: "none"},
	     streamSettings: {network: "tcp", security: "reality", realitySettings: {show: false, dest: "www.google.com:443", xver: 0,
	       serverNames: [("deco-" + $n + ".example"), "www.google.com"], privateKey: ("PRIV-" + $n), minClientVer: "", maxClientVer: "", maxTimeDiff: 0,
	       shortIds: [("fe" + $n), ("aa" + $n), ("bb" + $n)]}},
	     sniffing: {enabled: true, destOverride: ["http", "tls"]}}],
	  outbounds: [{protocol: "freedom", tag: "direct"},
	    {protocol: "freedom", settings: {domainStrategy: "UseIPv6", redirect: ("[" + $cv6 + "]:80")}, tag: "keydesk80"},
	    {protocol: "freedom", settings: {domainStrategy: "UseIPv6", redirect: ("[" + $cv6 + "]:443")}, tag: "keydesk443"},
	    {protocol: "blackhole", tag: "bittorrent"}, {protocol: "blackhole", tag: "block"}]}' \
	  > "$W/opt/xray-$1/config.json"
	{ printf 'bittorrent_filter:\n  block_duration: 60\n\nkeys:\n'
	  printf '  - id: %s\n    port: %s\n    cipher: chacha20-ietf-poly1305\n    secret: sec-%s-1\n    recv_limit: 1280000\n    send_limit: 2560000\n' "$(uid "$4")" "$3" "$1"
	  printf '    redirect:\n      tcp:\n        - "167.235.19.231:80 to 100.125.255.255:8080"\n        - "167.235.19.231:443 to 100.125.255.255:8443"\n'
	  printf '  - id: %s\n    port: %s\n    cipher: chacha20-ietf-poly1305\n    secret: sec-%s-2\n    recv_limit: 1280000\n    send_limit: 1280000\n' "$(uid "$5")" "$3" "$1"
	} > "$W/opt/outline-ss-$1/outline-ss-server.config"
}
mkslot wg0 primary 41001 "$A1" "$A2" fd76:8::c2ed
mkslot wg1 secondary 42002 "$B1" "$B2" fd02:50::6c15
cp "$W/opt/xray-wg0/config.json" "$W/A.orig.json"

echo "== merged render"
paths wg0 wg1
render; M=$T
ok "render produced JSON" 'jq -e . "$M" >/dev/null'
ok "inbound tags" '[ "$(jq -c "[.inbounds[].tag]" "$M")" = "[\"api\",\"vless_tls\",\"ox_vless_b\",\"shadowsocks_aead\",\"ox_ss_b\"]" ]'
ok "A keeps its listen (none) and gets xver 1" '[ "$(jq -c ".inbounds[] | select(.tag==\"vless_tls\") | [.listen, .port, .streamSettings.realitySettings.xver]" "$M")" = "[null,10444,1]" ]'
ok "B on 127.0.0.1:443 accepts PROXY, dest google, B key" '[ "$(jq -c ".inbounds[] | select(.tag==\"ox_vless_b\") | [.listen, .port, .streamSettings.tcpSettings.acceptProxyProtocol, .streamSettings.realitySettings.dest, .streamSettings.realitySettings.privateKey]" "$M")" = "[\"127.0.0.1\",443,true,\"www.google.com:443\",\"PRIV-wg1\"]" ]'
ok "B clients = B's" '[ "$(jq -r ".inbounds[] | select(.tag==\"ox_vless_b\") | [.settings.clients[].email] | sort | join(\" \")" "$M")" = "$(printf "%s\n%s\n" "$B1" "$B2" | sort | tr "\n" " " | sed "s/ $//")" ]'
ok "SS A port 41001, 2 clients, ivCheck" '[ "$(jq -c ".inbounds[] | select(.tag==\"shadowsocks_aead\") | [.port, (.settings.clients | length), .settings.ivCheck]" "$M")" = "[41001,2,true]" ]'
ok "SS B port 42002, emails = B keys" '[ "$(jq -r ".inbounds[] | select(.tag==\"ox_ss_b\") | .settings.clients[0].email" "$M")" = "$B1" ]'
ok "outbounds" '[ "$(jq -c "[.outbounds[].tag]" "$M")" = "[\"direct\",\"keydesk80\",\"keydesk443\",\"bittorrent\",\"block\",\"ox-kd80-a\",\"ox-kd443-a\",\"ox-keydesk80-b\",\"ox-keydesk443-b\",\"ox-kd80-b\",\"ox-kd443-b\"]" ]'
ok "B keydesk outbound keeps B's control address" '[ "$(jq -r ".outbounds[] | select(.tag==\"ox-keydesk443-b\") | .settings.redirect" "$M")" = "[fd02:50::6c15]:443" ]'
ok "B keydesk outbounds dial from cv6B+2" '[ "$(jq -c "[.outbounds[] | select(.tag | endswith(\"-b\")) | .sendThrough] | unique" "$M")" = "[\"fd02:50::6c17\"]" ]'
ok "A keydesk outbounds untouched" '[ "$(jq -c ".outbounds[] | select(.tag==\"keydesk443\") | [.sendThrough, .settings.redirect]" "$M")" = "[null,\"[fd76:8::c2ed]:443\"]" ]'
ok "rule order: A up to its first user rule, B user, SS keydesk A+B, rest of A in order" \
   '[ "$(jq -c "[.routing.rules[] | (.ruleTag // .tag // .outboundTag)]" "$M")" = "[\"api\",\"block\",\"block\",\"block\",\"ox-b-keydesk80\",\"ox-b-keydesk443\",\"ox-b-tcpwebonly\",\"ox-b-udpwebonly\",\"ox-kd80-a\",\"ox-kd443-a\",\"ox-kd80-b\",\"ox-kd443-b\",\"keydesk80\",\"keydesk443\",\"tcpwebonly\",\"udpwebonly\",\"bittorrent\"]" ]'
ok "only A's rule answers to tag keydesk80 (wg-mng finds rules by .tag)" '[ "$(jq "[.routing.rules[] | select(.tag==\"keydesk80\")] | length" "$M")" = 1 ]'
ok "B rules bound to B inbounds and B outbounds" '[ "$(jq -c "[.routing.rules[] | select(.ruleTag==\"ox-b-keydesk80\") | .inboundTag, .outboundTag]" "$M")" = "[[\"ox_vless_b\",\"ox_ss_b\"],\"ox-keydesk80-b\"]" ]'
ok "A user rules stay global (no inboundTag, match by email)" '[ "$(jq -c ".routing.rules[] | select(.tag==\"keydesk80\") | .inboundTag" "$M")" = "null" ]'
ok "F38 full:vpn.works on A and B" '[ "$(jq -c "[.routing.rules[] | select(.domain) | .domain[0]] | unique" "$M")" = "[\"full:vpn.works\"]" ]'
ok "SS brigadier keydesk rules by user" '[ "$(jq -r ".routing.rules[] | select(.ruleTag==\"ox-kd80-b\") | .user[0]" "$M")" = "$B1" ]'

echo "== idempotence and strip"
cp "$M" "$CA"; render
ok "render of a rendered config is identical" 'jq -e --slurpfile n "$T" ". == \$n[0]" "$CA" >/dev/null'
jq "$STRIP" "$CA" > "$W/stripped.json"
ok "strip gives back A (with F38 and A-only rules)" 'jq -e --slurpfile o "$W/A.orig.json" "(.routing.rules |= map(if .domain then .domain = [\"vpn.works\"] else . end)) == \$o[0]" "$W/stripped.json" >/dev/null'

echo "== wg-mng re-points A's keydesk rules to a new brigadier (its jq on the merged file)"
jq '(.routing.rules[] | select(.tag=="keydesk80")).user = ["NEWBRIG"] | (.routing.rules[] | select(.tag=="keydesk443")).user = ["NEWBRIG"]' "$CA" > "$W/kd.json"
ok "B's keydesk rules keep B's brigadier" '[ "$(jq -r ".routing.rules[] | select(.ruleTag==\"ox-b-keydesk80\") | .user[0]" "$W/kd.json")" = "$B1" ]'
ok "A's keydesk rule got the new brigadier" '[ "$(jq -r ".routing.rules[] | select(.tag==\"keydesk80\") | .user[0]" "$W/kd.json")" = "NEWBRIG" ]'

echo "== wg-mng edits A in place (peer_add of a new A user), then sync renders"
NEWK=$(key)
jq '(.inbounds[] | select(.tag=="vless_tls")).settings.clients += [{"id": "33333333-0000-0000-0000-000000000000", "email": "'"$NEWK"'", "flow": "xtls-rprx-vision", "shortId": "cc00"}]
    | (.inbounds[] | select(.tag=="vless_tls")).streamSettings.realitySettings.shortIds += ["cc00"]' "$CA" > "$CA.tmp" && mv "$CA.tmp" "$CA"
render
ok "new A user present once, B untouched" '[ "$(jq "[.inbounds[] | select(.tag==\"vless_tls\") | .settings.clients[] | select(.email==\"$NEWK\")] | length" "$T")" = 1 ] && [ "$(jq "[.inbounds[] | select(.tag==\"ox_vless_b\") | .settings.clients[]] | length" "$T")" = 2 ]'
ok "inbound count unchanged (no duplicates)" '[ "$(jq ".inbounds | length" "$T")" = 5 ]'

echo "== B gets a new user (wg-mng writes B's own files), sync picks it up"
NB=$(key)
printf '  - id: %s\n    port: 42002\n    cipher: chacha20-ietf-poly1305\n    secret: sec-wg1-3\n    recv_limit: 1280000\n    send_limit: 1280000\n' "$(uid "$NB")" >> "$YB"
render
ok "B SS has 3 clients" '[ "$(jq ".inbounds[] | select(.tag==\"ox_ss_b\") | .settings.clients | length" "$T")" = 3 ]'

echo "== solo host (member left)"
paths wg0 ""; render
ok "solo: no B parts" '[ "$(jq -c "[.inbounds[].tag]" "$T")" = "[\"api\",\"vless_tls\",\"shadowsocks_aead\"]" ] && [ "$(jq "[.routing.rules[] | select((.ruleTag // \"\") | startswith(\"ox-b\"))] | length" "$T")" = 0 ]'
ok "solo: xver back to 0 (no PROXY without a member)" '[ "$(jq ".inbounds[] | select(.tag==\"vless_tls\") | .streamSettings.realitySettings.xver" "$T")" = 0 ]'

echo "== limits"
paths wg0 wg1; limits > "$W/rl.json"
ok "limits is JSON with both inbounds and 5 users" '[ "$(jq -c "[.inbounds, (.users | length)]" "$W/rl.json")" = "[[\"shadowsocks_aead\",\"ox_ss_b\"],5]" ]'
ok "A brigadier down limit 2560000/128 = 20000 kbit" '[ "$(jq --arg k "$A1" ".users[\$k].down_kbit" "$W/rl.json")" = 20000 ]'

echo "== stats cut (shape of the 10.30.3 sample)"
HS=$(jq -nc --arg a "$A1" --arg b "$B1" '{code: "0", data: {aggregated: {"cloak-openvpn": 0, "cloak-ss": 0, ipsec: 0, "outline-ss": 1, proto0: 1, wireguard: 1},
  traffic: {($a): {wireguard: {received: "0", sent: "0"}, proto0: {received: "1", sent: "2"}}, ($b): {"outline-ss": {received: "3", sent: "4"}, proto0: {received: "7", sent: "8"}}},
  "last-seen": {($a): {proto0: {timestamp: "9"}}, ($b): {proto0: {timestamp: "1796830000"}}},
  endpoints: {($a): {proto0: {subnet: "203.0.113.0/24"}}, ($b): {proto0: {subnet: "198.51.100.0/24"}}}}, timestamp: "1796830480"}')
OWN=$(jq -nc --arg b "$B1" '{code: "0", data: {aggregated: {wireguard: 1}, traffic: {($b): {wireguard: {received: "5", sent: "6"}, proto0: {received: "999", sent: "999"}}},
  "last-seen": {($b): {proto0: {timestamp: "1"}}}}, timestamp: "1796830481"}')
KB=$(jq -nc --arg b "$B1" --arg b2 "$B2" '[$b, $b2]')
OUT=$(cut_stats "$HS" "$OWN" "$KB" member)
ok "member sees only its peers" '[ "$(printf "%s" "$OUT" | jq -r ".data.traffic | keys | join(\" \")")" = "$B1" ]'
ok "member: own WireGuard + shared proto0 and SS" '[ "$(printf "%s" "$OUT" | jq -c ".data.traffic[\"$B1\"] | [.wireguard.sent, .proto0.sent, .[\"outline-ss\"].sent]")" = "[\"6\",\"8\",\"4\"]" ]'
ok "member: stale own last-seen does not win" '[ "$(printf "%s" "$OUT" | jq -r ".data[\"last-seen\"][\"$B1\"].proto0.timestamp")" = 1796830000 ]'
ok "member: endpoints from the shared process" '[ "$(printf "%s" "$OUT" | jq -r ".data.endpoints[\"$B1\"].proto0.subnet")" = 198.51.100.0/24 ]'
ok "host cut drops the member" '[ "$(cut_stats "$HS" "$HS" "$(jq -nc --arg a "$A1" "[\$a]")" host | jq -r ".data[\"last-seen\"] | keys | join(\" \")")" = "$A1" ]'
ok "host keeps its WireGuard and proto0" '[ "$(cut_stats "$HS" "$HS" "$(jq -nc --arg a "$A1" "[\$a]")" host | jq -c ".data.traffic[\"$A1\"] | keys")" = "[\"proto0\",\"wireguard\"]" ]'

echo "== wg-mng copy"
ok "wg-mng copy parses" 'bash -n "$D/wg-mng.sh"'
ok "wg-mng diff is only the two hooks" '[ "$(grep -c "^+[^+]" "$D/wg-mng-one-xray.patch")" = 7 ]'

echo "== $fails failed"
[ "$fails" -eq 0 ]
