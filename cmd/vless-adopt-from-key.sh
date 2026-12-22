# vless-adopt-from-key.sh -- give the brigadier of one brigade back the VLESS credentials of the key he already holds,
# when brigade.json has no VLESS secret for him (so xray, rendered from brigade.json, has no client for him either and
# `replay -r` cannot help). VG-2933 m.builttaniaa.top 15.12: brigadier 001 without a secret, his vless:// key from the
# ticket (27.11) known. Uses proto0-adopt (keydesk/cmd/proto0-adopt, seals shortId + id for a user that has no secret);
# it reads xray-style VLESS settings on stdin, here one client built from the key: id + shortId + the brigadier's
# wg public key as email (tried in standard, then url-safe base64). Writes only when the dry run says adopted=1
# bad_clients=0; proto0-adopt keeps a backup of brigade.json. After it: replay-one-brigade.sh pushes the client to xray.
#
# Run as root on the head node:  sh vless-adopt-from-key.sh <domain> [-y]
# Asks for the key's UUID and sid without echo; nothing secret is printed or stored on disk.
# Network: ssh to the brigade's control (and to 10.30.5.56 once, if proto0-adopt must be copied), internal 10.30.x.
set -u
D=${1:?domain}; REAL=${2:-}
P="-i /home/vgadmin/.ssh/id_ecdsa.preprod -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new"
BIN=/opt/vgkeydesk-test/proto0-adopt; SRC=10.30.5.56
set -- $(sudo -u vgmigr psql -d vgrealm -X -At -F' ' -c "SELECT b.brigade_id, host(p.control_ip) FROM brigades.brigades b JOIN pairs.pairs p ON p.pair_id = b.pair_id WHERE b.domain_name = '$D' AND b.main" < /dev/null)
[ "$#" -eq 2 ] || { echo "$D: no main brigade"; exit 1; }
CTL=$2; B32=$(python3 -I -c "import base64,uuid,sys;print(base64.b32encode(uuid.UUID(sys.argv[1]).bytes).decode().rstrip('='))" "$1")
BR=$(ssh -n $P "ubuntu@$CTL" "sudo jq -r '[.users[] | select(.is_brigadier == true) | [.wg_public_key, .name, ((.proto0_secret_router_enc // \"\") == \"\" | not)] | @tsv][0] // empty' /home/$B32/brigade.json")
[ -n "$BR" ] || { echo "$D: no brigadier in brigade.json"; exit 1; }
W=$(printf '%s' "$BR" | cut -f1); NAME=$(printf '%s' "$BR" | cut -f2); HAS=$(printf '%s' "$BR" | cut -f3)
echo "$D: control $CTL, brigadier $NAME, has VLESS secret: $HAS"
[ "$HAS" = false ] || { echo "STOP: the brigadier already has a secret - this tool is only for a missing one"; exit 1; }
if ssh -n $P "ubuntu@$CTL" "test -x $BIN"; then echo "proto0-adopt present on $CTL"
else
	echo "copying proto0-adopt from $SRC to $CTL"
	ssh -n $P "ubuntu@$SRC" "cat $BIN" > /root/proto0-adopt.bin && [ -s /root/proto0-adopt.bin ] || { echo "STOP: cannot read $BIN on $SRC"; exit 1; }
	ssh $P "ubuntu@$CTL" "sudo mkdir -p ${BIN%/*} && sudo sh -c 'cat > $BIN && chmod 0755 $BIN'" < /root/proto0-adopt.bin
	[ "$(ssh -n $P "ubuntu@$CTL" "sha256sum $BIN" | cut -c1-16)" = "$(sha256sum /root/proto0-adopt.bin | cut -c1-16)" ] || { echo "STOP: copy differs"; exit 1; }
	rm -f /root/proto0-adopt.bin; echo "copied, checksum ok"
fi
printf 'UUID from the key (between vless:// and @): '; stty -echo; read -r U; stty echo; echo
printf 'sid from the key (after sid=, 12 hex): '; stty -echo; read -r S; stty echo; echo
echo "$U" | grep -qE '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' || { echo "STOP: UUID does not look like a UUID"; exit 1; }
echo "$S" | grep -qE '^[0-9a-f]{1,16}$' || { echo "STOP: sid does not look like hex"; exit 1; }
for E in "$W" "$(printf '%s' "$W" | tr '+/' '-_')"; do
	J=$(jq -cn --arg id "$U" --arg e "$E" --arg s "$S" '{clients: [{id: $id, email: $e, flow: "xtls-rprx-vision", shortId: $s}], decryption: "none"}')
	R=$(printf '%s' "$J" | ssh $P "ubuntu@$CTL" "cd /tmp && sudo -u $B32 $BIN -n -" 2>&1 | grep '^RESULT')
	echo "dry run (email form $( [ "$E" = "$W" ] && echo standard || echo url-safe )): ${R:-no RESULT}"
	echo "$R" | grep -q ' adopted=1 ' && echo "$R" | grep -q ' bad_clients=0$' || continue
	[ "$REAL" = -y ] || { echo "dry run ok - run again with -y to write"; exit 0; }
	O=$(printf '%s' "$J" | ssh $P "ubuntu@$CTL" "cd /tmp && sudo -u $B32 $BIN -" 2>&1)
	echo "$O" | tail -n 2
	echo "$O" | grep -q 'committed$' || { echo "STOP: write not committed"; exit 1; }
	echo "brigadier has VLESS secret now: $(ssh -n $P "ubuntu@$CTL" "sudo jq -r '[.users[] | select(.is_brigadier == true) | ((.proto0_secret_router_enc // \"\") == \"\" | not)][0]' /home/$B32/brigade.json")"
	echo "next: sh /root/replay-one-brigade.sh $D   (pushes the client to xray), then sh /root/brigadier-keys.sh $D"
	exit 0
done
echo "STOP: no email form gave adopted=1 bad_clients=0 - look at the RESULT lines"; exit 1
