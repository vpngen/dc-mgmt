#!/usr/bin/env python3
# vip-jira-keyfp.py -- turn a Jira export of VIP "Brigade technical case" tickets into the FINGERPRINT file that
# vip-ticket-check.sh reads, plus a plain "domain ticket status tg" list. No secret leaves this script: the user uuid /
# SS password and the shortId only as sha256 prefixes (12 hex), pbk (a public key) as 7 chars.
#
# Run on the Mac:  python3 -I cmd/vip-jira-keyfp.py "<Jira export.csv>" <out prefix>
#   writes <prefix>-keyfp.tsv (domain ticket kind key_host port secret_h sid_h pbk7 sni) and <prefix>.txt
# Jira turns "sni=x" inside a key into "[sni=x|http://sni=x]": every "[text|url]" is reduced to "text" first.
import base64, csv, hashlib, re, sys, urllib.parse

def h(s):
    return hashlib.sha256(s.encode()).hexdigest()[:12] if s else "-"

def unjira(s):
    return re.sub(r"\[([^\[\]|]*)\|[^\[\]]*\]", r"\1", s)

def b64(s):
    s = s.strip()
    return base64.urlsafe_b64decode(s.replace("+", "-").replace("/", "_") + "=" * (-len(s) % 4)).decode("utf-8", "replace")

def parse(key):
    key = unjira(key).strip()
    if key.startswith("vless://"):
        u = urllib.parse.urlsplit(key)
        q = dict(urllib.parse.parse_qsl(u.query))
        return ("vless", u.hostname or "-", str(u.port or 443), h(u.username or ""), h(q.get("sid", "")), (q.get("pbk", "") or "-")[:7], q.get("sni", "-") or "-")
    if key.startswith("ss://"):
        body = key[5:].split("#", 1)[0].split("?", 1)[0].rstrip("/")
        if "@" in body:
            cred, hp = body.rsplit("@", 1)
            cred = urllib.parse.unquote(cred)
            if ":" not in cred:
                cred = b64(cred)
        else:
            dec = b64(body)
            cred, hp = dec.rsplit("@", 1)
        pw = cred.split(":", 1)[1] if ":" in cred else ""
        host, _, port = hp.rpartition(":")
        return ("ss", host.strip("[]") or "-", port or "-", h(pw), "-", "-", "-")
    return ("none", "-", "-", "-", "-", "-", "-")

src, prefix = sys.argv[1], sys.argv[2]
rows = list(csv.reader(open(src, encoding="utf-8-sig")))
ix = {}
for i, n in enumerate(rows[0]):
    ix.setdefault(n, i)
out, lst, bad = [], [], 0
for r in rows[1:]:
    tk, st, desc = r[ix["Issue key"]], r[ix["Status"]], r[ix["Description"]]
    dom = re.search(r"^Domain:\s*(\S+)", desc, re.M)
    tg = re.search(r"^TG ID:\s*(\d+)", desc, re.M)
    key = re.search(r"^Brigadier key:\s*(\S.*)$", desc, re.M)
    dom = dom.group(1).strip().lower() if dom else "-"
    try:
        fp = parse(key.group(1)) if key else ("none", "-", "-", "-", "-", "-", "-")
    except Exception:
        fp, bad = ("unparsed", "-", "-", "-", "-", "-", "-"), bad + 1
    out.append("\t".join((dom, tk) + fp))
    lst.append(" ".join((dom, tk, st.replace(" ", "_"), tg.group(1) if tg else "-")))
with open(prefix + "-keyfp.tsv", "w") as f:
    f.write("domain\tticket\tkind\tkey_host\tport\tsecret_h\tsid_h\tpbk7\tsni\n" + "\n".join(out) + "\n")
with open(prefix + ".txt", "w") as f:
    f.write("\n".join(lst) + "\n")
kinds = {}
for o in out:
    k = o.split("\t")[2]; kinds[k] = kinds.get(k, 0) + 1
print("tickets %d, no domain %d, key kinds %s, unparsed %d" % (len(out), sum(1 for o in out if o.startswith("-\t")), kinds, bad), file=sys.stderr)
