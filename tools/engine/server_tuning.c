/* Bondtun (tools/engine-patches.sh section 7): the server's own sending
 * (downloads to your devices), from /etc/mqvpn/bondtun.conf (BONDTUN_CONF
 * overrides the path). The same [BBR2] and [BBR] numbers as a phone's
 * profile, for the congestion control in server.conf ([Multipath] CC), and
 * [Send] for everything the server sends, all your devices together:
 * limit-mbps, follow-percent, follow-window-ms, follow-start-mbps, burst-kb
 * (the budget), queue and fair-queue-kb (the queues before the lines) and
 * hold-limit, and voice-ports (the source ports whose packets go out on
 * every line of a phone, section 13; "off" copies none). Read once when the server starts, before it builds its
 * connection settings (restart it after a change); without the file, and for
 * whatever the file leaves out, everything stays the engine's own.
 * Pasted into platform_linux.c after
 *   #define BT_SET_CC(algo, name, value)   the engine's setter by name
 *   #define BT_SET_LIMITS(l, f, w, s, b)   the send budget (0: the engine's own)
 *   #define BT_SET_QUEUE(packets, bytes)   the queues (0: the engine's own)
 *   #define BT_SET_HOLD(packets)           the hold limit (0: the engine's own)
 *   #define BT_SET_VOICE(ports, n)         the voice ports (n 0: off)
 *   #define BT_LOG(msg)                    one line in the server's log
 * tools/engine/server_tuning_test.c builds it alone. */
#include <ctype.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* [Send]: what each key takes. 0, or leaving it out, is the engine's own
 * (off for limit-mbps and follow-percent). */
static const struct {
    const char *key;
    double lo, hi;
    int whole;
} bt_send_keys[] = {
    {"limit-mbps", 1, 80000, 0},
    {"follow-percent", 1, 1000, 1},
    {"follow-window-ms", 100, 10000, 1},
    {"follow-start-mbps", 1, 10000, 0},
    {"burst-kb", 2, 65536, 1},
    {"queue", 8, 16384, 1},
    {"fair-queue-kb", 16, 65536, 1},
    {"hold-limit", 2, 1024, 1},
};
#define BT_SEND_KEYS ((int)(sizeof bt_send_keys / sizeof bt_send_keys[0]))
/* hold-limit is in MB; a held packet counts as the phones count it
 * (EngineTuning.bytesPerHeldPacket). */
#define BT_BYTES_PER_HELD_PACKET 2200

static char *
bt_trim(char *s)
{
    while (*s == ' ' || *s == '\t') s++;
    char *e = s + strlen(s);
    while (e > s && (e[-1] == ' ' || e[-1] == '\t' || e[-1] == '\n' || e[-1] == '\r')) *--e = '\0';
    return s;
}

/* A number, or true / false (on / off, yes / no) as 1 / 0. 0: not one. */
static int
bt_number(const char *s, double *out)
{
    char *end;
    double v = strtod(s, &end);
    if (end != s && *end == '\0') {
        *out = v;
        return 1;
    }
    if (!strcmp(s, "true") || !strcmp(s, "on") || !strcmp(s, "yes")) {
        *out = 1;
        return 1;
    }
    if (!strcmp(s, "false") || !strcmp(s, "off") || !strcmp(s, "no")) {
        *out = 0;
        return 1;
    }
    return 0;
}

/* Settings applied (the 8 pacing gains count as one), or -1 without the file. */
static int
bondtun_server_tuning(const char *path)
{
    double send[BT_SEND_KEYS] = {0}; /* in bt_send_keys' order and units */
    char line[512], section[32] = "", msg[600];
    int applied = 0;
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    while (fgets(line, sizeof line, f)) {
        char *l = bt_trim(line);
        if (!*l || *l == '#' || *l == ';') continue;
        if (*l == '[') {
            char *end = strchr(l, ']');
            size_t n = end ? (size_t)(end - l - 1) : 0;
            if (n >= sizeof section) n = sizeof section - 1;
            for (size_t i = 0; i < n; i++) section[i] = (char)tolower((unsigned char)l[1 + i]);
            section[n] = '\0';
            if (strcmp(section, "bbr2") && strcmp(section, "bbr") && strcmp(section, "send")) {
                snprintf(msg, sizeof msg, "bondtun.conf: [%.*s] is not a Bondtun section, ignored",
                         (int)n, l + 1);
                BT_LOG(msg);
            }
            continue;
        }
        char *eq = strchr(l, '=');
        if (!eq) {
            snprintf(msg, sizeof msg, "bondtun.conf: \"%s\" is not key = value, ignored", l);
            BT_LOG(msg);
            continue;
        }
        *eq = '\0';
        char *key = bt_trim(l), *val = bt_trim(eq + 1);
        if (!strcmp(section, "bbr2") || !strcmp(section, "bbr")) {
            int ok = 1;
            if (!strcmp(key, "pacing-gains")) {
                char list[256], *p = list;
                int i = 0;
                snprintf(list, sizeof list, "%s", val);
                while (ok && i < 8 && *p) {
                    char *end, name[24];
                    double v = strtod(p, &end);
                    if (end == p) break;
                    snprintf(name, sizeof name, "pacing-gain-%d", ++i);
                    if (BT_SET_CC(section, name, v) != 0) ok = 0;
                    p = end;
                    while (*p == ',' || *p == ' ' || *p == '\t') p++;
                }
                ok = ok && i == 8 && !*p;
            } else {
                double v;
                ok = bt_number(val, &v) && BT_SET_CC(section, key, v) == 0;
            }
            snprintf(msg, sizeof msg, "bondtun.conf: %s.%s = %s%s", section, key, val,
                     ok ? "" : " refused (not a number it takes, or out of range)");
            BT_LOG(msg);
            if (ok) applied++;
        } else if (!strcmp(section, "send") && !strcmp(key, "voice-ports")) {
            /* "off", or up to 16 ports 1-65535 separated by commas */
            uint16_t ports[16];
            int np = 0, ok = 1;
            if (strcmp(val, "off") && strcmp(val, "none")) {
                char buf[256];
                snprintf(buf, sizeof buf, "%s", val);
                for (char *t = strtok(buf, ","); t && ok; t = strtok(NULL, ",")) {
                    char *e;
                    t = bt_trim(t);
                    long p = strtol(t, &e, 10);
                    if (e == t || *e || p < 1 || p > 65535 || np == 16) ok = 0;
                    else ports[np++] = (uint16_t)p;
                }
                if (!np) ok = 0;
            }
            if (ok) {
                BT_SET_VOICE(ports, np);
                snprintf(msg, sizeof msg, "bondtun.conf: send.voice-ports = %s", val);
                applied++;
            } else {
                snprintf(msg, sizeof msg, "bondtun.conf: send.voice-ports = %s refused (off, or up to 16 ports)", val);
            }
            BT_LOG(msg);
        } else if (!strcmp(section, "send")) {
            int k = 0;
            double v = 0;
            while (k < BT_SEND_KEYS && strcmp(key, bt_send_keys[k].key)) k++;
            int ok = k < BT_SEND_KEYS && bt_number(val, &v)
                     && (v == 0 || (v >= bt_send_keys[k].lo && v <= bt_send_keys[k].hi
                                    && (!bt_send_keys[k].whole || v == (double)(long long)v)));
            if (ok) {
                send[k] = v;
                snprintf(msg, sizeof msg, "bondtun.conf: send.%s = %s", key, val);
            } else if (k < BT_SEND_KEYS) {
                snprintf(msg, sizeof msg, "bondtun.conf: send.%s = %s refused (0, or %s %g to %g)", key,
                         val, bt_send_keys[k].whole ? "a whole number" : "a number", bt_send_keys[k].lo,
                         bt_send_keys[k].hi);
            } else {
                snprintf(msg, sizeof msg, "bondtun.conf: send.%s = %s refused (not a [Send] key)", key, val);
            }
            BT_LOG(msg);
            if (ok) applied++;
        }
    }
    fclose(f);
    BT_SET_LIMITS((uint64_t)(send[0] * 1e6), (uint32_t)send[1], (uint32_t)send[2],
                  (uint64_t)(send[3] * 1e6), (uint32_t)(send[4] * 1024));
    BT_SET_QUEUE((uint32_t)send[5], (size_t)send[6] * 1024);
    BT_SET_HOLD((uint32_t)((uint64_t)send[7] * 1048576 / BT_BYTES_PER_HELD_PACKET));
    snprintf(msg, sizeof msg, "bondtun.conf: %d settings in effect", applied);
    BT_LOG(msg);
    return applied;
}
