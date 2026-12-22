#!/bin/sh
# seat-vless-fp.sh -- fingerprints of xray VLESS configs, to compare copies of one
# brigade without printing a credential.
#
# On an endpoint, as root, one or more LABEL=CONFIG pairs:
#   sh seat-vless-fp.sh cur=/opt/xray-wg2/config.json rep=/opt/xray-wg2/config.json.bak-repair
# prints
#   S <label> <mtime> clients=N dashed_ids=N upper=N sids=N sid_missing=N norm=<md5>
#   C <label> <h(email)> <h(id)> <h(id|sid)> <raw form: d|n><u|l>
# where id is lower-cased without dashes and sid lower-cased before hashing, so two
# copies that differ only in uuid form or case have the same h() and norm. sid_missing
# counts clients whose shortId is not in realitySettings.shortIds (they cannot connect).
#
# On the head node, to compare two labels of the collected output:
#   sh seat-vless-fp.sh -cmp FILE cur old
# prints the common / only-in emails, and of the common ones how many have the same
# id and sid, a different id, or the same id with a different sid.

if [ "$1" = "-cmp" ]; then
	awk -v a="$3" -v b="$4" '
	$1 == "C" && $2 == a { A[$3] = $4 " " $5 }
	$1 == "C" && $2 == b { B[$3] = $4 " " $5 }
	END {
		for (k in A) {
			if (!(k in B)) { onlya++; continue }
			common++
			split(A[k], x, " "); split(B[k], y, " ")
			if (x[1] != y[1]) idd++
			else if (x[2] != y[2]) sidd++
			else same++
		}
		for (k in B) if (!(k in A)) onlyb++
		printf "CMP %s vs %s: common=%d only_%s=%d only_%s=%d same=%d id_differs=%d sid_differs=%d\n",
			a, b, common, a, onlya + 0, b, onlyb + 0, same + 0, idd + 0, sidd + 0
	}' "$2"
	exit 0
fi

h() { printf '%s' "$1" | sha256sum | cut -c1-12; }

for arg in "$@"; do
	label=${arg%%=*}; f=${arg#*=}
	[ -f "${f}" ] || { echo "S ${label} missing ${f}"; continue; }
	sids=$(jq -r '.inbounds[]|select(.protocol=="vless")|.streamSettings.realitySettings.shortIds[]' "${f}" | tr 'A-F' 'a-f')
	jq -r '.inbounds[]|select(.protocol=="vless")|.settings.clients[]|[.email,.id,.shortId]|@tsv' "${f}" > /tmp/.fp.$$
	n=0; dashed=0; upper=0; miss=0
	: > /tmp/.fp.$$.norm
	while IFS="$(printf '\t')" read -r email id sid; do
		n=$((n + 1))
		form=n; case "${id}" in *-*) form=d; dashed=$((dashed + 1)) ;; esac
		case "${id}${sid}" in *[A-F]*) form="${form}u"; upper=$((upper + 1)) ;; *) form="${form}l" ;; esac
		nid=$(printf '%s' "${id}" | tr -d '-' | tr 'A-F' 'a-f')
		nsid=$(printf '%s' "${sid}" | tr 'A-F' 'a-f')
		printf '%s\n' "${sids}" | grep -qx -- "${nsid}" || miss=$((miss + 1))
		printf '%s\t%s\t%s\n' "${email}" "${nid}" "${nsid}" >> /tmp/.fp.$$.norm
		echo "C ${label} $(h "${email}") $(h "${nid}") $(h "${nid}|${nsid}") ${form}"
	done < /tmp/.fp.$$
	# C collation: hosts with different locales would otherwise sort, and hash, differently
	norm=$(LC_ALL=C sort /tmp/.fp.$$.norm | md5sum | cut -c1-32)
	echo "S ${label} $(stat -c %y "${f}" | cut -c1-19) clients=${n} dashed_ids=${dashed} upper=${upper} sids=$(printf '%s\n' "${sids}" | grep -c .) sid_missing=${miss} norm=${norm}"
	rm -f /tmp/.fp.$$ /tmp/.fp.$$.norm
done
