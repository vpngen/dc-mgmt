# reality-demux: many brigades behind one RU entry address (VLESS / REALITY)

Status 2026-12-10: written and tested locally (unit tests below). Not deployed anywhere. The end-to-end run
with the real Xray-core (`e2e/xray-e2e.sh`) is written but has not been run yet.

## What it does

It listens on one TCP port. For every new connection it reads the TLS ClientHello and finds the brigade whose
REALITY private key opens the 32-byte session id. Then it forwards the whole connection, byte for byte, to that
brigade's own address (`host:443`). A connection that matches no brigade (a probe, a scanner, a stale key)
goes to the fallback (default `www.google.com:443`), so from outside the port looks like an ordinary TLS site.

Nothing is decrypted except the 32-byte session id. The brigade's own xray then does the full REALITY
handshake and checks the user's UUID as before. Keys, keydesks and brigade servers do not change.

## Why

One RU entry address forwards only by address and port, and every brigade's VLESS is on 443, so with plain
DNAT one RU address carries the VLESS of one brigade only. The RU node must stay a plain DNAT without
decryption (Kostya's rule). So the RU node sends tcp/443 of an entry address to this demuxer in Europe, and the
demuxer splits it by REALITY key. Shadowsocks does not need it: every brigade has its own SS port
(`cmd/ru-entry/portmap-plan.sh`).

```
user -> RU address:443 --(DNAT, no decryption)--> reality-demux (Europe) --(same bytes)--> brigade address:443
```

## The check (from the REALITY source, not guessed)

Taken from `github.com/xtls/reality` v0.0.0-20250516070713-4df2ec9a5b47, `tls.go` (the version Xray-core
v25.5.16 is built with), and the client side from Xray-core v25.5.16 `transport/internet/reality/reality.go`:

- shared = X25519(brigade private key, client key share);
- authKey = HKDF-SHA256(secret = shared, salt = ClientHello.random[:20], info = "REALITY"), 32 bytes;
- AES-256-GCM open: nonce = random[20:32], ciphertext = session id, additional data = the ClientHello
  handshake message (from the type byte) with the session id zeroed;
- plaintext[8:16] = shortId, compared with the brigade's shortIds (hex, zero padded to 8 bytes).

Key share: the first standalone X25519 share (what the 2025-05 server uses and what Xray clients send with
every fingerprint); if a hello has none, the X25519 half of X25519MLKEM768 (last 32 of 1216 bytes), which
is what newer REALITY versions fall back to. The client version and time (plaintext[0:8]) are not checked
here; the brigade's xray checks them.

## Config

Root-only file (`chmod 600`), one brigade per line, `#` comments:

```
# name            private key (base64url, as in xray config)   shortIds         target
demo-acidmachu    <privateKey of the brigade's realitySettings>  ab12cd34,ef      104.253.120.2:443
mail2-worsechole  <privateKey>                                   -                104.253.120.2:443
```

- shortIds: comma list of hex (up to 16 digits); `-` = only the empty shortId; an empty item (`ab,`) also
  allows the empty one.
- optional 5th field: the brigade's own domain(s), comma list. A connection WITHOUT a REALITY match whose SNI is
  one of them goes to that brigade too (a browser opening the link page `https://<domain>/vgc://...` gets the
  brigade's own certificate). With `-listen-http`, plain HTTP is routed by its Host to port 80 of that brigade
  (Let's Encrypt HTTP-01 renewals, http -> https redirect). Unknown hosts are closed. REALITY is always tried first.
  10.12 found on the test: without this the link page through the entry showed `CN=*.google.com` (the fallback).
- `kill -HUP <pid>` reloads the file; a broken file is refused and the old one stays.

## Run

```
reality-demux -listen :8443 -listen-http :8080 -config /etc/reality-demux/brigades.conf -fallback www.google.com:443 -stats-interval 10m
```

Every `-stats-interval` it prints one line to stderr: connections matched per brigade name, fallback,
bad_hello, dial_errors (then resets). Client addresses and keys are never logged. Linux binary:
`bin/reality-demux-linux-amd64` (static, `CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath`).

On the RU node per entry address: tcp/443 -> `<demux host>:8443` and tcp/80 -> `<demux host>:8080`.

## Security

The demuxer host holds the REALITY private keys of every brigade behind it, in one file. Whoever reads that
file can tell those brigades' connections apart and impersonate their servers' auth. Root only, a host with
nothing else exposed, the file never copied anywhere else.

## Limits

- CPU: one X25519 per brigade tried, per NEW connection. Measured on the Mac (Apple M, one core): 200 keys,
  match on the last one = 8.9 ms (`go test -bench Match200`). The last matched brigade per SNI is tried first.
  Keep the number of brigades per listening port small: one port per RU entry address.
- The brigade sees the demuxer host as the client address (on top of the RU node's masquerade); no PROXY
  protocol yet.
- A ClientHello larger than 16 KB or slower than 10 s goes to the fallback.

## Tests

- `go test ./...` (all on 127.0.0.1): ClientHellos built exactly like Xray-core v25.5.16 builds them (uTLS
  v1.7.3, Chrome / Firefox / iOS / Safari fingerprints, the same session id sealing). Three brigades with
  different keys and shortIds (incl. the empty one) each land on their own target with the bytes unchanged;
  a hello split into 100-byte records and sent 7 bytes at a time is still matched; unknown key, plain HTTP and a
  truncated record go to the fallback with the bytes unchanged; a shortId missing from brigades.conf (or empty)
  still reaches the brigade whose key opens the hello and is counted as `sid_stale` (since 14.12: the keydesk adds
  users and the bot /restore issues a new brigadier shortId after brigades.conf was written - VGSP-3750); the X25519 half of
  a hybrid-only key share is picked; bad config lines are refused.
- `sh e2e/xray-e2e.sh /path/to/xray` (not run yet): two real Xray REALITY servers behind the demuxer, a real
  Xray client per key plus one with an unknown key, traffic to a local http server through each.
