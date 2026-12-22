#!/bin/sh
# portmap-plan.sh -- plan the SS port map on the UFO entry: many blocked brigades behind one RU address.
#
# Why (10.12, Kostya "давай через ру сервер пустим на всю загрузку"): one entry address per brigade (all ports
# DNAT) cannot fill the node. Every brigade has its OWN random Shadowsocks port, and the key carries the
# brigade DOMAIN, so the entry can forward by (RU address, port) -> (brigade address, same port): hundreds of
# brigades per address, nothing changes on the brigade servers or in the keys. VLESS (all on 443) is not
# part of this: it needs the Reality demuxer in Europe (to be written).
#
# CHANGES NOTHING. Reads the DB (as vgmigr), one ssh per endpoint (SS port) and per control (keys on the
# domain?), writes files into OUT. Applying them is a separate, recorded step (changes/ record first).
#
# Run as root on the head node, inside screen (one ssh per node, a few minutes):
#   sh portmap-plan.sh -base /root/ru-portmap/gen-relay.nft [-limit 50] [-cap 3000] [-keep <old plan.tsv>]
#     -base   the gen-relay.nft that is live on the entry now (its catch-all rules = the address "owners")
#     -limit  brigades in the plan in total (kept ones count), default 50
#     -cap    MAU per RU address, default 3000 (0 = no cap)
#     -keep   previous plan.tsv: brigades in it keep their RU address (a changed address breaks DNS caches)
#     -srv    control networks to take blocked brigades from, default "10.30.3.0/24 10.30.21.0/24 10.30.68.0/24"
#     -addrs  RU entry addresses, default "45.9.16.51 45.9.16.59 45.9.16.66 45.9.16.76" (.50 = the node itself)
#     -min    minimum MAU of a brigade, default 1
#     -any    every main brigade of -srv, whatever the monitor says (VIP server move, 10.12); default: blocked_ru only
#     -verdict  monitor verdicts a NEW candidate may have, comma list, default blocked_ru (17.12 gen-ufo-2 second wave:
#             blocked_ru,partial)
#     -per    at most this many brigades per RU address (14.12: the DNS server, BIND 9.18.39, does not load a zone with
#             more than 100 records on one name, and reverse.domains gets one TXT per relay line - keep <= ~90; 0 = no limit)
#     -pub    public networks (CIDR list, aligned) a NEW candidate must sit in, e.g. the VIP ranges of a server that also
#             hosts ordinary brigades (67: 5.253.237.0/24 VIP, 23.230.52.0/24 not); kept brigades are not filtered
#     -only   file with one domain per line: a NEW candidate must be in it (a client's brigades spread over many
#             servers, e.g. Discours 14.12); kept brigades are not filtered
#     -old    with -keep: a kept brigade that lands on ANOTHER address keeps its old rule too (comment "pmold:"), its old
#             port stays reserved there, so clients with the old DNS answer (TTL 600) keep working; the next run without
#             -old drops the "pmold:" rules
#   PORTMAP_DATA=<dir with brigades.raw, ep.raw, ctl.raw>  skips the DB and ssh (tests, or a re-plan)
#
# Brigade = main, has a domain, monitor verdict blocked_ru on its PUBLIC address (seats: shared_seats); with -any
# every main of -srv.
# Skipped (skipped.tsv): keys carry the IP not the domain (brigade.json .endpoint_domain empty), no SS port
# found, port < 1024, port already taken on every address with room, already an owner, MAU under -min, cap.
#
# OUT = /root/ru-portmap-<UTC stamp>/:
#   plan.tsv            ru_address domain brigade_id public_address ss_port mau     (input for the next -keep)
#   gen-relay.nft       -base with the port-map rules inserted BEFORE the owners' catch-all rules
#   dns-lines.csv       domain;ru_address   for domain-generate-relay-virt-bm-hz-01.csv
#   rotate-exhausted.tsv  lines for ~vgmigr/migr-logs/rotate-exhausted.tsv (keep them out of the rotation)
#   skipped.tsv, brigades.tsv (everything collected), summary.txt
set -eu
BASE=""; LIMIT=50; CAP=3000; KEEP=""; MIN=1; ANY=0; PER=0; OLD=0; PUB=""; ONLY=""; VERD=blocked_ru
SRV="10.30.3.0/24 10.30.21.0/24 10.30.68.0/24"; ADDRS="45.9.16.51 45.9.16.59 45.9.16.66 45.9.16.76"
while [ $# -gt 0 ]; do
	case "$1" in
		-base) BASE=$2; shift 2 ;; -limit) LIMIT=$2; shift 2 ;; -cap) CAP=$2; shift 2 ;;
		-keep) KEEP=$2; shift 2 ;; -srv) SRV=$2; shift 2 ;; -addrs) ADDRS=$2; shift 2 ;; -min) MIN=$2; shift 2 ;; -any) ANY=1; shift ;;
		-per) PER=$2; shift 2 ;; -old) OLD=1; shift ;; -pub) PUB=$2; shift 2 ;; -only) ONLY=$2; shift 2 ;;
		-verdict) VERD=$2; shift 2 ;;
		*) sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
	esac
done
die() { echo "[-] $*" >&2; exit 1; }
[ -s "${BASE}" ] || die "-base: the live gen-relay.nft is required"
[ -z "${KEEP}" ] || [ -s "${KEEP}" ] || die "-keep ${KEEP}: no such file"
[ -z "${ONLY}" ] || [ -s "${ONLY}" ] || die "-only ${ONLY}: no such file"
OUT=${OUT:-/root/ru-portmap-$(date -u +%Y%m%d-%H%M)}
mkdir -p "${OUT}"
SSH_KEY=${SSH_KEY:-/home/vgadmin/.ssh/id_ecdsa.preprod}
SSHO="-i ${SSH_KEY} -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"

# owners = the catch-all rules of the live file: RU address -> brigade address
OWNERS=$(sed -n 's/.*ip daddr \([0-9.]*\) tcp dport != 22 counter dnat ip to \([0-9.]*\).*/\1 \2/p' "${BASE}")
[ -n "${OWNERS}" ] || echo "[i] no catch-all rules in ${BASE}: no owners"
OWNIPS=$(echo "${OWNERS}" | awk 'NF {printf "%s%s", s, $2; s=","}')

if [ -n "${PORTMAP_DATA:-}" ]; then
	cp "${PORTMAP_DATA}/brigades.raw" "${PORTMAP_DATA}/ep.raw" "${PORTMAP_DATA}/ctl.raw" "${OUT}/"
else
	[ "$(id -u)" = 0 ] || die "run as root (psql as vgmigr, ssh with ${SSH_KEY})"
	[ -r "${SSH_KEY}" ] || die "no ssh key ${SSH_KEY}"
	nets=$(echo "${SRV}" | tr ' ' ',')
	# role|brigade_id|domain|slot address|public address|control|MAU
	( cd /tmp && sudo -u vgmigr psql -d vgrealm -X -q -t -A -F'|' -v ON_ERROR_STOP=1 -c "
SELECT CASE WHEN host(coalesce(ss.public_ipv4, b.endpoint_ipv4)) = ANY (string_to_array('${OWNIPS}', ','))
            THEN 'owner' ELSE 'cand' END,
       b.brigade_id, b.domain_name, host(b.endpoint_ipv4), host(coalesce(ss.public_ipv4, b.endpoint_ipv4)),
       host(p.control_ip), coalesce(bs.active_users_count, 0)
FROM brigades.brigades b
JOIN pairs.pairs p ON p.pair_id = b.pair_id
LEFT JOIN pairs.shared_seats ss ON ss.identity_ipv4 = b.endpoint_ipv4
LEFT JOIN stats.brigades_stats bs ON bs.brigade_id = b.brigade_id AND bs.instance_id IS NOT DISTINCT FROM b.instance_id
LEFT JOIN stats.endpoint_reachability_recent er ON er.endpoint_ipv4 = coalesce(ss.public_ipv4, b.endpoint_ipv4)
WHERE b.main AND b.domain_name IS NOT NULL
  AND ((p.control_ip <<= ANY (string_to_array('${nets}', ',')::cidr[]) AND (${ANY} = 1 OR er.latest_verdict = ANY (string_to_array('${VERD}', ','))))
       OR host(coalesce(ss.public_ipv4, b.endpoint_ipv4)) = ANY (string_to_array('${OWNIPS}', ',')))
ORDER BY 7 DESC;" ) > "${OUT}/brigades.raw" || die "DB query failed"
	echo "[i] $(grep -c . "${OUT}/brigades.raw") brigades from the DB ($(grep -c '^owner' "${OUT}/brigades.raw") owners); reading their nodes"
	: > "${OUT}/ep.raw"; : > "${OUT}/ctl.raw"
	for C in $(cut -d'|' -f6 "${OUT}/brigades.raw" | sort -u -V); do
		E=$(echo "${C}" | awk -F. '{printf "%s.%s.%s.%d", $1, $2, $3, $4 + 1}')
		# endpoint: every address in each slot's env file -> that slot's SS port
		ssh ${SSHO} "ubuntu@${E}" 'sudo sh -s' > "${OUT}/ep.part" 2>/dev/null <<'EOS' || echo "[!] endpoint ${E} unreadable"
for f in /etc/wg-quick-ns.env.wg*; do
	p=$(sed -n 's/^OUTLINE_SS_PORT=//p' "$f" | head -n 1)
	for a in $(grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' "$f" | sort -u); do echo "$a ${p:-none}"; done
done
EOS
		sed "s/^/${E} /" "${OUT}/ep.part" >> "${OUT}/ep.raw"
		# control: home directory (base32 of the brigade id) -> endpoint_domain set or not
		ssh ${SSHO} "ubuntu@${C}" 'sudo sh -s' > "${OUT}/ctl.part" 2>/dev/null <<'EOS' || echo "[!] control ${C} unreadable"
for f in /home/*/brigade.json; do d=${f%/brigade.json}; echo "${d##*/} $(jq -r '.endpoint_domain // ""' "$f" 2>/dev/null)"; done
EOS
		sed "s/^/${C} /" "${OUT}/ctl.part" >> "${OUT}/ctl.raw"
	done
	rm -f "${OUT}/ep.part" "${OUT}/ctl.part"
fi

OWNERS="${OWNERS}" ADDRS="${ADDRS}" LIMIT="${LIMIT}" CAP="${CAP}" MIN="${MIN}" KEEP="${KEEP}" BASE="${BASE}" PER="${PER}" OLD="${OLD}" PUB="${PUB}" ONLY="${ONLY}" \
python3 -I - "${OUT}" <<'EOPY'
import base64, ipaddress, os, sys, uuid, datetime
out = sys.argv[1]; E = os.environ
pubnets = [ipaddress.ip_network(n, strict=True) for n in E.get("PUB", "").split()]   # misaligned = error, not widened
only = set(l.split()[0].lower() for l in open(E["ONLY"]) if l.strip()) if E.get("ONLY") else None
addrs = E["ADDRS"].split(); limit = int(E["LIMIT"]); cap = int(E["CAP"]); mn = int(E["MIN"]); per = int(E["PER"]); old = E["OLD"] == "1"
owners = dict(l.split() for l in E["OWNERS"].splitlines() if l.strip())          # ru -> brigade address
owner_of = {v: k for k, v in owners.items()}                                      # brigade address -> ru
ports = {}                                      # (endpoint, slot address) -> SS port
for l in open(os.path.join(out, "ep.raw")):
    f = l.split()
    if len(f) == 3: ports.setdefault((f[0], f[1]), f[2])
keydom = {}                                     # (control, base32 home) -> endpoint_domain or ""
for l in open(os.path.join(out, "ctl.raw")):
    f = l.split()
    if len(f) >= 2: keydom[(f[0], f[1])] = f[2] if len(f) > 2 else ""
nxt = lambda c: ".".join(c.split(".")[:3] + [str(int(c.split(".")[3]) + 1)])
rows = []
for l in open(os.path.join(out, "brigades.raw")):
    f = l.rstrip("\n").split("|")
    if len(f) != 7: continue
    role, bid, dom, slot, pub, ctl, mau = f
    b32 = base64.b32encode(uuid.UUID(bid).bytes).decode().rstrip("=")
    rows.append(dict(role=role, bid=bid, dom=dom, slot=slot, pub=pub, ctl=ctl, mau=int(mau or 0),
                     port=ports.get((nxt(ctl), slot), "none"), kd=keydom.get((ctl, b32))))
with open(os.path.join(out, "brigades.tsv"), "w") as w:
    w.write("role\tdomain\tbrigade_id\tslot\tpublic\tcontrol\tmau\tss_port\tkeys_domain\n")
    for r in rows:
        w.write("\t".join([r["role"], r["dom"], r["bid"], r["slot"], r["pub"], r["ctl"], str(r["mau"]), r["port"],
                           "?" if r["kd"] is None else (r["kd"] or "-")]) + "\n")
used = {a: {"22"} for a in addrs}; load = {a: 0 for a in addrs}; cnt = {a: 0 for a in addrs}; plan = []; skipped = []; olds = []
for r in rows:                                  # the owners' own SS ports stay theirs
    if r["role"] == "owner" and r["pub"] in owner_of and owner_of[r["pub"]] in used and r["port"] != "none":
        used[owner_of[r["pub"]]].add(r["port"])
import re
base_lines = open(E["BASE"]).read().split("\n")
ours = lambda l: 'comment "pm:' in l or 'comment "pmold:' in l or l.startswith("# PORT MAP 20") or l.strip().startswith("# port map 20")
for l in base_lines:                            # other port rules in -base (tests, by hand) keep their ports
    m = re.search(r'ip daddr ([0-9.]+) .*th dport ([0-9]+) ', l)
    if m and not ours(l) and m.group(1) in used: used[m.group(1)].add(m.group(2))
def ok(r):
    if r["role"] == "owner" or r["pub"] in owner_of: return "already an owner (catch-all)"
    if r["kd"] is None: return "control unreadable"
    if r["kd"] != r["dom"]: return "keys not on this domain (endpoint_domain=%s)" % (r["kd"] or "empty")
    if r["port"] == "none": return "no SS port"
    if not r["port"].isdigit() or int(r["port"]) < 1024: return "port %s" % r["port"]
    if r["mau"] < mn: return "mau %d < %d" % (r["mau"], mn)
    return ""
def put(r, a):
    plan.append((a, r)); used[a].add(r["port"]); load[a] += r["mau"]; cnt[a] += 1
byid = {r["bid"]: r for r in rows if r["role"] == "cand"}
done = set(); moved_from = {}
if E["KEEP"]:                                   # earlier batches keep their RU address
    for l in open(E["KEEP"]):
        f = l.split("\t")
        if len(f) < 6 or f[0] == "ru_address": continue
        a, bid = f[0], f[2]; r = byid.get(bid)
        if r is None: skipped.append((f[1], "kept, but no longer a blocked main with a domain - REMOVE its DNS line")); continue
        why = ok(r)
        if why: skipped.append((r["dom"], "kept, but " + why + " - REMOVE its DNS line")); continue
        if a not in used or r["port"] in used[a]: skipped.append((r["dom"], "kept, but port %s now clashes on %s" % (r["port"], a))); continue
        if per and cnt[a] >= per:               # address full: placed below like a new one, may land elsewhere
            moved_from[bid] = a; continue
        put(r, a); done.add(bid)
for bid, a in moved_from.items():               # its old port stays reserved on its old address (pmold rule)
    if old and a in used: used[a].add(byid[bid]["port"])
for bid in moved_from:                           # brigades already behind the entry go FIRST: a new candidate must
    r = byid[bid]                                # never take the place of one whose DNS points at the entry now
    room = [a for a in addrs if r["port"] not in used[a] and (cap == 0 or load[a] + r["mau"] <= cap) and (per == 0 or cnt[a] < per)]
    if not room:
        skipped.append((r["dom"], "kept, but no address with room (port %s) - REMOVE its DNS line" % r["port"])); done.add(bid); continue
    put(r, min(room, key=lambda a: (load[a], addrs.index(a)))); done.add(bid)
for r in rows:
    if r["role"] != "cand" or r["bid"] in done: continue
    why = ok(r)
    if why: skipped.append((r["dom"], why)); continue
    if pubnets and not any(ipaddress.ip_address(r["pub"]) in n for n in pubnets):
        skipped.append((r["dom"], "public address outside -pub")); continue
    if only is not None and r["dom"].lower() not in only:
        skipped.append((r["dom"], "not in -only")); continue
    if len(plan) >= limit: skipped.append((r["dom"], "over -limit")); continue
    room = [a for a in addrs if r["port"] not in used[a] and (cap == 0 or load[a] + r["mau"] <= cap) and (per == 0 or cnt[a] < per)]
    if not room:
        skipped.append((r["dom"], "port %s taken or cap reached on every address" % r["port"])); continue
    put(r, min(room, key=lambda a: (load[a], addrs.index(a))))
plan.sort(key=lambda x: (addrs.index(x[0]), -x[1]["mau"]))
with open(os.path.join(out, "plan.tsv"), "w") as w:
    w.write("ru_address\tdomain\tbrigade_id\tpublic\tss_port\tmau\n")
    for a, r in plan: w.write("%s\t%s\t%s\t%s\t%s\t%d\n" % (a, r["dom"], r["bid"], r["pub"], r["port"], r["mau"]))
with open(os.path.join(out, "dns-lines.csv"), "w") as w:
    for a, r in plan: w.write("%s;%s\n" % (r["dom"], a))
now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
with open(os.path.join(out, "rotate-exhausted.tsv"), "w") as w:
    for a, r in plan: w.write("%s\t%s\t%s\tru-entry-portmap\n" % (now, r["bid"], r["dom"]))
with open(os.path.join(out, "skipped.tsv"), "w") as w:
    for d, why in skipped: w.write("%s\t%s\n" % (d, why))
# gen-relay.nft: the port-map rules (comment "pm:<domain>") go before the first catch-all of the prerouting
# chain (dnat is final, first match wins), so an owner keeps every port nobody else uses; our rules from an
# earlier run are dropped from -base first (the -keep plan brings them back), other port rules stay
rules = ["\t\t# port map %s: %d brigades, Shadowsocks only (own port -> brigade address, same port)" % (now[:10], len(plan))]
if old:                                          # old rules of brigades that moved to another address (transition)
    newaddr = {r["bid"]: a for a, r in plan}
    for bid, a in moved_from.items():
        r = byid[bid]
        if newaddr.get(bid, a) != a:
            olds.append((a, r))
            rules.append('\t\tiifname "ens3" ip daddr %s meta l4proto { tcp, udp } th dport %s counter dnat ip to %s comment "pmold:%s"'
                         % (a, r["port"], r["pub"], r["dom"]))
for a, r in plan:
    rules.append('\t\tiifname "ens3" ip daddr %s meta l4proto { tcp, udp } th dport %s counter dnat ip to %s comment "pm:%s"'
                 % (a, r["port"], r["pub"], r["dom"]))
src = [l for l in base_lines if not ours(l)]; res = []; ins = False
for l in src:
    if not ins and "tcp dport != 22 counter dnat ip to" in l:
        res.extend(rules); ins = True
    res.append(l)
if not ins:                                     # no owners: right after the prerouting chain header
    res = []
    for l in src:
        res.append(l)
        if not ins and "type nat hook prerouting" in l: res.extend(rules); ins = True
if not ins: sys.exit("[-] no prerouting chain in -base")
hdr = "# PORT MAP %s (portmap-plan.sh): %d brigades by own SS port on %s; MAU per address: %s" % (
    now, len(plan), " ".join(addrs), ", ".join("%s=%d" % (a, load[a]) for a in addrs))
res.insert(1 if res and res[0].startswith("#") else 0, hdr)
open(os.path.join(out, "gen-relay.nft"), "w").write("\n".join(res))
reasons = {}
for d, why in skipped: k = why.split(" (")[0].split(" - ")[0]; reasons[k] = reasons.get(k, 0) + 1
s = ["plan: %d brigades, %d MAU" % (len(plan), sum(load.values()))]
s += ["  %s  %3d brigades  %5d MAU  ports in use %d" % (a, sum(1 for x in plan if x[0] == a), load[a], len(used[a]) - 1) for a in addrs]
s += ["moved to another address: %d (old rules kept as pmold: %d)" % (sum(1 for b, a0 in moved_from.items() if any(x[1]["bid"] == b and x[0] != a0 for x in plan)), len(olds))]
s += ["owners (catch-all, untouched): " + (", ".join("%s->%s" % kv for kv in owners.items()) or "none")]
s += ["skipped: %d" % len(skipped)] + ["  %4d  %s" % (n, k) for k, n in sorted(reasons.items(), key=lambda x: -x[1])]
open(os.path.join(out, "summary.txt"), "w").write("\n".join(s) + "\n")
print("\n".join(s))
EOPY
echo "[i] files in ${OUT}: plan.tsv gen-relay.nft dns-lines.csv rotate-exhausted.tsv skipped.tsv brigades.tsv summary.txt"
if command -v sha256sum >/dev/null; then h=$(sha256sum "${OUT}/gen-relay.nft"); else h=$(shasum -a 256 "${OUT}/gen-relay.nft"); fi
echo "[i] sha256 gen-relay.nft $(echo "${h}" | cut -c1-8)"
