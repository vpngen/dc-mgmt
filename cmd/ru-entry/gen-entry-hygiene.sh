#!/bin/sh
# gen-entry-hygiene.sh -- base profile of a Russian entry for Generator brigades (Kostya's ru-entries-generator.md,
# part 1 step 2 + part 4 "Гигиена российского узла" + "Доступы"). Run as root ON THE ENTRY.
#
#   sh gen-entry-hygiene.sh -n     show what would change, change nothing
#   sh gen-entry-hygiene.sh -y     apply (backups first, in /root/gen-entry-bak-<UTC time>/)
#
# What -y does, in order (each step is skipped when already in place):
#   1. root keys: adds Kostya's and Oleg K's keys from iedn-ops people.yml (yours stays)
#   2. sshd: NEW file /etc/ssh/sshd_config.d/00-gen-entry.conf (key only, no password; sorts before the image's
#      50-cloud-init.conf, and sshd takes the FIRST value it reads); sshd -t, then reload (open sessions stay)
#   3. packages: conntrack (diagnostics) and zram-tools
#   4. swap: zram (zstd, 50 %) instead of the disk /swapfile; the fstab line is commented out, the file removed
#   5. memory dumps off: apport disabled, kernel.core_pattern=|/bin/false in a NEW sysctl file
#   6. marker /etc/iedn/ru-node (Kostya's RU-node marker: no user addresses on disk)
# Not here: full upgrade + reboot, kernel profile (iedn-ops/infra/node-tuning), nft relay - separate steps.
# Rollback: cp the backups back, rm /etc/ssh/sshd_config.d/00-gen-entry.conf /etc/sysctl.d/90-gen-nocore.conf,
#   systemctl reload ssh; swap/apport by hand (the original fstab is in the backup).
set -eu
MODE=${1:-}; case "${MODE}" in -n|-y) ;; *) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;; esac
[ "$(id -u)" = 0 ] || { echo "[-] run as root"; exit 1; }
KOSTYA='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAzaBWWGrTeBdGRP7iiuS+pMwoQcn/woH1y0sy/vnt9V kostya@iedn 2026-07'
OLEGK='ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBDHhgbCWeRSAxDZHbBoGfJ+rh71CJmQx/K9RT6IMXrEjczKN8fHXAZ0JudvYsPq8qrrpW9vst+is+OI6G+9JSMc= olegk@iedn'
AK=/root/.ssh/authorized_keys; SSHD=/etc/ssh/sshd_config.d/00-gen-entry.conf; NOCORE=/etc/sysctl.d/90-gen-nocore.conf
BAK=/root/gen-entry-bak-$(date -u +%Y%m%d-%H%M%S)
say() { echo "[${MODE}] $*"; }
run() { if [ "${MODE}" = -y ]; then "$@"; else say "would run: $*"; fi; }

if [ "${MODE}" = -y ]; then
	mkdir -p "${BAK}"; chmod 700 "${BAK}"
	cp -a "${AK}" /etc/fstab "${BAK}/" 2>/dev/null || true
	cp -a /etc/ssh/sshd_config.d "${BAK}/sshd_config.d"
	[ -f /etc/default/zramswap ] && cp -a /etc/default/zramswap "${BAK}/" || true
	say "backups in ${BAK}"
fi

# 1. keys
for k in "${KOSTYA}" "${OLEGK}"; do
	body=$(echo "$k" | awk '{print $2}')
	if grep -qF "${body}" "${AK}"; then say "key $(echo "$k" | awk '{print $3}') already present"
	elif [ "${MODE}" = -y ]; then echo "$k" >> "${AK}"; say "key $(echo "$k" | awk '{print $3}') added"
	else say "would add key $(echo "$k" | awk '{print $3}')"; fi
done

# 2. sshd
WANT='PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password'
if [ -f "${SSHD}" ] && [ "$(cat "${SSHD}")" = "${WANT}" ]; then say "sshd drop-in already in place"
elif [ "${MODE}" = -y ]; then
	printf '%s\n' "${WANT}" > "${SSHD}"; chmod 644 "${SSHD}"
	if sshd -t; then systemctl reload ssh; say "sshd: key only (reloaded)"
	else rm -f "${SSHD}"; echo "[-] sshd -t failed, drop-in removed, nothing reloaded"; exit 1; fi
else say "would write ${SSHD}: $(echo "${WANT}" | paste -sd';' -)"; fi

# 3. packages
miss=""; for p in conntrack zram-tools; do dpkg -s "$p" >/dev/null 2>&1 || miss="${miss} $p"; done
if [ -n "${miss}" ]; then run env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get install -y --no-install-recommends ${miss}
else say "conntrack and zram-tools installed"; fi

# 4. swap
if [ "${MODE}" = -y ]; then
	printf 'ALGO=zstd\nPERCENT=50\n' > /etc/default/zramswap
	systemctl enable zramswap >/dev/null 2>&1 || true; systemctl restart zramswap
	if swapon --show=NAME --noheadings | grep -qx /swapfile; then swapoff /swapfile; fi
	sed -i 's|^\(/swapfile[[:space:]].*\)$|# gen-entry: disk swap off, zram instead\n# \1|' /etc/fstab
	rm -f /swapfile
	say "swap now: $(swapon --show=NAME,TYPE,SIZE --noheadings | paste -sd';' -)"
else say "would set zram (zstd, 50 %) and remove /swapfile (now: $(swapon --show=NAME,SIZE --noheadings | paste -sd';' -))"; fi

# 5. dumps
if [ "${MODE}" = -y ]; then
	systemctl disable --now apport >/dev/null 2>&1 || true
	echo 'kernel.core_pattern = |/bin/false' > "${NOCORE}"; sysctl -q -p "${NOCORE}"
	say "core_pattern: $(sysctl -n kernel.core_pattern), apport: $(systemctl is-enabled apport 2>&1)"
else say "would disable apport and set kernel.core_pattern=|/bin/false (now: $(sysctl -n kernel.core_pattern | cut -c1-30)...)"; fi

# 6. marker
if [ -f /etc/iedn/ru-node ]; then say "marker present"; else run sh -c 'mkdir -p /etc/iedn && date -u +%F > /etc/iedn/ru-node'; fi
say "done"
