# xray-sharediv-rollout.sh -- put our xray build p0-ratelimit-sharediv (one Shadowsocks replay filter per xray process
# instead of one ~3.5 MB filter per SS user; ivCheck stays ON) on an endpoint and restart its xray-only slots onto it.
# Build + patch + tests: ~/Projects/vpngen/xray-p0/build-sharediv (Mac), memory xray-ss-ivcheck-memory.
#
# Run as root on the head node; the new binary must be /root/xray-sharediv/xray (sha256 9ebfaded...).
#   sh xray-sharediv-rollout.sh list <ep>               per slot: build running (old/NEW), RSS, SS keys; changes nothing
#   sh xray-sharediv-rollout.sh stage <ep>              copy the binary to <ep>, check it (version, run -test on every
#                                                       xray-only config), keep the old one as /opt/xray-p0/xray.bak-p0,
#                                                       move the new one into place. Running xray keep the old binary
#                                                       in memory until their next restart.
#   sh xray-sharediv-rollout.sh restart <ep> wgN [...]  restart those slots one by one onto the new binary
#   sh xray-sharediv-rollout.sh restart <ep> all        every xray-only slot of <ep> still on the old binary
#   sh xray-sharediv-rollout.sh revert <ep>             old binary back into place; then `restart` the NEW slots
# A restart = a few seconds of reconnects for that brigade (VLESS and SS). Per slot it checks: xray active, SS listening,
# Reality dest unchanged or www.google.com:443, the process runs the new build; STOP at the first slot that fails.
# "SS listening" counts only XRAY's listeners: 16.12 10.30.5.25 wg3 (cp.wrysalvia.com) had Outline holding the SS port,
# xray failed to bind (start-limit-hit), and the old check counted Outline's two listeners as OK.
# PAUSE (default 30) seconds between slots, SETTLE (20) seconds before RSS is read after a restart.
# Network: one ssh per call to the endpoint (internal 10.30.x); nothing else.
set -u
MODE=${1:?list|stage|restart|revert}; EP=${2:?endpoint address}; shift 2
NEW=/root/xray-sharediv/xray; NEWH=9ebfaded; OLDH=70880605
PAUSE=${PAUSE:-30}; SETTLE=${SETTLE:-20}
P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
case "$EP" in 10.30.*) ;; *) echo "STOP: $EP is not an internal endpoint address"; exit 1 ;; esac

# shared shell functions for the endpoint side
FN='X=/opt/xray-p0/xray
pid() { for p in $(pgrep -x xray); do tr "\0" " " < /proc/$p/cmdline | grep -q "/opt/xray-$1/" && { echo $p; return; }; done; }
build() { p=$(pid $1); [ -n "$p" ] || { echo none; return; }; h=$(sha256sum /proc/$p/exe | cut -c1-8); case $h in '"$NEWH"') echo NEW ;; '"$OLDH"') echo old ;; *) echo "other:$h" ;; esac; }
rss() { p=$(pid $1); [ -n "$p" ] && awk "/^VmRSS/ {printf \"%d\", \$2 / 1024}" /proc/$p/status || echo 0; }
keys() { jq "[.inbounds[] | select(.protocol == \"shadowsocks\") | .settings.clients[]] | length" /opt/xray-$1/config.json 2>/dev/null || echo "?"; }
dest() { jq -r "[.inbounds[] | select(.protocol == \"vless\") | .streamSettings.realitySettings.dest][0] // \"-\"" /opt/xray-$1/config.json 2>/dev/null; }
lis() { slot-xray-only status $1 2>/dev/null | head -n 1 | sed "s/.*listen=//" | tr " " "\n" | grep -c "/xray\$"; }
slots() { for m in /opt/xray-wg*/xray-only; do [ -f "$m" ] && basename "$(dirname "$m")" | sed "s/^xray-//"; done | sort -V; }'

case "$MODE" in
list)
	ssh $P "ubuntu@$EP" 'sudo sh -s' <<EOS
$FN
echo "binary on disk: \$(sha256sum \$X | cut -c1-8), backup: \$(sha256sum \$X.bak-p0 2>/dev/null | cut -c1-8)"
for n in \$(slots); do echo "\$n build=\$(build \$n) rss_mb=\$(rss \$n) ss_keys=\$(keys \$n) xray=\$(systemctl is-active xray-ns@\$n)"; done
EOS
	;;
stage)
	[ "$(sha256sum "$NEW" | cut -c1-8)" = "$NEWH" ] || { echo "STOP: $NEW is not $NEWH"; exit 1; }
	ssh $P "ubuntu@$EP" 'sudo sh -c "umask 022; cat > /opt/xray-p0/xray.new"' < "$NEW" || { echo "STOP: copy failed"; exit 1; }
	ssh $P "ubuntu@$EP" 'sudo sh -s' <<EOS
$FN
N=\$X.new
[ "\$(sha256sum \$N | cut -c1-8)" = $NEWH ] || { echo "STOP: copied file is not $NEWH"; rm -f \$N; exit 1; }
chmod 0755 \$N
\$N version | head -n 1 | grep -q sharediv || { echo "STOP: \$N version does not say sharediv"; exit 1; }
bad=0; for n in \$(slots); do \$N run -test -config /opt/xray-\$n/config.json > /dev/null 2>&1 || { echo "run -test FAILED on \$n"; bad=1; }; done
[ \$bad = 0 ] || { echo "STOP: a config does not load with the new build; old binary untouched"; rm -f \$N; exit 1; }
echo "[ok] run -test passed on \$(slots | wc -l) slot configs"
[ -e \$X.bak-p0 ] || cp -a \$X \$X.bak-p0
setcap CAP_NET_BIND_SERVICE=+eip \$N
mv -f \$N \$X
echo "[ok] staged: on disk \$(sha256sum \$X | cut -c1-8), backup \$(sha256sum \$X.bak-p0 | cut -c1-8); running xray unchanged until restarted"
EOS
	;;
revert)
	ssh $P "ubuntu@$EP" 'sudo sh -s' <<EOS
$FN
[ -s \$X.bak-p0 ] || { echo "STOP: no \$X.bak-p0"; exit 1; }
cp -a \$X.bak-p0 \$X.rev && setcap CAP_NET_BIND_SERVICE=+eip \$X.rev && mv -f \$X.rev \$X
echo "[ok] on disk now \$(sha256sum \$X | cut -c1-8); slots still on the new build (restart them): \$(for n in \$(slots); do [ "\$(build \$n)" = NEW ] && printf '%s ' \$n; done)"
EOS
	;;
restart)
	[ $# -ge 1 ] || { echo "name the slots or all"; exit 1; }
	if [ "$1" = all ]; then
		set -- $(ssh -n $P "ubuntu@$EP" "sudo sh -c '$FN
for n in \$(slots); do [ \"\$(build \$n)\" = old ] && echo \$n; done'")
		echo "slots on the old build: $#"
	fi
	first=1
	for n in "$@"; do
		[ $first = 1 ] || sleep "$PAUSE"; first=0
		R=$(ssh $P "ubuntu@$EP" "sudo sh -s -- $n $SETTLE" 2>&1 <<EOS
$FN
n=\$1; S=\$2
[ -f /opt/xray-\$n/xray-only ] || { echo "SKIP not xray-only"; exit 0; }
[ "\$(sha256sum \$X | cut -c1-8)" = $NEWH ] || { echo "FAIL binary on disk is not the new build - stage first"; exit 0; }
r0=\$(rss \$n); d0=\$(dest \$n)
systemctl restart xray-ns@\$n
i=0; while [ \$i -lt 15 ]; do systemctl is-active -q xray-ns@\$n && [ "\$(lis \$n)" -gt 0 ] && break; sleep 1; i=\$((i + 1)); done
sleep \$S
d1=\$(dest \$n); b=\$(build \$n); a=\$(systemctl is-active xray-ns@\$n); l=\$(lis \$n)
v=OK
[ "\$a" = active ] || v=FAIL
[ "\$l" -gt 0 ] || v=FAIL
[ "\$b" = NEW ] || v=FAIL
[ "\$d0" = "\$d1" ] || [ "\$d1" = www.google.com:443 ] || v=DEST
echo "\$v xray=\$a listen=\$l build=\$b rss_mb=\$r0->\$(rss \$n) ss_keys=\$(keys \$n) dest=\$d1 up_after=\${i}s"
EOS
)
		echo "$(date -u +%T) $EP $n: $R"
		case "$R" in
		OK*|SKIP*) ;;
		*) echo "STOP at $n - look before going on (revert: sh $0 revert $EP, then restart the NEW slots)"; exit 1 ;;
		esac
	done
	;;
*) echo "list|stage|restart|revert"; exit 1 ;;
esac
