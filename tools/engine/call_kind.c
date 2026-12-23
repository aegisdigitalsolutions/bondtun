/* Bondtun (tools/engine-patches.sh section 15): is this packet a call's?
 * SIP signalling by its port (UDP 5060 and 5061), and its audio by its shape,
 * because the two ends pick the audio's ports for each call: UDP between
 * ports 1024 and up, at most 400 bytes of payload (voice, not video), RTP
 * version 2 (SRTP has the same header) with an audio or dynamic payload type,
 * or RTCP. QUIC, DNS and video don't look like this. SIP over TCP can't be
 * told apart from other TCP here and isn't covered.
 * Pasted into mqvpn_client.c and mqvpn_server.c;
 * tools/engine/call_line_test.c. */
#include <stddef.h>
#include <stdint.h>

#define BT_CALL_NONE 0
#define BT_CALL_SIGNAL 1
#define BT_CALL_AUDIO 2
#define BT_RTP_MAX_PAYLOAD 400

static int
bt_call_kind(const uint8_t *pkt, size_t len)
{
    if (!pkt || len < 1) return BT_CALL_NONE;
    size_t off;
    if ((pkt[0] >> 4) == 4) {
        if (len < 20 || pkt[9] != 17) return BT_CALL_NONE;
        if ((((unsigned)pkt[6] << 8 | pkt[7]) & 0x3fff) != 0) return BT_CALL_NONE; /* fragment */
        off = (size_t)(pkt[0] & 0x0f) * 4;
        if (off < 20) return BT_CALL_NONE;
    } else if ((pkt[0] >> 4) == 6) {
        if (len < 40 || pkt[6] != 17) return BT_CALL_NONE;
        off = 40;
    } else {
        return BT_CALL_NONE;
    }
    if (len < off + 8) return BT_CALL_NONE;
    unsigned sport = (unsigned)pkt[off] << 8 | pkt[off + 1];
    unsigned dport = (unsigned)pkt[off + 2] << 8 | pkt[off + 3];
    if (sport == 5060 || sport == 5061 || dport == 5060 || dport == 5061)
        return BT_CALL_SIGNAL;
    size_t payload = len - off - 8;
    if (sport < 1024 || dport < 1024 || payload < 12 || payload > BT_RTP_MAX_PAYLOAD)
        return BT_CALL_NONE;
    const uint8_t *r = pkt + off + 8;
    if ((r[0] >> 6) != 2) return BT_CALL_NONE;
    if (r[1] >= 200 && r[1] <= 204) return BT_CALL_AUDIO; /* RTCP */
    unsigned pt = r[1] & 0x7f;
    return pt <= 34 || pt >= 96 ? BT_CALL_AUDIO : BT_CALL_NONE;
}
