#!/bin/sh
# restored-health.sh -- is everything in place on restored brigades? Read-only, no secrets printed.
# Per brigade of a restore plan, on its endpoint slot: xray active + config valid JSON, SS port listening, nginx-ns
# state (shown only), certificate file for the domain (days left, the domain in its SAN). The certificate SERVED on 443
# is not checked here: openssl from the slot's own namespace to its own address timed out on every slot (14.12, 111 of
# 111) while the same names serve the right certificate from outside - test 443 from the Mac on a few names instead.
#
# Run as root on the head node:  sh restored-health.sh <restore.plan> > health.tsv     (summary + problems on stderr)
#   plan line: <brigade_id> <base32> <domain> <old address> <freeze net> <target control>
# Network: one ssh per endpoint (internal 10.30.x), sequential.
set -eu
PLAN=${1:?restore.plan}
P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT INT TERM
IN=$(awk 'NF >= 6 {printf "%s'\''%s'\''", (n++ ? "," : ""), $1}' "$PLAN")
[ -n "$IN" ] || { echo "[-] empty plan" >&2; exit 1; }
sudo -u vgmigr psql -d vgrealm -X -At -F"$(printf '\t')" -c "SELECT b.domain_name, host(b.endpoint_ipv4), host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.main AND b.brigade_id IN (${IN})" < /dev/null > "$W/db"
echo "[i] $(wc -l < "$W/db") brigades still main" >&2
: > "$W/live"
for c in $(cut -f3 "$W/db" | sort -u); do
	e=$(echo "$c" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')
	args=$(awk -F'\t' -v c="$c" '$3 == c {printf "%s:%s ", $2, $1}' "$W/db")
	ssh $P "ubuntu@${e}" "sudo sh -s ${args}" 2>/dev/null <<'EOS' >> "$W/live" || for a in $args; do printf '%s\t%s\tunreachable\t-\t-\t-\t-\t-\t-\t-\n' "${a#*:}" "${a%%:*}" >> "$W/live"; done
NOW=$(date +%s)
for a in "$@"; do
	IP=${a%%:*}; DOM=${a#*:}
	N=$(grep -lwF "$IP" /etc/wg-quick-ns.env.wg* 2>/dev/null | sed 's/.*\.//' | head -n 1)
	[ -n "$N" ] || { printf '%s\t%s\tnoslot\t-\t-\t-\t-\t-\t-\t-\n' "$DOM" "$IP"; continue; }
	C=/opt/xray-$N/config.json; CV=bad; [ -s "$C" ] && jq empty "$C" 2>/dev/null && CV=ok
	XR=$(systemctl is-active xray-ns@$N 2>/dev/null)
	NG=$(systemctl is-active nginx-ns@$N 2>/dev/null)
	SP=$(sed -n 's/^OUTLINE_SS_PORT=//p' /etc/wg-quick-ns.env.$N | head -n 1)
	LS=$(ip netns exec ns$N ss -lntH 2>/dev/null | awk -v p=":${SP}" '$4 ~ p"$"' | wc -l)
	F=/etc/dehydrated/certs/$DOM/fullchain.pem; FD=-; FS=-
	if [ -s "$F" ]; then
		FD=$(( ($(date -d "$(openssl x509 -enddate -noout -in "$F" | cut -d= -f2)" +%s) - NOW) / 86400 ))
		openssl x509 -noout -ext subjectAltName -in "$F" 2>/dev/null | grep -qF "DNS:$DOM" && FS=yes || FS=no
	fi
	SD=n/a
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$DOM" "$IP" "$N" "${XR:-none}/$CV" "${NG:-none}" "${SP:--}:$LS" "$FD" "$FS" "$SD" "-"
done
EOS
done
printf 'domain\tip\tslot\txray/config\tnginx\tss_port:listeners\tcert_file_days\tcert_has_domain\tserved_cert_days\tverdict\n'
awk -F'\t' 'BEGIN {OFS = "\t"}
	{v = "OK"
	 if ($3 == "noslot" || $3 == "unreachable") v = "SLOT:" $3
	 else if ($4 != "active/ok") v = "XRAY:" $4
	 else if ($6 ~ /:0$/) v = "SS_NOT_LISTENING"
	 else if ($7 == "-") v = "NO_CERT_FILE"
	 else if ($8 != "yes") v = "CERT_WRONG_NAME"
	 else if ($7 + 0 < 14) v = "CERT_EXPIRES:" $7 "d"
	 $10 = v; print}' "$W/live" | sort | tee "$W/out"
awk -F'\t' '{n++; c[$10 == "OK" ? "OK" : "PROBLEM"]++} END {printf "[=] %d checked: OK %d, PROBLEM %d\n", n, c["OK"], c["PROBLEM"]}' "$W/out" >&2
awk -F'\t' '$10 != "OK" {print "[!] " $1 " " $2 " " $3 " " $10}' "$W/out" >&2
