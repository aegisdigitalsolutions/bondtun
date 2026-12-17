/* Bondtun (tools/engine-patches.sh section 13): which packets the server
 * copies onto every line of a phone. UDP whose SOURCE port is a voice port:
 * what a call's far end sends back to the phone. Wi-Fi Calling's IPsec (4500)
 * and IKE (500), and SIP (5060), unless bondtun.conf [Send] voice-ports says
 * otherwise ("off", or up to 16 ports), and a SIP call's audio on any port
 * (rtp_voice.c, pasted just before this). Pasted into mqvpn_server.c;
 * tools/engine/voice_match_test.c builds it alone. */
#include <stddef.h>
#include <stdint.h>

#define BT_VOICE_MAX_PORTS 16
static uint16_t bt_voice_ports[BT_VOICE_MAX_PORTS] = {4500, 500, 5060};
static int bt_voice_nports = 3;

/* n ports from ports[] (n == 0: off; more than 16: the first 16). */
void mqvpn_bondtun_set_voice_ports(const uint16_t *ports, int n);
void
mqvpn_bondtun_set_voice_ports(const uint16_t *ports, int n)
{
    if (n < 0 || (n > 0 && !ports)) return;
    if (n > BT_VOICE_MAX_PORTS) n = BT_VOICE_MAX_PORTS;
    for (int i = 0; i < n; i++) bt_voice_ports[i] = ports[i];
    bt_voice_nports = n;
}

/* 1 when pkt is UDP (IPv4 and not a later fragment, or IPv6 with UDP as its
 * first header) from one of the n ports. */
static int
bt_voice_match(const uint16_t *ports, int n, const uint8_t *pkt, size_t len)
{
    if (n <= 0 || !pkt || len < 1) return 0;
    if (bt_rtp_voice(pkt, len)) return 1; /* section 14: a call's audio, any port */
    size_t off;
    int ver = pkt[0] >> 4;
    if (ver == 4) {
        if (len < 20 || pkt[9] != 17) return 0;
        off = (size_t)(pkt[0] & 0x0f) * 4;
        if (off < 20) return 0;
        if ((((pkt[6] & 0x1f) << 8) | pkt[7]) != 0) return 0; /* later fragment: no UDP header */
    } else if (ver == 6) {
        if (len < 40 || pkt[6] != 17) return 0;
        off = 40;
    } else {
        return 0;
    }
    if (len < off + 8) return 0;
    uint16_t sport = (uint16_t)((pkt[off] << 8) | pkt[off + 1]);
    for (int i = 0; i < n; i++)
        if (ports[i] == sport) return 1;
    return 0;
}
