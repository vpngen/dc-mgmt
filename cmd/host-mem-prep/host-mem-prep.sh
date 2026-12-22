#!/bin/sh
# host-mem-prep.sh -- memory safety on an incus xray-only VPN host, before brigades land (lesson of server 5, 10-11.12):
#   1. zram swap that survives a reboot (own unit vg-zram.service) + vm.swappiness (/etc/sysctl.d/90-vg-mem.conf);
#      (udevadm settle after modprobe: on server07 22.12 a fresh zram0 was still held by udev -> "failed to reset: busy")
#   2. swap allowed inside the containers: incus leaves memory.swap.max=0 (and `incus config set
#      limits.memory.swap=true` resets it to 0 again), so a small timer vg-ct-swap keeps it at max;
#   3. endpoint containers (*-ep-*) limits.memory raised to EP_MEM (16 big brigades do not fit in 4 GiB);
#   4. a memory ceiling for every xray of every slot: /etc/systemd/system/xray-ns@.service.d/70-memory.conf in each
#      endpoint container (GOMEMLIMIT 800MiB, MemoryHigh 1200M, MemoryMax 1600M; Restart=always is already there).
#      Takes effect when each xray next starts; nothing is restarted here.
# Run as root on the host:
#   sh host-mem-prep.sh check     state only, changes nothing
#   sh host-mem-prep.sh apply     all four (idempotent: what is already there is left alone)
#   sh host-mem-prep.sh off       undo: swapoff+remove zram unit, remove the timer, limits back to OLD_EP_MEM,
#                                 remove the 70-memory.conf files (running xray keep their limits until restart)
set -eu
MODE=${1:-check}
ZRAM_SIZE=${ZRAM_SIZE:-32G}; ZRAM_ALG=${ZRAM_ALG:-lz4}; SWAPPINESS=${SWAPPINESS:-150}
EP_MEM=${EP_MEM:-8GiB}; OLD_EP_MEM=${OLD_EP_MEM:-4GiB}
DROPIN='[Service]
Environment=GOMEMLIMIT=800MiB
MemoryHigh=1200M
MemoryMax=1600M'
[ "$(id -u)" = 0 ] || { echo "[-] run as root"; exit 1; }
eps() { incus list -c n --format csv | grep -- '-ep-'; }

state() {
	echo "host: $(free -g | awk '/^Mem:/ {print $2 " GB total, " $7 " GB available"}'), swappiness $(cat /proc/sys/vm/swappiness)"
	echo "swap: $(swapon --show=NAME,SIZE,PRIO --noheadings | tr '\n' ';')"
	echo "units: vg-zram $(systemctl is-enabled vg-zram.service 2>/dev/null || echo absent), vg-ct-swap.timer $(systemctl is-active vg-ct-swap.timer 2>/dev/null || echo absent)"
	echo "container memory.swap.max: $(cat /sys/fs/cgroup/lxc.payload.*/memory.swap.max 2>/dev/null | sort | uniq -c | tr '\n' ';')"
	echo "ep limits.memory: $(for c in $(eps); do incus config get "$c" limits.memory; done | sort | uniq -c | tr '\n' ';')"
	echo "ep with 70-memory.conf: $(for c in $(eps); do incus exec "$c" -- test -f /etc/systemd/system/xray-ns@.service.d/70-memory.conf && echo "$c"; done | wc -l) of $(eps | wc -l)"
}

case "${MODE}" in
check) state ;;
apply)
	# 1. zram + swappiness
	cat > /etc/systemd/system/vg-zram.service <<EOU
[Unit]
Description=zram swap for VPN containers (host-mem-prep)
After=local-fs.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'modprobe zram && udevadm settle && D=\$\$(zramctl --find --size ${ZRAM_SIZE} --algorithm ${ZRAM_ALG}) && mkswap -q \$\$D && swapon -p 100 \$\$D && echo \$\$D > /run/vg-zram.dev'
ExecStop=/bin/sh -c 'D=\$\$(cat /run/vg-zram.dev) && swapoff \$\$D && zramctl --reset \$\$D'
[Install]
WantedBy=multi-user.target
EOU
	echo "vm.swappiness = ${SWAPPINESS}" > /etc/sysctl.d/90-vg-mem.conf
	sysctl -q -p /etc/sysctl.d/90-vg-mem.conf
	systemctl daemon-reload
	[ -s /run/vg-zram.dev ] || systemctl enable --now vg-zram.service
	# 2. container swap keeper
	cat > /etc/systemd/system/vg-ct-swap.service <<'EOU'
[Unit]
Description=allow swap in incus containers (memory.swap.max 0 -> max)
[Service]
Type=oneshot
ExecStart=/bin/sh -c 'for f in /sys/fs/cgroup/lxc.payload.*/memory.swap.max; do [ "$$(cat $$f)" = 0 ] && echo max > $$f; done; true'
EOU
	cat > /etc/systemd/system/vg-ct-swap.timer <<'EOU'
[Unit]
Description=allow swap in incus containers every 2 min (host-mem-prep)
[Timer]
OnBootSec=1min
OnUnitActiveSec=2min
[Install]
WantedBy=timers.target
EOU
	systemctl daemon-reload; systemctl enable --now vg-ct-swap.timer; systemctl start vg-ct-swap.service
	# 3 + 4. endpoint containers
	T=$(mktemp); printf '%s\n' "${DROPIN}" > "$T"
	for c in $(eps); do
		[ "$(incus config get "$c" limits.memory)" = "${EP_MEM}" ] || incus config set "$c" limits.memory "${EP_MEM}"
		if ! incus exec "$c" -- test -f /etc/systemd/system/xray-ns@.service.d/70-memory.conf; then
			incus exec "$c" -- mkdir -p /etc/systemd/system/xray-ns@.service.d
			incus file push "$T" "$c/etc/systemd/system/xray-ns@.service.d/70-memory.conf"
			incus exec "$c" -- systemctl daemon-reload
		fi
	done
	rm -f "$T"
	systemctl start vg-ct-swap.service
	state ;;
off)
	for c in $(eps); do
		incus exec "$c" -- sh -c 'rm -f /etc/systemd/system/xray-ns@.service.d/70-memory.conf && systemctl daemon-reload'
		incus config set "$c" limits.memory "${OLD_EP_MEM}"
	done
	systemctl disable --now vg-ct-swap.timer 2>/dev/null || true
	rm -f /etc/systemd/system/vg-ct-swap.timer /etc/systemd/system/vg-ct-swap.service
	systemctl disable --now vg-zram.service 2>/dev/null || true
	rm -f /etc/systemd/system/vg-zram.service /etc/sysctl.d/90-vg-mem.conf /run/vg-zram.dev
	systemctl daemon-reload
	state ;;
*) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
