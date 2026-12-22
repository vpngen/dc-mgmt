#!/bin/sh
# lab-ssxray-keydesk.sh -- lab only (shared-IP / xray-only work, context/XRAY-P0-PLAN.md §5c).
# Adds two routing rules to the slot's running xray so the brigadier's Outline key, served by the test
# shadowsocks_aead inbound, reaches the keydesk the way Outline does it: by destination IP of vpn.works
# (Outline rewrites <vpn.works A>:80/443 -> 100.125.255.255:8080/8443; no DNS involved).
# API only, nothing on disk changes; rules are replaced as a whole (as wg-mng does), idempotent.
# Run through ssh as root on the endpoint:  ssh ... 'sudo sh -s -- wg0' < lab-ssxray-keydesk.sh
n=${1:-wg0}; cfg=/opt/xray-$n/config.json; A="ip netns exec ns$n"
yaml=/opt/outline-ss-$n/outline-ss-server.config
# brigadier = user of the VLESS keydesk80 rule (standard base64); the SS email in the test inbound is
# the Outline id (url-safe base64) -> translate and pick the exact id string from the Outline YAML
vb=$(jq -r '[.routing.rules[] | select(.outboundTag == "keydesk80") | .user[0]] | first // empty' "$cfg")
cand=$(printf %s "$vb" | tr '+/' '-_'); cand=${cand%%=*}
brig=$(awk '/^  - id:/ {print $3}' "$yaml" | grep -F -- "$cand" | head -n 1)
[ -n "$brig" ] || brig=$(awk '/^  - id:/ {print $3; exit}' "$yaml")
kd=$(dig +short @1.1.1.1 vpn.works | grep -E '^[0-9]' | head -n 1); kd=${kd:-167.235.19.231}
echo "$n brigadier vless $(printf %s "$vb" | cut -c1-6)… ss $(printf %s "$brig" | cut -c1-6)… keydesk ip $kd"
jq --arg u "$brig" --arg ip "$kd" '{"routing": {"rules": ([.routing.rules[]] + [
  {"type":"field","inboundTag":["shadowsocks_aead"],"user":[$u],"ip":[$ip],"port":"80","network":"tcp","outboundTag":"keydesk80","tag":"ss_keydesk80"},
  {"type":"field","inboundTag":["shadowsocks_aead"],"user":[$u],"ip":[$ip],"port":"443","network":"tcp","outboundTag":"keydesk443","tag":"ss_keydesk443"}])}}' "$cfg" > /tmp/rules-$n.json
$A /usr/sbin/xray api rmrules -s 127.0.0.1:10444 ss_keydesk80 ss_keydesk443 >/dev/null 2>&1
$A /usr/sbin/xray api adrules -s 127.0.0.1:10444 /tmp/rules-$n.json && echo "rules added"
rm -f /tmp/rules-$n.json; exit 0
