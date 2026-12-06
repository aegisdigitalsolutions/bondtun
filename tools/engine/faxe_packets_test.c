/* Tests for faxe_packets.c, the packet helpers behind Faxe Tun.
 *   cc -std=c11 -Wall -Wextra -Werror -o faxe_test tools/engine/faxe_packets_test.c && ./faxe_test
 * CI runs this before patching the engine (.github/workflows/android-apk.yml). */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "faxe_packets.c"

static int failures = 0;
#define CHECK(cond)                                                      \
    do {                                                                 \
        if (!(cond)) {                                                   \
            printf("    %s:%d: %s\n", __FILE__, __LINE__, #cond);        \
            failures++;                                                  \
            return;                                                      \
        }                                                                \
    } while (0)
#define RUN(t)                                                           \
    do {                                                                 \
        int before = failures;                                           \
        t();                                                             \
        printf("%s %s\n", failures == before ? "ok  " : "FAIL", #t);     \
    } while (0)

/* ---- checksums, computed the slow way to check the helpers' fast ones ---- */

static uint32_t sum16(const uint8_t *p, size_t n, uint32_t s)
{
    for (size_t i = 0; i + 1 < n; i += 2) s += (uint32_t)(p[i] << 8 | p[i + 1]);
    if (n & 1) s += (uint32_t)(p[n - 1] << 8);
    return s;
}

static uint16_t fold(uint32_t s)
{
    while (s >> 16) s = (s & 0xFFFF) + (s >> 16);
    return (uint16_t)s;
}

/* Pseudo-header + segment with the checksum field as it is: 0xFFFF when right. */
static uint16_t tcp_sum(const uint8_t *pkt)
{
    uint32_t s;
    const uint8_t *seg;
    size_t seglen;
    if ((pkt[0] >> 4) == 4) {
        size_t ihl = (size_t)(pkt[0] & 15) * 4;
        size_t tot = (size_t)(pkt[2] << 8 | pkt[3]);
        seg = pkt + ihl;
        seglen = tot - ihl;
        s = sum16(pkt + 12, 8, 0) + 6 + (uint32_t)seglen;
    } else {
        seglen = (size_t)(pkt[4] << 8 | pkt[5]);
        seg = pkt + 40;
        s = sum16(pkt + 8, 32, 0) + (uint32_t)seglen + 6;
    }
    return fold(sum16(seg, seglen, s));
}

static void set_tcp_csum(uint8_t *pkt)
{
    size_t off = (pkt[0] >> 4) == 4 ? (size_t)(pkt[0] & 15) * 4 : 40;
    pkt[off + 16] = pkt[off + 17] = 0;
    uint16_t c = (uint16_t)~tcp_sum(pkt);
    pkt[off + 16] = (uint8_t)(c >> 8);
    pkt[off + 17] = (uint8_t)c;
}

static int ipv4_hdr_ok(const uint8_t *pkt)
{
    return fold(sum16(pkt, (size_t)(pkt[0] & 15) * 4, 0)) == 0xFFFF;
}

static void set_ipv4_csum(uint8_t *pkt)
{
    pkt[10] = pkt[11] = 0;
    uint16_t c = (uint16_t)~fold(sum16(pkt, (size_t)(pkt[0] & 15) * 4, 0));
    pkt[10] = (uint8_t)(c >> 8);
    pkt[11] = (uint8_t)c;
}

/* ---- packets ---- */

static void tcp_hdr(uint8_t *t, uint8_t flags, const uint8_t *opts, size_t optlen, size_t payload)
{
    size_t doff = 20 + optlen;
    t[0] = 0xC0, t[1] = 0x01; /* 49153 */
    t[2] = 0x01, t[3] = 0xBB; /* 443 */
    t[4] = 1, t[5] = 2, t[6] = 3, t[7] = 4;
    t[12] = (uint8_t)((doff / 4) << 4);
    t[13] = flags;
    t[14] = 0xFF, t[15] = 0xFF;
    memcpy(t + 20, opts, optlen);
    for (size_t i = 0; i < payload; i++) t[doff + i] = (uint8_t)(i * 7 + 1);
}

/* IPv4 TCP from 10.8.0.2 to 93.184.216.34, DF set; @optlen a multiple of 4. */
static size_t v4_tcp(uint8_t *b, uint8_t flags, const uint8_t *opts, size_t optlen, size_t payload)
{
    size_t tot = 20 + 20 + optlen + payload;
    memset(b, 0, tot);
    b[0] = 0x45, b[2] = (uint8_t)(tot >> 8), b[3] = (uint8_t)tot;
    b[6] = 0x40, b[8] = 64, b[9] = 6;
    b[12] = 10, b[13] = 8, b[14] = 0, b[15] = 2;
    b[16] = 93, b[17] = 184, b[18] = 216, b[19] = 34;
    tcp_hdr(b + 20, flags, opts, optlen, payload);
    set_ipv4_csum(b);
    set_tcp_csum(b);
    return tot;
}

/* IPv6 TCP from fd00::2 to 2001:db8::1. */
static size_t v6_tcp(uint8_t *b, uint8_t flags, const uint8_t *opts, size_t optlen, size_t payload)
{
    size_t plen = 20 + optlen + payload, tot = 40 + plen;
    memset(b, 0, tot);
    b[0] = 0x60, b[4] = (uint8_t)(plen >> 8), b[5] = (uint8_t)plen, b[6] = 6, b[7] = 64;
    b[8] = 0xFD, b[23] = 2;
    b[24] = 0x20, b[25] = 0x01, b[26] = 0x0D, b[27] = 0xB8, b[39] = 1;
    tcp_hdr(b + 40, flags, opts, optlen, payload);
    set_tcp_csum(b);
    return tot;
}

/* IPv4 UDP (id 0x1234) with @frag in the flags/fragment-offset field. */
static size_t v4_udp(uint8_t *b, size_t payload, uint16_t frag)
{
    size_t tot = 20 + 8 + payload;
    memset(b, 0, tot);
    b[0] = 0x45, b[2] = (uint8_t)(tot >> 8), b[3] = (uint8_t)tot;
    b[4] = 0x12, b[5] = 0x34, b[6] = (uint8_t)(frag >> 8), b[7] = (uint8_t)frag;
    b[8] = 64, b[9] = 17;
    b[12] = 10, b[13] = 8, b[14] = 0, b[15] = 2;
    b[16] = 93, b[17] = 184, b[18] = 216, b[19] = 34;
    b[20] = 0xC0, b[21] = 0x02, b[22] = 0x13, b[23] = 0x88;
    b[24] = (uint8_t)((8 + payload) >> 8), b[25] = (uint8_t)(8 + payload);
    for (size_t i = 0; i < payload; i++) b[28 + i] = (uint8_t)(i * 13 + 5);
    set_ipv4_csum(b);
    return tot;
}

/* MSS 8960, NOP, window scale 8, NOP NOP, timestamps: MSS value at TCP offset 22. */
static const uint8_t OPT_STD[20] = {2, 4, 0x23, 0x00, 1, 3, 3, 8, 1, 1, 8, 10, 0, 0, 0, 9, 0, 0, 0, 0};
/* NOP first: MSS value at TCP offset 23 (odd). */
static const uint8_t OPT_ODD[8] = {1, 2, 4, 0x23, 0x00, 1, 1, 1};
/* MSS 1440, NOP NOP, SACK permitted. */
static const uint8_t OPT_V6[8] = {2, 4, 0x05, 0xA0, 1, 1, 4, 2};
/* MSS 1000 only. */
static const uint8_t OPT_SMALL[4] = {2, 4, 0x03, 0xE8};

static int mss_at(const uint8_t *p, size_t at, int want)
{
    return p[at] == (uint8_t)(want >> 8) && p[at + 1] == (uint8_t)want;
}

/* ---- MSS clamp ---- */

static void syn_v4_mss_is_lowered(void)
{
    uint8_t b[256];
    size_t n = v4_tcp(b, 0x02, OPT_STD, sizeof OPT_STD, 0);
    CHECK(tcp_sum(b) == 0xFFFF && ipv4_hdr_ok(b));
    CHECK(bondtun_is_tcp_syn(b, n));
    CHECK(bondtun_clamp_syn_mss(b, n, 1134, 1114) == 1);
    CHECK(mss_at(b, 20 + 22, 1134));
    CHECK(tcp_sum(b) == 0xFFFF);
    CHECK(ipv4_hdr_ok(b));
}

static void syn_v4_mss_at_odd_offset(void)
{
    uint8_t b[256];
    size_t n = v4_tcp(b, 0x02, OPT_ODD, sizeof OPT_ODD, 0);
    CHECK(bondtun_clamp_syn_mss(b, n, 1134, 1114) == 1);
    CHECK(mss_at(b, 20 + 23, 1134));
    CHECK(tcp_sum(b) == 0xFFFF);
}

static void syn_with_odd_length_data(void)
{
    uint8_t b[256];
    size_t n = v4_tcp(b, 0x02, OPT_ODD, sizeof OPT_ODD, 31);
    CHECK(bondtun_clamp_syn_mss(b, n, 1200, 1180) == 1);
    CHECK(mss_at(b, 20 + 23, 1200));
    CHECK(tcp_sum(b) == 0xFFFF);
}

static void synack_v6_mss_is_lowered(void)
{
    uint8_t b[256];
    size_t n = v6_tcp(b, 0x12, OPT_V6, sizeof OPT_V6, 0);
    CHECK(tcp_sum(b) == 0xFFFF);
    CHECK(bondtun_is_tcp_syn(b, n));
    CHECK(bondtun_clamp_syn_mss(b, n, 1134, 1114) == 1);
    CHECK(mss_at(b, 40 + 22, 1114));
    CHECK(tcp_sum(b) == 0xFFFF);
}

static void small_mss_is_kept(void)
{
    uint8_t b[256], before[256];
    size_t n = v4_tcp(b, 0x02, OPT_SMALL, sizeof OPT_SMALL, 0);
    memcpy(before, b, n);
    CHECK(bondtun_clamp_syn_mss(b, n, 1134, 1114) == 0);
    CHECK(memcmp(b, before, n) == 0);
}

static void ack_is_kept(void)
{
    uint8_t b[256], before[256];
    size_t n = v4_tcp(b, 0x10, OPT_STD, sizeof OPT_STD, 0);
    memcpy(before, b, n);
    CHECK(!bondtun_is_tcp_syn(b, n));
    CHECK(bondtun_clamp_syn_mss(b, n, 1134, 1114) == 0);
    CHECK(memcmp(b, before, n) == 0);
}

static void later_fragment_is_kept(void)
{
    uint8_t b[256], before[256];
    size_t n = v4_tcp(b, 0x02, OPT_STD, sizeof OPT_STD, 0);
    b[6] = 0x00, b[7] = 0x01; /* offset 8 */
    set_ipv4_csum(b);
    memcpy(before, b, n);
    CHECK(!bondtun_is_tcp_syn(b, n));
    CHECK(bondtun_clamp_syn_mss(b, n, 1134, 1114) == 0);
    CHECK(memcmp(b, before, n) == 0);
}

static void udp_is_kept(void)
{
    uint8_t b[256], before[256];
    size_t n = v4_udp(b, 40, 0);
    memcpy(before, b, n);
    CHECK(!bondtun_is_tcp_syn(b, n));
    CHECK(bondtun_clamp_syn_mss(b, n, 1134, 1114) == 0);
    CHECK(memcmp(b, before, n) == 0);
}

static void cut_short_is_kept(void)
{
    uint8_t b[256], before[256];
    size_t n = v4_tcp(b, 0x02, OPT_STD, sizeof OPT_STD, 0);
    memcpy(before, b, n);
    CHECK(!bondtun_is_tcp_syn(b, n - 10));
    CHECK(bondtun_clamp_syn_mss(b, n - 10, 1134, 1114) == 0);
    CHECK(bondtun_clamp_syn_mss(b, 30, 1134, 1114) == 0);
    CHECK(memcmp(b, before, n) == 0);
}

static void v6_extension_header_is_kept(void)
{
    uint8_t b[256];
    size_t n = v6_tcp(b, 0x02, OPT_V6, sizeof OPT_V6, 0);
    b[6] = 0; /* hop-by-hop first */
    CHECK(!bondtun_is_tcp_syn(b, n));
    CHECK(bondtun_clamp_syn_mss(b, n, 1134, 1114) == 0);
}

/* ---- IPv4 fragmenting ---- */

typedef struct {
    uint8_t frags[16][2048];
    size_t lens[16];
    int n;
} frags_t;

static void collect(const uint8_t *p, size_t len, void *ctx)
{
    frags_t *f = (frags_t *)ctx;
    if (f->n < 16 && len <= sizeof f->frags[0]) {
        memcpy(f->frags[f->n], p, len);
        f->lens[f->n] = len;
    }
    f->n++;
}

static int frag_off(const uint8_t *p) { return ((p[6] & 0x1F) << 8 | p[7]) * 8; }
static int frag_mf(const uint8_t *p) { return (p[6] & 0x20) != 0; }

static frags_t F;
static uint8_t big[8192], whole[8192];

static void udp_is_split_into_fitting_pieces(void)
{
    memset(&F, 0, sizeof F);
    size_t n = v4_udp(big, 3000 - 28, 0);
    CHECK(bondtun_ipv4_fragment(big, n, 1174, collect, &F) == 3);
    CHECK(F.n == 3);
    static const int offs[3] = {0, 1152, 2304}, mfs[3] = {1, 1, 0};
    size_t got = 0;
    for (int i = 0; i < 3; i++) {
        uint8_t *p = F.frags[i];
        CHECK(F.lens[i] <= 1174);
        CHECK((size_t)(p[2] << 8 | p[3]) == F.lens[i]);
        CHECK(ipv4_hdr_ok(p));
        CHECK(p[4] == 0x12 && p[5] == 0x34 && p[9] == 17);
        CHECK(memcmp(p + 12, big + 12, 8) == 0);
        CHECK(frag_off(p) == offs[i] && frag_mf(p) == mfs[i]);
        memcpy(whole + frag_off(p), p + 20, F.lens[i] - 20);
        got += F.lens[i] - 20;
    }
    CHECK(got == n - 20);
    CHECK(memcmp(whole, big + 20, n - 20) == 0);
}

static void a_fragment_keeps_more_fragments(void)
{
    memset(&F, 0, sizeof F);
    size_t n = v4_udp(big, 2000 - 28, 0x2000 | 400); /* MF, offset 3200 */
    CHECK(bondtun_ipv4_fragment(big, n, 1174, collect, &F) == 2);
    CHECK(frag_off(F.frags[0]) == 3200 && frag_mf(F.frags[0]));
    CHECK(frag_off(F.frags[1]) == 3200 + 1152 && frag_mf(F.frags[1]));
    CHECK(ipv4_hdr_ok(F.frags[1]));
}

static void dont_fragment_is_refused(void)
{
    memset(&F, 0, sizeof F);
    size_t n = v4_udp(big, 2000, 0x4000);
    CHECK(bondtun_ipv4_fragment(big, n, 1174, collect, &F) == 0);
    CHECK(F.n == 0);
}

static void fitting_packet_is_left(void)
{
    memset(&F, 0, sizeof F);
    size_t n = v4_udp(big, 500, 0);
    CHECK(bondtun_ipv4_fragment(big, n, 1174, collect, &F) == 0);
    CHECK(F.n == 0);
}

static void bad_length_is_refused(void)
{
    memset(&F, 0, sizeof F);
    size_t n = v4_udp(big, 2000, 0);
    CHECK(bondtun_ipv4_fragment(big, n - 100, 1174, collect, &F) == 0);
    CHECK(bondtun_ipv4_fragment(big, n, 24, collect, &F) == 0);
    CHECK(F.n == 0);
}

static void pieces_stay_within_the_buffer(void)
{
    memset(&F, 0, sizeof F);
    size_t n = v4_udp(big, 5000 - 28, 0);
    int k = bondtun_ipv4_fragment(big, n, 3000, collect, &F);
    CHECK(k >= 3 && k == F.n);
    size_t got = 0;
    for (int i = 0; i < k; i++) {
        CHECK(F.lens[i] <= 2048);
        memcpy(whole + frag_off(F.frags[i]), F.frags[i] + 20, F.lens[i] - 20);
        got += F.lens[i] - 20;
    }
    CHECK(got == n - 20 && memcmp(whole, big + 20, n - 20) == 0);
}

int main(void)
{
    RUN(syn_v4_mss_is_lowered);
    RUN(syn_v4_mss_at_odd_offset);
    RUN(syn_with_odd_length_data);
    RUN(synack_v6_mss_is_lowered);
    RUN(small_mss_is_kept);
    RUN(ack_is_kept);
    RUN(later_fragment_is_kept);
    RUN(udp_is_kept);
    RUN(cut_short_is_kept);
    RUN(v6_extension_header_is_kept);
    RUN(udp_is_split_into_fitting_pieces);
    RUN(a_fragment_keeps_more_fragments);
    RUN(dont_fragment_is_refused);
    RUN(fitting_packet_is_left);
    RUN(bad_length_is_refused);
    RUN(pieces_stay_within_the_buffer);
    printf("%d failed\n", failures);
    return failures != 0;
}
