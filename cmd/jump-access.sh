#!/bin/sh
# jump-access.sh -- SSH for one outside person to a few endpoint nodes, through the head node and nothing else.
#
# Head node: user $J (shell /usr/sbin/nologin = no commands at all) whose only key line is
#   restrict,port-forwarding,permitopen="<ep>:22",...,permitlisten="127.0.0.1:1" <key>
# restrict drops pty, agent, X11 and forwarding; port-forwarding gives back forwarding, permitopen limits it to the
# listed endpoints' port 22, and permitlisten names a privileged port, which a non-root user can never bind, so -R
# listens nowhere. The person enters with: ssh -J $J@<head> $U@<ep>
# Endpoints: user $U with the same key; SUDO=1 also gives NOPASSWD sudo (= root there: every brigade's secrets and
# its users' addresses on that node). The endpoint firewall (22 only from the head node) stays as it is: the jump
# arrives from the head node.
# Nothing existing is edited: no sshd config, no firewall, no other user. The head node's sshd is checked first and
# the run stops if it would refuse the jump user or forwarding.
#
# Run as root on the head node:
#   sh jump-access.sh pick                                  least-loaded pairs on Private Layer (3, 68) and
#                                                           non-VIP ColoCenter (66, 70); endpoint = control + 1
#   sh jump-access.sh grant  <pubkey file> <ep> [<ep> ...]  create / refresh both sides (rerun = same result)
#   sh jump-access.sh check  <ep> [<ep> ...]                what exists now, read-only
#   sh jump-access.sh revoke <ep> [<ep> ...]                end sessions, delete the users on all of them
# U (default kostya), J (default kjump), SUDO (default 0), KEY (vgadmin's endpoint key).
mode=${1:?pick | grant <pubkey file> <ep>... | check <ep>... | revoke <ep>...}; shift
U=${U:-kostya}; J=${J:-kjump}; SUDO=${SUDO:-0}
KEY=${KEY:-/home/vgadmin/.ssh/id_ecdsa.preprod}
SSHO="-o IdentitiesOnly=yes -o IdentityFile=${KEY} -o BatchMode=yes -o ConnectTimeout=10 -o UserKnownHostsFile=/home/vgadmin/.ssh/known_hosts -o StrictHostKeyChecking=yes"
die() { echo "[-] $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root on the head node"
ep_ok() { echo "$1" | grep -qE '^10\.30\.[0-9]+\.[0-9]+$' || die "not an endpoint address: $1"; }
on_ep() { e=$1; shift; ssh -n ${SSHO} "ubuntu@$e" "$@"; }

if [ "$mode" = pick ]; then
	sudo -u vgmigr psql -d vgrealm -X -A -F' ' -c "SELECT srv, host(ctl + 1) ep, mains, parked FROM (SELECT split_part(host(p.control_ip), '.', 3) srv, p.control_ip ctl, count(b.brigade_id) FILTER (WHERE b.main) mains, count(b.brigade_id) FILTER (WHERE NOT b.main) parked, row_number() OVER (PARTITION BY split_part(host(p.control_ip), '.', 3) ORDER BY count(b.brigade_id) FILTER (WHERE b.main), count(b.brigade_id), p.control_ip) rn FROM pairs.pairs p LEFT JOIN brigades.brigades b ON b.pair_id = p.pair_id WHERE split_part(host(p.control_ip), '.', 3) IN ('3', '68', '66', '70') GROUP BY p.pair_id, p.control_ip) t WHERE rn <= 3 ORDER BY srv::int, mains, ep"
	exit
fi

case $mode in
grant)
	F=${1:?pubkey file}; shift
	[ "$(grep -c . "$F")" = 1 ] || die "$F must hold exactly one key line"
	K=$(cat "$F")
	echo "$K" | grep -qE '^ssh-(ed25519|rsa) [A-Za-z0-9+/=]+( .*)?$' || die "$F is not a public key line"
	ssh-keygen -lf "$F" > /dev/null 2>&1 || die "ssh-keygen does not accept $F"
	;;
check | revoke) ;;
*) die "unknown mode $mode" ;;
esac
[ $# -ge 1 ] || die "no endpoints given"
for e in "$@"; do ep_ok "$e"; done

# the head node's sshd as it would treat the jump user; a refusal here is Oleg's decision, not ours to edit
sshd_gate() {
	t=$(sshd -T -C "user=$J,host=jump.test,addr=192.0.2.1" 2>&1) || die "sshd -T failed: $t"
	echo "$t" | grep -qE '^allowusers ' && ! echo "$t" | grep -qE "^allowusers .*\b$J\b" && die "head sshd has AllowUsers without $J: $(echo "$t" | grep '^allowusers ')"
	echo "$t" | grep -qE '^allowgroups ' && die "head sshd has AllowGroups: $(echo "$t" | grep '^allowgroups ')"
	echo "$t" | grep -qE '^allowtcpforwarding (no|remote)$' && die "head sshd: $(echo "$t" | grep '^allowtcpforwarding ')"
	echo "$t" | grep -qE '^disableforwarding yes$' && die "head sshd: disableforwarding yes"
	echo "$t" | grep -qE '^permitopen any$' || die "head sshd: $(echo "$t" | grep '^permitopen ')"
	echo "[i] head sshd lets $J forward"
}

case $mode in
grant)
	sshd_gate
	for e in "$@"; do on_ep "$e" true || die "cannot reach $e as ubuntu"; done
	# endpoints first: the jump user is only useful once the targets accept the key
	for e in "$@"; do
		printf '%s\n' "$K" | ssh ${SSHO} "ubuntu@$e" "sudo sh -c '
			set -e
			id $U > /dev/null 2>&1 || useradd -m -s /bin/bash -c \"jump-access\" $U
			install -d -m 700 -o $U -g $U /home/$U/.ssh
			cat > /home/$U/.ssh/authorized_keys
			chown $U:$U /home/$U/.ssh/authorized_keys; chmod 600 /home/$U/.ssh/authorized_keys
			if [ $SUDO = 1 ]; then
				echo \"$U ALL=(ALL) NOPASSWD:ALL\" > /etc/sudoers.d/90-jump-$U; chmod 440 /etc/sudoers.d/90-jump-$U
				visudo -cf /etc/sudoers.d/90-jump-$U > /dev/null
			else
				rm -f /etc/sudoers.d/90-jump-$U
			fi
			sshd -T -C user=$U,host=jump.test,addr=10.30.0.1 | grep -qE \"^allowusers \" && echo \"WARN sshd AllowUsers on \$(hostname)\" || true
		'" || die "grant failed on $e"
		echo "[i] $e: user $U, sudo=$SUDO"
	done
	o="restrict,port-forwarding"
	for e in "$@"; do o="$o,permitopen=\"$e:22\""; done
	o="$o,permitlisten=\"127.0.0.1:1\""
	id "$J" > /dev/null 2>&1 || useradd -m -s /usr/sbin/nologin -c "jump-access, forwarding only" "$J" || die "useradd $J"
	[ "$(getent passwd "$J" | cut -d: -f7)" = /usr/sbin/nologin ] || die "$J exists with another shell"
	install -d -m 700 -o "$J" -g "$J" "/home/$J/.ssh"
	printf '%s %s\n' "$o" "$K" > "/home/$J/.ssh/authorized_keys"
	chown "$J:$J" "/home/$J/.ssh/authorized_keys"; chmod 600 "/home/$J/.ssh/authorized_keys"
	echo "[i] head: user $J, forwarding to $*"
	echo "[i] key: $(ssh-keygen -lf "$F")"
	;;
check)
	if id "$J" > /dev/null 2>&1; then
		echo "head: $J shell=$(getent passwd "$J" | cut -d: -f7)"
		sed 's/ ssh-.*/ <key>/' "/home/$J/.ssh/authorized_keys" 2> /dev/null | sed 's/^/  /'
		ssh-keygen -lf "/home/$J/.ssh/authorized_keys" 2> /dev/null | sed 's/^/  /'
	else
		echo "head: no user $J"
	fi
	for e in "$@"; do
		echo "$e:"
		on_ep "$e" "id $U 2> /dev/null || echo '  no user $U'; sudo test -f /etc/sudoers.d/90-jump-$U && echo '  sudo: YES' || echo '  sudo: no'; sudo ssh-keygen -lf /home/$U/.ssh/authorized_keys 2> /dev/null; sudo last -n 5 $U 2> /dev/null | head -5" | sed 's/^/  /'
	done
	;;
revoke)
	if id "$J" > /dev/null 2>&1; then
		loginctl terminate-user "$J" 2> /dev/null
		userdel -r "$J" 2> /dev/null || userdel -r -f "$J"; echo "[i] head: $J removed"
	fi
	for e in "$@"; do
		on_ep "$e" "sudo sh -c 'rm -f /etc/sudoers.d/90-jump-$U; if id $U > /dev/null 2>&1; then loginctl terminate-user $U 2> /dev/null; userdel -r $U 2> /dev/null || userdel -r -f $U; echo removed; else echo absent; fi'" |
			sed "s/^/[i] $e: $U /"
	done
	;;
esac
