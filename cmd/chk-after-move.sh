#!/bin/sh
# chk.sh <domain> <new endpoint> <fp name> -- after a move: fp new vs ~/tmp/fp-<name>-old.txt, DNS at the zone NS, cert.
d=$1; ep=$2; f=$3
[ -n "$f" ] || { echo "usage: chk.sh <domain> <endpoint> <fp-name>" >&2; exit 1; }
O="-i $HOME/.ssh/id_ecdsa.preprod -o IdentitiesOnly=yes -o ConnectTimeout=10"
NEW=$(psql -d vgrealm -X -q -t -A -c "SELECT host(endpoint_ipv4) FROM brigades.brigades WHERE domain_name = '$d' AND main")
S=$(ssh -n $O ubuntu@$ep "grep -lwF $NEW /etc/wg-quick-ns.env.wg* | sed 's/.*\\.//'")
echo "== $d new=$NEW slot=$S"
ssh $O ubuntu@$ep "sudo sh -s new=/opt/xray-$S/config.json" < ~/seat-vless-fp.sh > ~/tmp/fp-$f-new.txt
cat ~/tmp/fp-$f-old.txt ~/tmp/fp-$f-new.txt > ~/tmp/fp-$f-cmp.txt
sh ~/seat-vless-fp.sh -cmp ~/tmp/fp-$f-cmp.txt new old
NS=$(dig +short NS ${d#*.} @1.1.1.1 | head -n 1)
for i in $(seq 12); do A=$(dig +short $d @$NS); [ "$A" = "$NEW" ] && break; sleep 5; done
echo "dns=$A"
ssh -n $O ubuntu@$ep "sudo sh -c 'systemctl start dehydrated-ns@$S; for i in \$(seq 30); do openssl x509 -noout -ext subjectAltName -in /etc/dehydrated/certs/$S/fullchain.pem 2>/dev/null | grep -q $d && { echo cert ok; exit 0; }; sleep 2; done; echo cert none'"
