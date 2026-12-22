# one-xray: one xray per shared address, both brigades' VLESS and SS

Status 2026-12-09: written and tested locally (`sh cmd/one-xray/test-one-xray.sh`, 36 checks on configs shaped
like the real `/etc/xray/config.json.tpl` from a 10.30.3 endpoint). Not deployed anywhere. Target: server07 (5.39.184.92) only.

## What it is

A two-seat address (wg-front.sh, patch 0001) carries two brigades: A = `FRONT_ROLE=primary` (gets tcp/80
and tcp/443), B = `FRONT_ROLE=secondary` (reached through A's xray by the Reality fallback chain). Today
each seat runs its own xray and Outline. one-xray keeps ONE process, A's:

| inbound | what |
|---|---|
| `vless_tls` | A's Reality inbound as before; dest `127.0.0.1:443` (`XRAY_DEST`), PROXY protocol (`xver 1`) |
| `ox_vless_b` | B's Reality inbound (B's key, shortIds, clients) on `127.0.0.1:443`, dest `www.google.com:443` |
| `shadowsocks_aead` | A's SS port, clients from A's Outline YAML |
| `ox_ss_b` | B's SS port, clients from B's Outline YAML; the front DNATs B's SS port to A's corridor |

B's xray and both Outline servers do not start while grouped (systemd `ExecCondition` drop-ins). Users keep
their keys. Measured in the 06.11 lab: 2 xray + 2 Outline 129 MB -> one xray 54-64 MB per address.

## Pieces

- `slot-one-xray.sh` (installed as `/usr/local/sbin/slot-one-xray`): merge, sync, rollback, auto, stats
  cut, leave. Header of the file = full usage and the list of files it creates.
- `wg-mng.sh`: a copy of `Oleg-shared-ip-patches/after-0002/wg-mng.sh` with two hooks
  (`wg-mng-one-xray.patch`, 7 lines): `/?stat` asks `slot-one-xray stat wgN` first; `/?wg_del` calls
  `slot-one-xray leave wgN` before removing the slot's files. Without `/usr/local/sbin/slot-one-xray` the
  copy behaves exactly like the original. The control side (keydesk, brigade.json, restoresnaps) is not
  touched, so a brigade moves to and from server07 with the usual tools.
- `test-one-xray.sh`: local checks.

## How the four gaps of 06.11 are handled

| gap (XRAY-P0-PLAN 5g) | here |
|---|---|
| SS of new users | path units on both slots' config.json and Outline YAML -> `sync` re-renders and swaps only the changed inbounds through the API (no restart); 5-min timer as a safety net |
| any new user of B | wg-mng still writes B's own config.json/YAML (sources of truth); the same `sync` moves them into A's process |
| keydesk of B | wg-mng's control path is keyed by the SOURCE address (root `-s <cv6+1> -j DNAT [fdcc:<brigade>::2]`, seen on 10.30.3). `kd_b_up` gives B's keydesk outbounds a source of their own on A's control link (cv6B+2, `sendThrough`) and adds the same kind of root rules toward B's control host (comment `one-xray:<B>`); re-applied by every sync because a brigadier peer_add of A recreates A's control link. To be proven on server07 |
| stats of B | `/?stat` -> `slot-one-xray stat`: from B's own /stats only `wireguard` (its stopped xray leaves stale `proto0` entries), `proto0` and `outline-ss` from A's /stats cut to B's peers; A's own is cut to A's peers |

Rule order: A's rules keep their order; B's user rules and the SS keydesk rules go in right before A's first
user rule. B's copies lose the `tag` field: wg-mng finds A's keydesk rules by `.tag == "keydesk80"`.

Life cycle: B leaves -> A stays a solo host (one xray, both protocols, no Outline) and takes the next
secondary when `auto` merges it. A leaves -> B gets its own xray + Outline back (classic) and wg_del
promotes it as before. `rollback A` splits a group and leaves `one-xray.off` so `auto` keeps off.

## Rollout on server07 (after the standard build, stages 1-3)

1. Template and the control-path NAT: collected from 10.30.3 on 09.12 (no address there has a second seat, so
   no two-seat sample exists anywhere today) and the /stats shape (10.30.3.67, 09.12): the test fixtures follow them.
2. Launcher payload copy for server07 = xray-only payload + `wg-mng.sh` from here + `slot-one-xray`.
3. Two-seat conversion of server07 (kit of 10.30.2/3: identities 198.18.5 and .6).
4. Two test brigades on one address (our own brigadiers): `plan`, `apply`, then: add/delete users in both
   keydesks, VLESS + SS from phones for both, `status`, `stat` vs keydesk numbers, reboot of the
   endpoint, wg_del of B, wg_del of A, a move to another server and back, `rollback`.
5. `touch /etc/one-xray.auto` on server07 endpoints only after step 4 passes.
