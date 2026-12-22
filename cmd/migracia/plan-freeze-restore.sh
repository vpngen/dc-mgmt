#!/bin/sh
# plan-freeze-restore.sh -- build the list for restore-freeze-batch.sh from a domains-status.sh table: every RESTORE
# brigade (main on a dead Hostkey server), biggest first, spread over empty pairs of one control /24, at most
# PER brigades per pair, the two public /24s of the server taken in turn. Read-only: prints the chosen pairs and
# writes the plan; activating the pairs and the restore itself are separate steps.
#
# Run as root on the head node:
#   sh plan-freeze-restore.sh <status.tsv> <control /24> <pairs> <per pair> [skip controls] > restore.plan
#   e.g. sh plan-freeze-restore.sh /root/discours-20261211/status.tsv 10.30.6.0/24 16 3 "10.30.6.4 10.30.6.20"
# Plan line: <brigade_id> <base32> <domain> <old address> <freeze net> <target control>  (restore-freeze-batch.sh)
# The freeze net is always the /24 of the main address; a brigade missing there stops the plan.
# A pair is skipped when it holds any brigade, is in the skip list, or its addresses straddle two /24s.
set -eu
ST=${1:?status.tsv}; NET=${2:?control /24}; NP=${3:?pairs}; PER=${4:?per pair}; SKIP=${5:-}
FZ=${FZ:-/vg-snapshots/freeze-hostkey-20261123}
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT INT TERM
sudo -u vgmigr psql -d vgrealm -X -q -At -F' ' -c "
SELECT host(p.control_ip), host(min(e.endpoint_ipv4)), host(max(e.endpoint_ipv4)),
       (SELECT count(*) FROM brigades.brigades b WHERE b.pair_id = p.pair_id),
       network(set_masklen(min(e.endpoint_ipv4), 24)) = network(set_masklen(max(e.endpoint_ipv4), 24))
FROM pairs.pairs p JOIN pairs.pairs_endpoints_ipv4 e ON e.pair_id = p.pair_id
WHERE p.control_ip <<= '${NET}' GROUP BY p.pair_id, p.control_ip ORDER BY p.control_ip" > "$W/pairs.txt"
for d in "${FZ}"/periodic-hourly-*; do
	f=$(find "$d" -name '*.json' -size +100k 2>/dev/null | sort | tail -n 1)
	[ -n "$f" ] && jq -r --arg n "${d##*/periodic-hourly-}" '.snaps[]?.brigade_id + " " + $n' "$f"
done > "$W/fz.txt"
python3 -I - "$ST" "$W/pairs.txt" "$W/fz.txt" "$NP" "$PER" "$SKIP" <<'EOPY'
import base64, sys, uuid, ipaddress
st, pf, ff, np, per, skip = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5]), sys.argv[6].split()
fz = {}
for l in open(ff):
    p = l.split()
    if len(p) == 2: fz.setdefault(p[0], set()).add(p[1])
byn = {}
for l in open(pf):
    c, lo, hi, nb, same = l.split()
    ok = nb == "0" and same == "t" and c not in skip
    sys.stderr.write("pair %-13s %s-%s brigades %s one_24=%s %s\n" % (c, lo, hi, nb, same, "use" if ok else "skip"))
    if ok: byn.setdefault(str(ipaddress.ip_network(lo + "/24", strict=False)), []).append(c)
lists = list(byn.values()); pairs = []
while len(pairs) < np and any(lists):
    for L in lists:
        if L and len(pairs) < np: pairs.append(L.pop(0))
rows = []
for l in open(st):
    f = l.rstrip("\n").split("\t")
    if f[0] != "RESTORE": continue
    rows.append((int(f[5]), f[1], f[4], f[10]))
rows.sort(reverse=True)
if len(rows) > len(pairs) * per:
    sys.exit("[-] %d brigades > %d pairs x %d" % (len(rows), len(pairs), per))
out = []  # printed only when every brigade passed: a stop must not leave a partial plan behind
for i, (act, dom, ip, bid) in enumerate(rows):
    h = base64.b32encode(uuid.UUID(bid).bytes).decode().rstrip("=")
    # the snapshot of the MAIN copy: the freeze dir of the main address's /24 (a parked copy elsewhere has an
    # older snapshot of its own; restoring that would lose the keys issued after it was parked)
    net = ip.rsplit(".", 1)[0] + ".0"
    if net not in fz.get(h, set()):
        sys.exit("[-] %s %s: no snapshot in %s (found in: %s)" % (dom, bid, net, " ".join(sorted(fz.get(h, []))) or "none"))
    if len(fz[h]) > 1: sys.stderr.write("[i] %s also in %s, using %s\n" % (dom, " ".join(sorted(fz[h] - {net})), net))
    out.append(" ".join([bid, h, dom, ip, net, pairs[i % len(pairs)]]))
print("\n".join(out))
sys.stderr.write("[i] %d brigades on %d pairs: %s\n" % (len(rows), len(pairs), " ".join(pairs)))
EOPY
