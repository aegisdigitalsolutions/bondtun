/* Faxe Tun packet helpers. tools/engine-patches.sh pastes this file into the
 * engine's src/mqvpn_client.c; faxe_packets_test.c tests it on its own.
 *
 * In Faxe Tun the phone's tunnel takes packets up to 9000 bytes, but only
 * TCP on the TCP lane can use them: everything else still has to fit in one
 * QUIC DATAGRAM. These keep that traffic to the DATAGRAM size:
 *   - bondtun_clamp_syn_mss: TCP that doesn't ride the lane agrees a small
 *     enough segment size when it connects (MSS in SYN and SYN-ACK);
 *   - bondtun_ipv4_fragment: an IPv4 packet that may be fragmented (DF
 *     clear) and doesn't fit is split, as a router would. */
#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* The TCP header's offset when @pkt is IPv4 or IPv6 TCP holding a whole TCP
 * header (first fragment, no IPv6 extension headers), else 0. *seg gets the
 * TCP segment's length from the IP header. */
static size_t
bondtun_tcp_header(const uint8_t *pkt, size_t len, size_t *seg)
{
    size_t off, end;
    if (len >= 20 && (pkt[0] >> 4) == 4) {
        off = (size_t)(pkt[0] & 0x0F) * 4;
        end = (size_t)(pkt[2] << 8 | pkt[3]);
        if (off < 20 || pkt[9] != 6 || ((pkt[6] & 0x1F) | pkt[7]) != 0) return 0;
    } else if (len >= 40 && (pkt[0] >> 4) == 6) {
        off = 40;
        end = 40 + (size_t)(pkt[4] << 8 | pkt[5]);
        if (pkt[6] != 6) return 0;
    } else {
        return 0;
    }
    if (end > len || end < off + 20) return 0;
    size_t doff = (size_t)(pkt[off + 12] >> 4) * 4;
    if (doff < 20 || off + doff > end) return 0;
    *seg = end - off;
    return off;
}

static int
bondtun_is_tcp_syn(const uint8_t *pkt, size_t len)
{
    size_t seg;
    size_t off = bondtun_tcp_header(pkt, len, &seg);
    return off && (pkt[off + 13] & 0x02);
}

/* One's complement sum of the 16-bit words, counted from the TCP header's
 * start, that hold bytes [pos, pos+2); a missing last byte counts as 0. */
static uint32_t
bondtun_tcp_words(const uint8_t *tcp, size_t seg, size_t pos)
{
    uint32_t s = 0;
    for (size_t w = pos & ~(size_t)1; w < pos + 2; w += 2)
        s += (uint32_t)(tcp[w] << 8 | (w + 1 < seg ? tcp[w + 1] : 0));
    return s;
}

static uint16_t
bondtun_fold(uint32_t s)
{
    while (s >> 16) s = (s & 0xFFFF) + (s >> 16);
    return (uint16_t)s;
}

/* Lower the MSS option of a TCP SYN or SYN-ACK to @mss_v4 (IPv4) or @mss_v6
 * (IPv6) when it is higher, updating the TCP checksum (RFC 1624). Returns 1
 * when the packet changed. */
static int
bondtun_clamp_syn_mss(uint8_t *pkt, size_t len, int mss_v4, int mss_v6)
{
    size_t seg;
    size_t off = bondtun_tcp_header(pkt, len, &seg);
    if (!off) return 0;
    uint8_t *tcp = pkt + off;
    if (!(tcp[13] & 0x02)) return 0;
    int want = (pkt[0] >> 4) == 4 ? mss_v4 : mss_v6;
    if (want < 64 || want > 0xFFFF) return 0;

    size_t doff = (size_t)(tcp[12] >> 4) * 4;
    for (size_t i = 20; i < doff;) {
        uint8_t kind = tcp[i];
        if (kind == 0) break;
        if (kind == 1) {
            i++;
            continue;
        }
        if (i + 1 >= doff) break;
        size_t olen = tcp[i + 1];
        if (olen < 2 || i + olen > doff) break;
        if (kind == 2 && olen == 4) {
            if ((tcp[i + 2] << 8 | tcp[i + 3]) <= want) return 0;
            uint32_t old = bondtun_tcp_words(tcp, seg, i + 2);
            tcp[i + 2] = (uint8_t)(want >> 8);
            tcp[i + 3] = (uint8_t)want;
            uint32_t neu = bondtun_tcp_words(tcp, seg, i + 2);
            uint32_t hc = (uint32_t)(tcp[16] << 8 | tcp[17]);
            uint16_t sum = bondtun_fold((~hc & 0xFFFF) + (~bondtun_fold(old) & 0xFFFF) +
                                        bondtun_fold(neu));
            tcp[16] = (uint8_t)(~sum >> 8);
            tcp[17] = (uint8_t)~sum;
            return 1;
        }
        i += olen;
    }
    return 0;
}

/* Split an IPv4 packet longer than @mtu, with DF clear, into fragments of
 * at most @mtu bytes (at most 2048), handing each to @emit. A packet that is
 * itself a fragment keeps its offset and its more-fragments bit on the last
 * piece. Returns the number of fragments, 0 when it wasn't split (fits, DF
 * set, or malformed). */
static int
bondtun_ipv4_fragment(const uint8_t *pkt, size_t len, int mtu,
                      void (*emit)(const uint8_t *frag, size_t len, void *ctx), void *ctx)
{
    if (len < 20 || (pkt[0] >> 4) != 4) return 0;
    size_t ihl = (size_t)(pkt[0] & 0x0F) * 4;
    size_t tot = (size_t)(pkt[2] << 8 | pkt[3]);
    if (ihl < 20 || tot < ihl || tot > len) return 0;
    unsigned fo = (unsigned)(pkt[6] << 8 | pkt[7]);
    if (fo & 0x4000) return 0;
    if (mtu <= 0 || tot <= (size_t)mtu) return 0;

    uint8_t buf[2048];
    size_t room = (size_t)mtu < sizeof buf ? (size_t)mtu : sizeof buf;
    if (room < ihl + 8) return 0;
    size_t chunk = (room - ihl) & ~(size_t)7;
    size_t data = tot - ihl, start = (size_t)(fo & 0x1FFF) * 8;
    if (start + data > 0xFFFF) return 0;

    int n = 0;
    for (size_t pos = 0; pos < data; pos += chunk) {
        size_t piece = data - pos < chunk ? data - pos : chunk;
        int last = pos + piece >= data;
        size_t flen = ihl + piece;
        unsigned nfo = (unsigned)((start + pos) / 8) | (fo & 0x8000);
        if (!last || (fo & 0x2000)) nfo |= 0x2000;
        memcpy(buf, pkt, ihl);
        memcpy(buf + ihl, pkt + ihl + pos, piece);
        buf[2] = (uint8_t)(flen >> 8), buf[3] = (uint8_t)flen;
        buf[6] = (uint8_t)(nfo >> 8), buf[7] = (uint8_t)nfo;
        buf[10] = buf[11] = 0;
        uint32_t s = 0;
        for (size_t i = 0; i < ihl; i += 2) s += (uint32_t)(buf[i] << 8 | buf[i + 1]);
        uint16_t hc = (uint16_t)~bondtun_fold(s);
        buf[10] = (uint8_t)(hc >> 8), buf[11] = (uint8_t)hc;
        emit(buf, flen, ctx);
        n++;
    }
    return n;
}
