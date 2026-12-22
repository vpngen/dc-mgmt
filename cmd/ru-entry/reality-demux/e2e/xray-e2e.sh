#!/bin/sh
# xray-e2e.sh -- end-to-end check of reality-demux with the real Xray-core, everything on 127.0.0.1.
#
#   two Xray REALITY servers (keys 1 and 2)  <-  reality-demux :20000  <-  three Xray clients (key 1, key 2, a key
#   nobody has) -> curl through each client's socks port to a local http server.
# Expect: client 1 and 2 fetch the page (demuxer counts b1 and b2), client 3 fails and is counted as fallback.
#
# Usage (from the module directory): sh e2e/xray-e2e.sh /path/to/xray     (use Xray-core v25.5.16, as on the endpoints)
# Needs go, curl, nc, python3. Starts only its own processes and stops them by PID. Nothing leaves 127.0.0.1.
set -eu
XRAY=${1:?usage: xray-e2e.sh /path/to/xray}
HERE=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d)
PIDS=""
cleanup() { for p in ${PIDS}; do kill "${p}" 2>/dev/null || true; done; rm -rf "${W}"; }
trap cleanup EXIT
N=0
start() { N=$((N + 1)); "$@" > "${W}/p${N}.log" 2>&1 & PIDS="${PIDS} $!"; }
wait_port() { for i in $(seq 50); do nc -z 127.0.0.1 "$1" 2>/dev/null && return 0; sleep 0.2; done; echo "port $1 never opened"; exit 1; }

"${XRAY}" version | head -n 1
keys() { "${XRAY}" x25519 > "${W}/k$1"; sed -n 's/^Private key: //p' "${W}/k$1" > "${W}/priv$1"; sed -n 's/^Public key: //p' "${W}/k$1" > "${W}/pub$1"; }
keys 1; keys 2; keys 3
UUID=$("${XRAY}" uuid)
(cd "${HERE}" && go build -o "${W}/reality-demux" .)

mkdir -p "${W}/www" && echo e2e-ok > "${W}/www/index.html"
start python3 -m http.server 20080 --bind 127.0.0.1 --directory "${W}/www"
(cd "${HERE}/e2e" && go build -o "${W}/tlsdest" tlsdest.go)
start "${W}/tlsdest" 127.0.0.1:20443

for n in 1 2; do
	cat > "${W}/server${n}.json" <<EOF
{"log": {"loglevel": "warning"},
 "inbounds": [{"listen": "127.0.0.1", "port": 2000${n}, "protocol": "vless",
   "settings": {"clients": [{"id": "${UUID}", "flow": "xtls-rprx-vision"}], "decryption": "none"},
   "streamSettings": {"network": "tcp", "security": "reality",
     "realitySettings": {"dest": "127.0.0.1:20443", "serverNames": ["www.example.com"],
       "privateKey": "$(cat "${W}/priv${n}")", "shortIds": ["ab"]}}}],
 "outbounds": [{"protocol": "freedom"}]}
EOF
	start "${XRAY}" run -c "${W}/server${n}.json"
done
for n in 1 2 3; do
	cat > "${W}/client${n}.json" <<EOF
{"log": {"loglevel": "warning"},
 "inbounds": [{"listen": "127.0.0.1", "port": 2108${n}, "protocol": "socks", "settings": {"udp": false}}],
 "outbounds": [{"protocol": "vless",
   "settings": {"vnext": [{"address": "127.0.0.1", "port": 20000,
     "users": [{"id": "${UUID}", "flow": "xtls-rprx-vision", "encryption": "none"}]}]},
   "streamSettings": {"network": "tcp", "security": "reality",
     "realitySettings": {"serverName": "www.example.com", "fingerprint": "chrome",
       "publicKey": "$(cat "${W}/pub${n}")", "shortId": "ab"}}}]}
EOF
	start "${XRAY}" run -c "${W}/client${n}.json"
done
printf 'b1 %s ab 127.0.0.1:20001\nb2 %s ab 127.0.0.1:20002\n' "$(cat "${W}/priv1")" "$(cat "${W}/priv2")" > "${W}/brigades.conf"
chmod 600 "${W}/brigades.conf"
"${W}/reality-demux" -listen 127.0.0.1:20000 -config "${W}/brigades.conf" -fallback 127.0.0.1:20443 -stats-interval 3s > "${W}/demux.log" 2>&1 &
PIDS="${PIDS} $!"
for p in 20080 20443 20001 20002 21081 21082 21083 20000; do wait_port "${p}"; done

rc=0
for n in 1 2; do
	r=$(curl -s -m 10 --socks5-hostname 127.0.0.1:2108${n} http://127.0.0.1:20080/ || true)
	if [ "${r}" = e2e-ok ]; then echo "PASS client ${n} (key ${n}) through the demuxer"; else echo "FAIL client ${n}: got '${r}'"; rc=1; fi
done
r=$(curl -s -m 10 --socks5-hostname 127.0.0.1:21083 http://127.0.0.1:20080/ || true)
if [ "${r}" = e2e-ok ]; then echo "FAIL client 3 (unknown key) got through"; rc=1; else echo "PASS client 3 (unknown key) refused"; fi
sleep 4
line=$(grep 'matched:' "${W}/demux.log" | head -n 1)
echo "demuxer: ${line}"
echo "${line}" | grep -q 'b1=[1-9]' && echo "${line}" | grep -q 'b2=[1-9]' && echo "${line}" | grep -q 'fallback=[1-9]' \
	&& echo "PASS counters: b1, b2 and fallback all seen" || { echo "FAIL counters"; rc=1; }
exit "${rc}"
