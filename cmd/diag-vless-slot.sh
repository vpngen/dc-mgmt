#!/bin/sh
# diag-vless-slot.sh - why does VLESS fail on one slot while SS still works?
#
# Run ON THE ENDPOINT NODE. Takes the vless:// URL the user was given and
# checks every field in it against what the slot actually serves.
#
# The symptom this exists for: "бригада не в бане, но не может зайти в
# ключницу через VLESS, только SS", with the monitor reporting 'reachable'.
# Port 443 answering proves nginx is up; it proves nothing about whether the
# connection ever reaches xray.
#
# Usage: diag-vless-slot.sh '<vless://...>' [endpoint-ip]
#        endpoint-ip is only needed if the URL carries a domain we cannot resolve.

set -u

URL="${1:-}"
IP="${2:-}"

if [ -z "$URL" ]; then
    echo "Usage: $0 '<vless://...>' [endpoint-ip]" >&2
    exit 1
fi

# ---- parse the URL ---------------------------------------------------------
body=${URL#vless://}
body=${body%%#*}                      # drop the #fragment (it holds a name)
uuid=${body%%@*}
rest=${body#*@}
hostport=${rest%%\?*}
query=${rest#*\?}
host=${hostport%%:*}
port=${hostport##*:}

qval() {  # qval <name> -> value, empty if absent
    printf '%s' "$query" | tr '&' '\n' | sed -n "s/^$1=//p" | head -1
}

pbk=$(qval pbk)
sid=$(qval sid)
sni=$(qval sni)
flow=$(qval flow)

[ -n "$IP" ] || IP=$(getent hosts "$host" 2>/dev/null | awk '{print $1; exit}')

echo "============================================================"
echo "  uuid   $uuid"
echo "  host   $host:$port"
echo "  addr   ${IP:-<unresolved>}"
echo "  pbk    $pbk"
echo "  sid    $sid"
echo "  sni    $sni"
echo "  flow   $flow"
echo "============================================================"

if [ -z "$IP" ]; then
    echo "[-] cannot resolve $host and no address given; pass it as argument 2" >&2
    exit 1
fi

# ---- find the namespace serving that address -------------------------------
NS=""
for ns in $(ip netns list 2>/dev/null | awk '{print $1}' | sort -V); do
    if ip netns exec "$ns" ip -4 -br addr 2>/dev/null | grep -qw "$IP"; then
        NS="$ns"; break
    fi
done

if [ -z "$NS" ]; then
    echo "[-] no namespace on this host carries $IP."
    echo "    Either you are on the wrong node, or the slot is gone."
    exit 1
fi

WG=${NS#ns}
echo "[i] namespace $NS   slot $WG"
echo

# ---- services --------------------------------------------------------------
echo "--- services ----------------------------------------------------------"
for u in "wg-quick-ns@${WG}" "nginx-ns@${WG}" "xray-ns@${WG}" \
         "outline-ss-${WG}" "dehydrated-ns@${WG}"; do
    st=$(systemctl is-active "$u" 2>/dev/null || true)
    printf '  %-26s %s\n' "$u" "${st:-absent}"
done
echo

# ---- xray config -----------------------------------------------------------
CFG="/opt/xray-${WG}/config.json"
echo "--- xray config: $CFG ---------------------------------------------"
if [ ! -s "$CFG" ]; then
    echo "  [-] MISSING OR EMPTY. That alone explains dead VLESS."
else
    printf '  size      %s bytes\n' "$(wc -c < "$CFG")"
    if jq -e . "$CFG" >/dev/null 2>&1; then
        echo "  json      valid"
    else
        echo "  [-] json  INVALID - truncated config, the known silent-xray bug."
        echo "            Tail of the file:"
        tail -c 200 "$CFG" | sed 's/^/            /'
    fi

    if jq -e . "$CFG" >/dev/null 2>&1; then
        srv_priv=$(jq -r '.inbounds[]?.streamSettings?.realitySettings?.privateKey // empty' "$CFG" | head -1)
        srv_dest=$(jq -r '.inbounds[]?.streamSettings?.realitySettings?.dest       // empty' "$CFG" | head -1)
        srv_names=$(jq -r '.inbounds[]?.streamSettings?.realitySettings?.serverNames[]? // empty' "$CFG" | tr '\n' ' ')
        srv_sids=$(jq  -r '.inbounds[]?.streamSettings?.realitySettings?.shortIds[]?   // empty' "$CFG" | tr '\n' ' ')

        printf '  dest      %s\n' "${srv_dest:-<none>}"
        printf '  names     %s\n' "${srv_names:-<none>}"
        printf '  shortIds  %s\n' "${srv_sids:-<none>}"

        # --- pbk: derive the public key from the server private key ---------
        if [ -n "$srv_priv" ]; then
            XRAY=$(command -v xray 2>/dev/null || echo "/opt/xray-${WG}/xray")
            if [ -x "$XRAY" ]; then
                got=$("$XRAY" x25519 -i "$srv_priv" 2>/dev/null \
                      | sed -n 's/^Public key: *//p' | head -1)
                if [ -z "$got" ]; then
                    echo "  pbk       (could not derive - xray x25519 output changed?)"
                elif [ "$got" = "$pbk" ]; then
                    echo "  pbk       MATCH"
                else
                    echo "  [-] pbk   MISMATCH - this alone kills the key."
                    echo "            key has:   $pbk"
                    echo "            server is: $got"
                fi
            else
                echo "  pbk       (no xray binary found to derive it)"
            fi
        else
            echo "  [-] no realitySettings.privateKey in the config"
        fi

        # --- sid, uuid -------------------------------------------------------
        case " $srv_sids " in
            *" $sid "*) echo "  sid       MATCH" ;;
            *)          echo "  [-] sid   NOT in shortIds - key rejected at handshake." ;;
        esac

        if jq -e --arg u "$uuid" \
              '[.inbounds[]?.settings?.clients[]?.id] | index($u)' "$CFG" >/dev/null 2>&1; then
            echo "  uuid      present in clients"
        else
            echo "  [-] uuid  NOT in the client list - the user was removed or never written."
        fi
    fi
fi
echo

# ---- nginx SNI routing -----------------------------------------------------
SNIL="/etc/nginx.${WG}.sni_list"
echo "--- nginx SNI routing: $SNIL -------------------------------"
if [ ! -s "$SNIL" ]; then
    echo "  [-] missing or empty"
else
    printf '  entries   %s\n' "$(wc -l < "$SNIL")"
    dups=$(sort "$SNIL" | uniq -d | tr '\n' ' ')
    [ -n "$dups" ] && echo "  [-] DUPLICATES: $dups   (this stops nginx-ns starting)"
    if grep -qx -- "$sni" "$SNIL" 2>/dev/null || grep -qw -- "$sni" "$SNIL" 2>/dev/null; then
        echo "  sni       '$sni' IS routed"
    else
        echo "  [-] sni   '$sni' NOT in the list."
        echo "            nginx sends it to the default backend, so the connection"
        echo "            never reaches xray - 443 answers, VLESS still fails."
    fi
fi
echo

# ---- is anyone actually getting in? ---------------------------------------
echo "--- authdb (real logins) ----------------------------------------------"
for f in "/opt/xray-${WG}/authdb.log" "/opt/outline-ss-${WG}/authdb.log"; do
    if [ -s "$f" ]; then
        printf '  %s\n' "$f"
        printf '    last entry: %s\n' "$(tail -1 "$f")"
        printf '    lines last 24h: %s\n' \
            "$(awk -v d="$(date -u -d '24 hours ago' '+%Y-%m-%d' 2>/dev/null)" \
               'index($0,d)' "$f" 2>/dev/null | wc -l)"
    else
        printf '  %s  -- absent or empty\n' "$f"
    fi
done
echo

# ---- egress ----------------------------------------------------------------
echo "--- egress from the namespace ------------------------------------------"
code=$(ip netns exec "$NS" curl -s -o /dev/null -w '%{http_code}' --max-time 8 http://1.1.1.1/ 2>/dev/null)
echo "  http://1.1.1.1/ -> ${code:-000}   (301 healthy, 000 dead NIC)"
echo
echo "done."
