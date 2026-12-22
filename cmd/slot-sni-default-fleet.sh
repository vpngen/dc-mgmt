#!/bin/sh
# slot-sni-default-fleet.sh -- slot-sni-default on many endpoints: install, prep, fix every slot that NEEDS it (F36).
#
# Run as vgadmin on the head node, inside screen; needs the tool at /tmp/slot-sni-default.sh:
#   sh slot-sni-default-fleet.sh status <eps-file>          read-only: ok/needs/skip/branch A per endpoint
#   sh slot-sni-default-fleet.sh apply  <eps-file> [P]      install + prep + apply, P endpoints at once (8)
# <eps-file>: one endpoint address per line. Slots on one endpoint go one after another (a branch-A slot
# restarts its xray: VLESS reconnects for a few seconds); shared addresses are skipped by the tool.
# One line per endpoint, kept in ~/sni-fleet-<mode>-<UTC stamp>.txt, then a TOTAL.
# Per-slot logs stay on the endpoint: /tmp/sni-apply.wgN.log.
TOOL=/tmp/slot-sni-default.sh
KEY=${KEY:-"${HOME}/.ssh/id_ecdsa.preprod"}
SSHO="-o BatchMode=yes -o ConnectTimeout=5 -i ${KEY}"

one() { # $1 = mode, $2 = endpoint
	ep=$2
	if ! ssh ${SSHO} "ubuntu@$ep" 'sudo tee /usr/local/sbin/slot-sni-default >/dev/null && sudo chmod 0755 /usr/local/sbin/slot-sni-default' < "$TOOL"; then
		echo "$ep UNREACHABLE"; return
	fi
	if [ "$1" = apply ]; then
		ssh -n ${SSHO} "ubuntu@$ep" 'sudo slot-sni-default prep >/dev/null; f=""; for s in $(sudo slot-sni-default status | awk "/ NEEDS\$/{print \$1}"); do sudo slot-sni-default apply $s >/tmp/sni-apply.$s.log 2>&1 || f="$f $s"; done; st=$(sudo slot-sni-default status); echo "ok=$(echo "$st" | grep -c " OK$") needs=$(echo "$st" | grep -c " NEEDS$") skip=$(echo "$st" | grep -c " SKIP(") branchA=$(echo "$st" | grep -c "dest=100.124.255.255:443") fail=${f:-none} timer=$(systemctl is-active slot-sni-default.timer)"' | sed "s/^/$ep /"
	else
		ssh -n ${SSHO} "ubuntu@$ep" 'st=$(sudo slot-sni-default status); echo "ok=$(echo "$st" | grep -c " OK$") needs=$(echo "$st" | grep -c " NEEDS$") skip=$(echo "$st" | grep -c " SKIP(") branchA=$(echo "$st" | grep -c "dest=100.124.255.255:443")"' | sed "s/^/$ep /"
	fi
}

if [ "$1" = one ]; then one "$2" "$3"; exit 0; fi
MODE=$1; EPS=$2; P=${3:-8}
case "$MODE" in status|apply) ;; *) sed -n '2,12p' "$0"; exit 2 ;; esac
[ -s "$EPS" ] || { echo "no endpoint list: $EPS" >&2; exit 2; }
[ -s "$TOOL" ] || { echo "no $TOOL (scp cmd/slot-sni-default.sh vg-hz-head:/tmp/)" >&2; exit 2; }
OUT="${HOME}/sni-fleet-${MODE}-$(date -u +%Y%m%d-%H%M).txt"
echo "[i] $MODE on $(wc -l < "$EPS") endpoints, $P at a time -> $OUT"
xargs -P "$P" -n 1 sh "$0" one "$MODE" < "$EPS" | tee "$OUT"
awk '{for (i = 2; i <= NF; i++) {split($i, a, "="); if (a[1] ~ /^(ok|needs|skip|branchA)$/) s[a[1]] += a[2]}}
     /UNREACHABLE/ {u++} /fail=[^n]/ {f++}
     END {printf "TOTAL endpoints=%d ok=%d needs=%d skip=%d branchA=%d unreachable=%d with_fail=%d\n", NR, s["ok"], s["needs"], s["skip"], s["branchA"], u, f}' "$OUT"
