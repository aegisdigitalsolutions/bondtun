/* Bondtun (tools/engine-patches.sh 13): one phone's own BBR2/BBR numbers on
 * the server. Pasted at the end of xquic's xqc_send_ctl.c.
 *
 * xquic keeps the numbers as one set per program (cc_knobs.c). A phone with
 * "ask the server to match" on sends the numbers its profile sets (the
 * bondtun-cc request header); the server keeps them with that connection
 * (xqc_bondtun_conn_set_cc) and, every time xquic calls a connection's
 * congestion control (xqc_bt_cc, which every call site goes through), the
 * numbers in force become that connection's: its own where the phone set
 * one, the server's for the rest. One phone's numbers never reach another's
 * connection, and the server's own set (bondtun.conf, bondtun-tune) stays
 * its own: every setter puts it back first (BT_CC_LOAD_DEFAULTS). A program
 * that never attaches a set (the phones) never swaps anything. */

int xqc_bondtun_bbr2_count(void);
int xqc_bondtun_bbr2_index(const char *name);
int xqc_bondtun_bbr2_check(int i, double value);
void xqc_bondtun_bbr2_save(double *out);
void xqc_bondtun_bbr2_restore(const double *in);
void xqc_bondtun_bbr2_put(int i, double value);
int xqc_bondtun_bbr2_describe(char *buf, size_t len, size_t used, const char *algo);
int xqc_bondtun_bbr_count(void);
int xqc_bondtun_bbr_index(const char *name);
int xqc_bondtun_bbr_check(int i, double value);
void xqc_bondtun_bbr_save(double *out);
void xqc_bondtun_bbr_restore(const double *in);
void xqc_bondtun_bbr_put(int i, double value);
int xqc_bondtun_bbr_describe(char *buf, size_t len, size_t used, const char *algo);

#define BT_CC_MAX 96 /* numbers per algorithm, at most (cc_knobs.tsv) */

typedef struct {
    double v[2][BT_CC_MAX];   /* [0] bbr2, [1] bbr, profile units */
    uint8_t has[2][BT_CC_MAX];
} xqc_bondtun_cc_set_t;

static const xqc_bondtun_cc_set_t *bt_cc_cur;      /* the set in force; NULL: the server's */
static double bt_cc_own[2][BT_CC_MAX];             /* the server's, while another is in force */

void
xqc_bondtun_cc_load(const void *p)
{
    const xqc_bondtun_cc_set_t *s = p;
    if (s == bt_cc_cur) return;
    if (bt_cc_cur == NULL) {
        xqc_bondtun_bbr2_save(bt_cc_own[0]);
        xqc_bondtun_bbr_save(bt_cc_own[1]);
    } else {
        xqc_bondtun_bbr2_restore(bt_cc_own[0]);
        xqc_bondtun_bbr_restore(bt_cc_own[1]);
    }
    if (s) {
        for (int i = 0; i < BT_CC_MAX; i++) {
            if (s->has[0][i]) xqc_bondtun_bbr2_put(i, s->v[0][i]);
            if (s->has[1][i]) xqc_bondtun_bbr_put(i, s->v[1][i]);
        }
    }
    bt_cc_cur = s;
}

const xqc_cong_ctrl_callback_t *
xqc_bt_cc(xqc_send_ctl_t *ctl)
{
    xqc_bondtun_cc_load(ctl->ctl_conn ? ctl->ctl_conn->bt_cc_knobs : NULL);
    return ctl->ctl_cong_callback;
}

/* The connection is going: its set must not stay in force (its memory goes
 * with the connection's pool, and another set could get its address). */
void
xqc_bondtun_cc_forget(const void *p)
{
    if (p && p == bt_cc_cur) xqc_bondtun_cc_load(NULL);
}

static int
bt_cc_append(char *out, size_t len, size_t *used, const char *text, size_t n)
{
    if (!out || *used + n + 1 > len) return -1;
    memcpy(out + *used, text, n);
    *used += n;
    out[*used] = '\0';
    return 0;
}

/* Parses "algo.key=value;..." (the bondtun-cc header) and attaches what it
 * can to the connection. report gets "used=N;refused=algo.key:why,...", why
 * being unknown (no such number on this server) or impossible (below the
 * lowest, too big for the engine, not a number). Returns how many numbers
 * the connection now runs, or -1 (nothing attached). */
XQC_EXPORT_PUBLIC_API int
xqc_bondtun_conn_set_cc(xqc_connection_t *conn, const char *text, size_t text_len, char *report,
                        size_t report_len)
{
    xqc_bondtun_cc_set_t *set;
    size_t used = 0, i = 0;
    int applied = 0;
    char refused[1024] = "";
    size_t refused_used = 0;

    if (report && report_len) report[0] = '\0';
    if (!conn || !text) return -1;
    set = xqc_pcalloc(conn->conn_pool, sizeof(*set));
    if (!set) return -1;

    while (i < text_len) {
        size_t start = i, end;
        while (i < text_len && text[i] != ';') i++;
        end = i++;
        while (start < end && text[start] == ' ') start++;
        if (start >= end) continue;

        char item[128], *eq, *dot, *num_end;
        size_t n = end - start;
        if (n >= sizeof item) n = sizeof item - 1;
        memcpy(item, text + start, n);
        item[n] = '\0';
        eq = strchr(item, '=');
        dot = strchr(item, '.');
        const char *why = NULL;
        int a = -1, k = -1;
        double value = 0;
        if (eq) *eq = '\0';
        if (!eq || !dot || dot > eq) {
            why = "unknown";
        } else {
            *dot = '\0';
            a = strcmp(item, "bbr2") == 0 ? 0 : strcmp(item, "bbr") == 0 ? 1 : -1;
            k = a == 0 ? xqc_bondtun_bbr2_index(dot + 1)
                : a == 1 ? xqc_bondtun_bbr_index(dot + 1) : -1;
            value = strtod(eq + 1, &num_end);
            if (k < 0 || k >= BT_CC_MAX) why = "unknown";
            else if (num_end == eq + 1 || *num_end != '\0'
                     || (a == 0 ? xqc_bondtun_bbr2_check(k, value)
                                : xqc_bondtun_bbr_check(k, value)) != 0)
                why = "impossible";
            *dot = '.';
        }
        if (why) {
            char r[160];
            int rn = snprintf(r, sizeof r, "%s%s:%s", refused_used ? "," : "", item, why);
            if (rn > 0) bt_cc_append(refused, sizeof refused, &refused_used, r, (size_t)rn);
            continue;
        }
        set->v[a][k] = value;
        set->has[a][k] = 1;
        applied++;
    }

    if (report && report_len) {
        char head[32];
        int hn = snprintf(head, sizeof head, "used=%d;refused=", applied);
        if (hn > 0 && bt_cc_append(report, report_len, &used, head, (size_t)hn) == 0)
            bt_cc_append(report, report_len, &used, refused, refused_used);
    }
    if (applied == 0) return -1;
    if (conn->bt_cc_knobs == bt_cc_cur) xqc_bondtun_cc_load(NULL);
    conn->bt_cc_knobs = set;
    return applied;
}

/* The phone's side: "algo.key=value;..." for every number its profile set,
 * for the bondtun-cc header. Returns the length, 0 when the profile sets
 * none, or -1 when buf is too small. */
XQC_EXPORT_PUBLIC_API int
xqc_bondtun_cc_describe(char *buf, size_t len)
{
    int n;
    if (!buf || !len) return -1;
    buf[0] = '\0';
    n = xqc_bondtun_bbr2_describe(buf, len, 0, "bbr2");
    if (n < 0) return -1;
    n = xqc_bondtun_bbr_describe(buf, len, (size_t)n, "bbr");
    return n;
}
