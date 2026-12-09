#!/usr/bin/env python3
"""Bondtun: what a carrier's inspection box sees of the tunnel.

Reads the lines tools/engine/carrier_view.c writes (<port> <hex datagram>),
opens the QUIC Initial packets the way anyone on the path can (their keys come
from the packet itself, RFC 9001 section 5.2), puts the TLS ClientHello back
together and prints what it shows: the port, the website name (SNI), the app
protocol (ALPN) and the TLS details a fingerprint is made of.

With --expect-* it checks them and exits 1 when one is off:
  --expect-port 443          the UDP port
  --expect-sni www.google.com the website name
  --expect-chrome            a hello shaped like Chrome's: GREASE, the
                             post-quantum key exchange first (X25519MLKEM768,
                             then X25519, a key share for each), Encrypted
                             Client Hello offered, ALPN h3 only

  carrier_view | carrier_view.py --expect-port 443 --expect-sni www.google.com --expect-chrome
"""
import argparse
import hashlib
import hmac
import ipaddress
import sys

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

QUIC_V1 = 0x00000001
V1_SALT = bytes.fromhex("38762cf7f55934b34d179ae6a4c80cadccbb7f0a")

GROUPS = {0x0017: "P-256", 0x0018: "P-384", 0x0019: "P-521", 0x001D: "X25519",
          0x001E: "X448", 0x11EC: "X25519MLKEM768", 0x0201: "MLKEM1024",
          0x6399: "X25519Kyber768Draft00"}
EXTENSIONS = {0x0000: "server_name", 0x000A: "supported_groups", 0x000D: "signature_algorithms",
              0x0010: "alpn", 0x0015: "padding", 0x001B: "compress_certificate",
              0x0029: "pre_shared_key", 0x002A: "early_data", 0x002B: "supported_versions",
              0x002D: "psk_key_exchange_modes", 0x0033: "key_share",
              0x0039: "quic_transport_parameters", 0x4469: "application_settings_old",
              0x44CD: "application_settings", 0xFE0D: "encrypted_client_hello"}


def is_grease(v):
    return (v & 0x0F0F) == 0x0A0A and (v >> 8) == (v & 0xFF)


def name_of(table, v):
    return "GREASE" if is_grease(v) else table.get(v, f"0x{v:04x}")


def hkdf_extract(salt, ikm):
    return hmac.new(salt, ikm, hashlib.sha256).digest()


def hkdf_expand_label(secret, label, length):
    full = b"tls13 " + label
    info = length.to_bytes(2, "big") + bytes([len(full)]) + full + b"\x00"
    out, block, i = b"", b"", 1
    while len(out) < length:
        block = hmac.new(secret, block + info + bytes([i]), hashlib.sha256).digest()
        out += block
        i += 1
    return out[:length]


def varint(b, i):
    first = b[i]
    n = 1 << (first >> 6)
    v = first & 0x3F
    for k in range(1, n):
        v = (v << 8) | b[i + k]
    return v, i + n


def client_initial_keys(dcid):
    secret = hkdf_expand_label(hkdf_extract(V1_SALT, dcid), b"client in", 32)
    return (hkdf_expand_label(secret, b"quic key", 16), hkdf_expand_label(secret, b"quic iv", 12),
            hkdf_expand_label(secret, b"quic hp", 16))


def open_initials(datagram, dcid0):
    """Yields (version, dcid, plaintext payload) for each Initial packet."""
    i = 0
    while i < len(datagram):
        first = datagram[i]
        if not first & 0x80:
            return  # a short header: nothing more an observer can open
        start = i
        version = int.from_bytes(datagram[i + 1:i + 5], "big")
        i += 5
        dcid = datagram[i + 1:i + 1 + datagram[i]]
        i += 1 + datagram[i]
        i += 1 + datagram[i]  # source connection ID
        ptype = (first >> 4) & 0x03
        if ptype == 0:  # Initial carries a token
            tlen, i = varint(datagram, i)
            i += tlen
        length, i = varint(datagram, i)
        pn_off, end = i, i + length
        if ptype != 0 or version != QUIC_V1:
            yield version, dcid, None
            i = end
            continue
        key, iv, hp = client_initial_keys(dcid0 or dcid)
        sample = datagram[pn_off + 4:pn_off + 20]
        enc = Cipher(algorithms.AES(hp), modes.ECB()).encryptor()
        mask = enc.update(sample) + enc.finalize()
        hdr = bytearray(datagram[start:pn_off + 4])
        hdr[0] ^= mask[0] & 0x0F
        pn_len = (hdr[0] & 0x03) + 1
        pn = 0
        for k in range(pn_len):
            hdr[pn_off - start + k] ^= mask[1 + k]
            pn = (pn << 8) | hdr[pn_off - start + k]
        header = bytes(hdr[:pn_off - start + pn_len])
        nonce = bytes(a ^ b for a, b in zip(iv, pn.to_bytes(12, "big")))
        payload = AESGCM(key).decrypt(nonce, datagram[pn_off + pn_len:end], header)
        yield version, dcid, payload
        i = end


def crypto_frames(payload):
    i, out = 0, []
    while i < len(payload):
        t = payload[i]
        if t == 0x00 or t == 0x01:  # PADDING, PING
            i += 1
        elif t == 0x06:  # CRYPTO
            off, i = varint(payload, i + 1)
            ln, i = varint(payload, i)
            out.append((off, payload[i:i + ln]))
            i += ln
        else:
            break  # the client's first flight carries only CRYPTO, PADDING and PING
    return out


def parse_client_hello(msg):
    if not msg or msg[0] != 0x01:
        raise ValueError("the first handshake message is not a ClientHello")
    body = msg[4:4 + int.from_bytes(msg[1:4], "big")]
    i = 2 + 32
    i += 1 + body[i]  # legacy session id
    n = int.from_bytes(body[i:i + 2], "big")
    suites = [int.from_bytes(body[i + 2 + k:i + 4 + k], "big") for k in range(0, n, 2)]
    i += 2 + n
    i += 1 + body[i]  # compression methods
    end = i + 2 + int.from_bytes(body[i:i + 2], "big")
    i += 2
    exts = []
    while i < end:
        t = int.from_bytes(body[i:i + 2], "big")
        ln = int.from_bytes(body[i + 2:i + 4], "big")
        exts.append((t, body[i + 4:i + 4 + ln]))
        i += 4 + ln
    hello = {"suites": suites, "ext_order": [t for t, _ in exts], "sni": None, "alpn": [],
             "groups": [], "key_shares": [], "ech": False}
    for t, d in exts:
        if t == 0x0000 and len(d) >= 5:
            hello["sni"] = d[5:5 + int.from_bytes(d[3:5], "big")].decode("ascii", "replace")
        elif t == 0x0010:
            j = 2
            while j < len(d):
                hello["alpn"].append(d[j + 1:j + 1 + d[j]].decode("ascii", "replace"))
                j += 1 + d[j]
        elif t == 0x000A:
            hello["groups"] = [int.from_bytes(d[k:k + 2], "big") for k in range(2, len(d), 2)]
        elif t == 0x0033:
            j = 2
            while j < len(d):
                g = int.from_bytes(d[j:j + 2], "big")
                ln = int.from_bytes(d[j + 2:j + 4], "big")
                hello["key_shares"].append(g)
                j += 4 + ln
        elif t == 0xFE0D:
            hello["ech"] = True
    return hello


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--expect-port", type=int)
    ap.add_argument("--expect-sni")
    ap.add_argument("--expect-chrome", action="store_true")
    a = ap.parse_args()

    ports, datagrams = set(), []
    for line in sys.stdin:
        parts = line.split()
        if len(parts) == 2:
            ports.add(int(parts[0]))
            datagrams.append(bytes.fromhex(parts[1]))
    if not datagrams:
        print("carrier view: no packets to read")
        return 1

    versions, frames, dcid0 = set(), [], None
    for dg in datagrams:
        if dcid0 is None and dg[0] & 0x80:
            dcid0 = dg[6:6 + dg[5]]
        for version, _, payload in open_initials(dg, dcid0):
            versions.add(version)
            if payload is not None:
                frames += crypto_frames(payload)
    data, pos = b"", 0
    for off, chunk in sorted(frames):
        if off <= pos:
            data += chunk[pos - off:]
            pos = max(pos, off + len(chunk))
    hello = parse_client_hello(data)

    sni = hello["sni"]
    print("What a carrier can read from the tunnel's first packets:")
    print(f"  UDP port:            {', '.join(str(p) for p in sorted(ports))}")
    print(f"  QUIC version:        {', '.join('1 (standard)' if v == QUIC_V1 else hex(v) for v in sorted(versions))}")
    print(f"  Website name (SNI):  {sni}")
    print(f"  App protocol (ALPN): {', '.join(hello['alpn'])}")
    print(f"  Groups offered:      {', '.join(name_of(GROUPS, g) for g in hello['groups'])}")
    print(f"  Key shares sent:     {', '.join(name_of(GROUPS, g) for g in hello['key_shares'])}")
    print(f"  GREASE:              {'yes' if any(map(is_grease, hello['suites'] + hello['ext_order'] + hello['groups'])) else 'no'}")
    print(f"  Encrypted Client Hello offered: {'yes' if hello['ech'] else 'no'}")
    print(f"  Extensions, in order: {', '.join(name_of(EXTENSIONS, t) for t in hello['ext_order'])}")

    bad = []
    if a.expect_port is not None and ports != {a.expect_port}:
        bad.append(f"port {sorted(ports)}, expected {a.expect_port}")
    if versions - {QUIC_V1}:
        bad.append("a QUIC version other than 1")
    if a.expect_sni is not None:
        if sni != a.expect_sni:
            bad.append(f"website name {sni!r}, expected {a.expect_sni!r}")
        try:
            ipaddress.ip_address(sni or "")
            bad.append("the website name is an IP address")
        except ValueError:
            pass
    if a.expect_chrome:
        real_groups = [g for g in hello["groups"] if not is_grease(g)]
        real_shares = [g for g in hello["key_shares"] if not is_grease(g)]
        if hello["alpn"] != ["h3"]:
            bad.append(f"ALPN {hello['alpn']}, expected ['h3']")
        if not any(map(is_grease, hello["suites"])) or not any(map(is_grease, hello["ext_order"])) \
                or not any(map(is_grease, hello["groups"])):
            bad.append("no GREASE in the cipher suites, extensions and groups")
        if real_groups[:2] != [0x11EC, 0x001D]:
            bad.append("groups don't start with X25519MLKEM768, X25519 (Chrome's order)")
        if real_shares != [0x11EC, 0x001D]:
            bad.append("key shares not X25519MLKEM768 and X25519")
        if not hello["ech"]:
            bad.append("no Encrypted Client Hello")
    for b in bad:
        print(f"::error::carrier view: {b}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
