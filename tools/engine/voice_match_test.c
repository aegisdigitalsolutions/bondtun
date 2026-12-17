/* Tests for voice_match.c (which packets the server copies onto every line of
 * a phone), built alone: cc -std=c11 -Wall -Wextra -Werror. */
#include <stdio.h>
#include <string.h>

#include "voice_match.c"

static int failed;
#define CHECK(cond, what)                                                                    \
    do {                                                                                     \
        if (!(cond)) {                                                                       \
            printf("FAIL: %s\n", what);                                                      \
            failed++;                                                                        \
        }                                                                                    \
    } while (0)

/* An IPv4 packet: proto, source and destination port, fragment field. */
static size_t
v4(uint8_t *p, uint8_t proto, uint16_t sport, uint16_t dport, uint16_t frag)
{
    memset(p, 0, 28);
    p[0] = 0x45;
    p[6] = (uint8_t)(frag >> 8), p[7] = (uint8_t)frag;
    p[9] = proto;
    p[20] = (uint8_t)(sport >> 8), p[21] = (uint8_t)sport;
    p[22] = (uint8_t)(dport >> 8), p[23] = (uint8_t)dport;
    return 28;
}

static size_t
v6(uint8_t *p, uint8_t next, uint16_t sport)
{
    memset(p, 0, 48);
    p[0] = 0x60;
    p[6] = next;
    p[40] = (uint8_t)(sport >> 8), p[41] = (uint8_t)sport;
    return 48;
}

int
main(void)
{
    uint8_t p[64];
    size_t n;

    n = v4(p, 17, 4500, 61000, 0);
    CHECK(bt_voice_match(bt_voice_ports, bt_voice_nports, p, n), "Wi-Fi Calling from 4500 is voice");
    n = v4(p, 17, 500, 61000, 0);
    CHECK(bt_voice_match(bt_voice_ports, bt_voice_nports, p, n), "IKE from 500 is voice");
    n = v4(p, 17, 5060, 61000, 0);
    CHECK(bt_voice_match(bt_voice_ports, bt_voice_nports, p, n), "SIP from 5060 is voice");
    n = v4(p, 17, 443, 4500, 0);
    CHECK(!bt_voice_match(bt_voice_ports, bt_voice_nports, p, n), "matched by source port, not destination");
    n = v4(p, 6, 4500, 61000, 0);
    CHECK(!bt_voice_match(bt_voice_ports, bt_voice_nports, p, n), "TCP is never copied");
    n = v4(p, 17, 4500, 61000, 0x2000);
    CHECK(bt_voice_match(bt_voice_ports, bt_voice_nports, p, n), "first fragment still has its UDP header");
    n = v4(p, 17, 4500, 61000, 0x0010);
    CHECK(!bt_voice_match(bt_voice_ports, bt_voice_nports, p, n), "a later fragment has no UDP header");
    n = v4(p, 17, 4500, 61000, 0);
    CHECK(!bt_voice_match(bt_voice_ports, bt_voice_nports, p, 24), "too short for the UDP header");
    p[0] = 0x44;
    CHECK(!bt_voice_match(bt_voice_ports, bt_voice_nports, p, n), "a bad IPv4 header length");

    n = v6(p, 17, 4500);
    CHECK(bt_voice_match(bt_voice_ports, bt_voice_nports, p, n), "IPv6 Wi-Fi Calling is voice");
    n = v6(p, 0, 4500);
    CHECK(!bt_voice_match(bt_voice_ports, bt_voice_nports, p, n), "IPv6 with an extension header first: left alone");
    n = v6(p, 17, 53);
    CHECK(!bt_voice_match(bt_voice_ports, bt_voice_nports, p, n), "IPv6 DNS is not voice");

    uint16_t mine[] = {10000, 10001};
    mqvpn_bondtun_set_voice_ports(mine, 2);
    n = v4(p, 17, 10001, 5000, 0);
    CHECK(bt_voice_match(bt_voice_ports, bt_voice_nports, p, n), "bondtun.conf ports replace the defaults");
    n = v4(p, 17, 4500, 5000, 0);
    CHECK(!bt_voice_match(bt_voice_ports, bt_voice_nports, p, n), "and the defaults are gone");
    mqvpn_bondtun_set_voice_ports(NULL, 0);
    n = v4(p, 17, 10001, 5000, 0);
    CHECK(!bt_voice_match(bt_voice_ports, bt_voice_nports, p, n), "off copies nothing");
    uint16_t many[20];
    for (int i = 0; i < 20; i++) many[i] = (uint16_t)(20000 + i);
    mqvpn_bondtun_set_voice_ports(many, 20);
    CHECK(bt_voice_nports == 16, "at most 16 ports");

    if (failed) return 1;
    printf("voice_match: all passed\n");
    return 0;
}
