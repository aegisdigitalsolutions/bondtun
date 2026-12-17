/* Bondtun (tools/engine-patches.sh section 14): a call's audio, on any port.
 * A SIP call's sound (RTP, or SRTP: same header) runs on ports the two ends
 * pick per call, so a port list can't name it. This knows it by its shape:
 * UDP between ports 1024 and up (never DNS and the like), a small datagram
 * (at most 400 bytes of payload: voice, not video), RTP version 2 and an
 * audio or dynamic payload type (or RTCP's sender/receiver reports). QUIC
 * never looks like this (its first byte is 0x40-0x7f or 0xc0-0xff).
 * Pasted into the engine's redundant_tx.c (copies from the phone) and,
 * with voice_match.c, mqvpn_server.c (copies to the phone);
 * tools/engine/voice_match_test.c builds it alone. */
#include <stddef.h>
#include <stdint.h>

#define BT_RTP_MAX_PAYLOAD 400

static int
bt_rtp_voice(const uint8_t *pkt, size_t len)
{
    if (!pkt || len < 1) return 0;
    size_t off;
    if ((pkt[0] >> 4) == 4) {
        if (len < 20 || pkt[9] != 17) return 0;
        if ((((unsigned)pkt[6] << 8 | pkt[7]) & 0x3fff) != 0) return 0; /* any fragment */
        off = (size_t)(pkt[0] & 0x0f) * 4;
        if (off < 20) return 0;
    } else if ((pkt[0] >> 4) == 6) {
        if (len < 40 || pkt[6] != 17) return 0;
        off = 40;
    } else {
        return 0;
    }
    if (len < off + 8 + 12) return 0; /* UDP header + RTP's fixed 12 */
    uint16_t sport = (uint16_t)((pkt[off] << 8) | pkt[off + 1]);
    uint16_t dport = (uint16_t)((pkt[off + 2] << 8) | pkt[off + 3]);
    if (sport < 1024 || dport < 1024) return 0;
    size_t payload = len - off - 8;
    if (payload > BT_RTP_MAX_PAYLOAD) return 0;
    const uint8_t *r = pkt + off + 8;
    if ((r[0] >> 6) != 2) return 0;
    unsigned b1 = r[1];
    if (b1 >= 200 && b1 <= 204) return 1; /* RTCP SR, RR, SDES, BYE, APP */
    unsigned pt = b1 & 0x7f;
    return pt <= 34 || pt >= 96; /* audio/video static types, or dynamic */
}
