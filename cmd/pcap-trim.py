#!/usr/bin/env python3
"""pcap-trim.py -- a light copy of a full capture for a slow link (stdin -> stdout, classic pcap).

The first FIRST packets of every connection (both directions, TCP and UDP) are kept WHOLE: the TCP
handshake, the TLS ClientHello (with a post-quantum key share it is ~1.8 KB and spans two packets;
SNI and the JA3/JA4 fingerprint can sit anywhere in it), ServerHello, the first Shadowsocks and
WireGuard packets -- everything a DPI box looks at. Every later packet is cut to its first REST
bytes (Ethernet + IP + TCP/UDP headers): that is the encrypted bulk, where only size, timing and
flags matter. Each record keeps its original length (orig_len), so Wireshark shows the real size.
Non-IPv4 frames are kept whole.

    zstd -dc full.pcap.zst | python3 -I pcap-trim.py 10 128 | zstd -T0 -12 > light.pcap.zst
"""
import struct
import sys


def flow_key(data):
    """Direction-free 5-tuple of an Ethernet/IPv4 TCP or UDP frame (one 802.1Q tag allowed), else None."""
    off = 12
    if len(data) < off + 2:
        return None
    etype = struct.unpack_from(">H", data, off)[0]
    off += 2
    if etype == 0x8100 and len(data) >= off + 4:
        etype = struct.unpack_from(">H", data, off + 2)[0]
        off += 4
    if etype != 0x0800 or len(data) < off + 20:
        return None
    ihl = (data[off] & 0x0F) * 4
    proto = data[off + 9]
    if proto not in (6, 17) or len(data) < off + ihl + 4:
        return None
    a = (data[off + 12:off + 16], struct.unpack_from(">H", data, off + ihl)[0])
    b = (data[off + 16:off + 20], struct.unpack_from(">H", data, off + ihl + 2)[0])
    return (proto,) + (a + b if a <= b else b + a)


def main():
    first = int(sys.argv[1]) if len(sys.argv) > 1 else 10
    rest = int(sys.argv[2]) if len(sys.argv) > 2 else 128
    src, dst = sys.stdin.buffer, sys.stdout.buffer
    head = src.read(24)
    if len(head) < 24:
        sys.exit("pcap-trim: no pcap header on stdin")
    magic = head[:4]
    if magic in (b"\xd4\xc3\xb2\xa1", b"\x4d\x3c\xb2\xa1"):
        end = "<"
    elif magic in (b"\xa1\xb2\xc3\xd4", b"\xa1\xb2\x3c\x4d"):
        end = ">"
    else:
        sys.exit("pcap-trim: not a classic pcap (pcapng?)")
    # the global snaplen stays: the first packets of a flow are still whole
    dst.write(head)
    linktype = struct.unpack(end + "I", head[20:24])[0]
    rec = struct.Struct(end + "IIII")
    seen = {}
    n = whole = cut = 0
    while True:
        h = src.read(16)
        if len(h) < 16:
            break
        sec, frac, incl, orig = rec.unpack(h)
        data = src.read(incl)
        if len(data) < incl:
            break
        n += 1
        k = flow_key(data) if linktype == 1 else None
        if k is None:
            keep = incl
        else:
            c = seen.get(k, 0) + 1
            seen[k] = c
            keep = incl if c <= first else min(incl, rest)
        if keep < incl:
            cut += 1
        else:
            whole += 1
        dst.write(rec.pack(sec, frac, keep, orig))
        dst.write(data[:keep])
    sys.stderr.write("pcap-trim: %d packets, %d flows, %d kept whole (first %d per flow or not TCP/UDP), %d cut to %d bytes\n"
                     % (n, len(seen), whole, first, cut, rest))


if __name__ == "__main__":
    main()
