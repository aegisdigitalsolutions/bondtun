/* Bondtun (tools/engine-patches.sh): a congestion control's numbers as
 * settings. Pasted at the end of xqc_bbr2.c and xqc_bbr.c, after
 *   #define BT_FN(n)     the algorithm's function name for n
 *   #define BT_KNOB_LIST the table's rows, from tools/engine/cc_knobs.tsv
 * Every number starts at the protocol's own value. The phone resets them all
 * and sets the profile's before each connection; a profile that leaves one
 * out gets the protocol's. tools/engine/cc_knobs_test.c builds it alone.
 *
 * Only what is physically impossible is refused: below the row's lowest value
 * (a count or window of 0, a gain of 0, used as a divisor or a rate), past what
 * the engine's variable can hold, or not a number. The row's highest value is
 * just the usual range, for the apps to show; it limits nothing.
 *
 * A server may run another set for one phone's connection (cc_conn.c): with
 * BT_CC_LOAD_DEFAULTS defined, every call here first puts the server's own
 * set back, so the setters always work on the server's own numbers. */
#ifndef BT_CC_LOAD_DEFAULTS
#  define BT_CC_LOAD_DEFAULTS() ((void)0)
#endif
#include <float.h>

#ifndef XQC_EXPORT_PUBLIC_API
#  define XQC_EXPORT_PUBLIC_API
#endif

typedef struct {
    const char *name; /* the profile key */
    void *ptr;
    char type;        /* f float, u uint32_t, U uint64_t, i int, b bool, c uint8_t */
    double scale;     /* engine value = profile value x scale */
    double min, max;  /* allowed profile values */
    double base;      /* the protocol's own value, in profile units */
} BT_FN(knob_t);

static BT_FN(knob_t) BT_FN(knobs)[] = {BT_KNOB_LIST};
/* Set by a profile since the last reset, by position. */
static unsigned char BT_FN(was_set)[sizeof BT_FN(knobs) / sizeof BT_FN(knobs)[0]];
static int BT_FN(captured);

static double
BT_FN(read)(const BT_FN(knob_t) *k)
{
    switch (k->type) {
    case 'f': return (double)*(float *)k->ptr;
    case 'u': return (double)*(uint32_t *)k->ptr;
    case 'U': return (double)*(uint64_t *)k->ptr;
    case 'i': return (double)*(int *)k->ptr;
    case 'b': return *(bool *)k->ptr ? 1.0 : 0.0;
    case 'c': return (double)*(uint8_t *)k->ptr;
    default: return 0;
    }
}

static void
BT_FN(write)(const BT_FN(knob_t) *k, double engine_value)
{
    double r = engine_value + 0.5; /* whole-number types round to nearest */
    switch (k->type) {
    case 'f': *(float *)k->ptr = (float)engine_value; break;
    case 'u': *(uint32_t *)k->ptr = (uint32_t)r; break;
    case 'U': *(uint64_t *)k->ptr = (uint64_t)r; break;
    case 'i': *(int *)k->ptr = (int)r; break;
    case 'b': *(bool *)k->ptr = engine_value >= 0.5; break;
    case 'c': *(uint8_t *)k->ptr = (uint8_t)r; break;
    default: break;
    }
}

/* The most the engine's variable holds, in profile units. */
static double
BT_FN(most)(const BT_FN(knob_t) *k)
{
    double m;
    switch (k->type) {
    case 'f': m = FLT_MAX; break;
    case 'u': m = 4294967295.0; break;
    case 'U': m = 1e18; break;
    case 'i': m = 2147483647.0; break;
    case 'b': m = 1; break;
    case 'c': m = 255; break;
    default: m = 0; break;
    }
    return k->scale > 0 ? m / k->scale : m;
}

/* 0: possible. -2: impossible (below the lowest, too big for the variable, NaN). */
static int
BT_FN(possible)(const BT_FN(knob_t) *k, double value)
{
    return value >= k->min && value <= BT_FN(most)(k) ? 0 : -2; /* NaN fails too */
}

/* The protocol's own values, read once before anything changes them. */
static void
BT_FN(capture)(void)
{
    size_t n = sizeof BT_FN(knobs) / sizeof BT_FN(knobs)[0];
    if (BT_FN(captured)) return;
    for (size_t i = 0; i < n; i++)
        BT_FN(knobs)[i].base = BT_FN(read)(&BT_FN(knobs)[i]) / BT_FN(knobs)[i].scale;
    BT_FN(captured) = 1;
}

static BT_FN(knob_t) *
BT_FN(find)(const char *name)
{
    size_t n = sizeof BT_FN(knobs) / sizeof BT_FN(knobs)[0];
    for (size_t i = 0; name && i < n; i++)
        if (strcmp(BT_FN(knobs)[i].name, name) == 0) return &BT_FN(knobs)[i];
    return NULL;
}

/* 0: set. -1: no such number. -2: physically impossible (left as it was). */
XQC_EXPORT_PUBLIC_API int
BT_FN(set)(const char *name, double value)
{
    BT_FN(knob_t) *k;
    BT_CC_LOAD_DEFAULTS();
    BT_FN(capture)();
    k = BT_FN(find)(name);
    if (!k) return -1;
    if (BT_FN(possible)(k, value) != 0) return -2;
    BT_FN(write)(k, value * k->scale);
    BT_FN(was_set)[k - BT_FN(knobs)] = 1;
    return 0;
}

/* 0 and the number now (profile units), or -1. */
XQC_EXPORT_PUBLIC_API int
BT_FN(get)(const char *name, double *value)
{
    BT_FN(knob_t) *k;
    BT_CC_LOAD_DEFAULTS();
    BT_FN(capture)();
    k = BT_FN(find)(name);
    if (!k || !value) return -1;
    *value = BT_FN(read)(k) / k->scale;
    return 0;
}

/* The protocol's own value of a number (profile units), or -1. */
XQC_EXPORT_PUBLIC_API int
BT_FN(base)(const char *name, double *value)
{
    BT_FN(knob_t) *k;
    BT_FN(capture)();
    k = BT_FN(find)(name);
    if (!k || !value) return -1;
    *value = k->base;
    return 0;
}

/* Every number back to the protocol's own value. */
XQC_EXPORT_PUBLIC_API void
BT_FN(reset)(void)
{
    size_t n = sizeof BT_FN(knobs) / sizeof BT_FN(knobs)[0];
    BT_CC_LOAD_DEFAULTS();
    BT_FN(capture)();
    for (size_t i = 0; i < n; i++) {
        BT_FN(write)(&BT_FN(knobs)[i], BT_FN(knobs)[i].base * BT_FN(knobs)[i].scale);
        BT_FN(was_set)[i] = 0;
    }
}

/* By position, for one connection's own set (cc_conn.c). These never put the
 * server's set back first: they are how a connection's set goes in. */
XQC_EXPORT_PUBLIC_API int
BT_FN(count)(void)
{
    return (int)(sizeof BT_FN(knobs) / sizeof BT_FN(knobs)[0]);
}

/* The position of a number, or -1. */
XQC_EXPORT_PUBLIC_API int
BT_FN(index)(const char *name)
{
    BT_FN(knob_t) *k = BT_FN(find)(name);
    return k ? (int)(k - BT_FN(knobs)) : -1;
}

/* 0: a value the variable can take. -2: impossible. -1: no such position. */
XQC_EXPORT_PUBLIC_API int
BT_FN(check)(int i, double value)
{
    if (i < 0 || i >= BT_FN(count)()) return -1;
    return BT_FN(possible)(&BT_FN(knobs)[i], value);
}

/* Every variable's value as it stands (engine units), into out[count()]. */
XQC_EXPORT_PUBLIC_API void
BT_FN(save)(double *out)
{
    BT_FN(capture)();
    for (int i = 0; i < BT_FN(count)(); i++) out[i] = BT_FN(read)(&BT_FN(knobs)[i]);
}

XQC_EXPORT_PUBLIC_API void
BT_FN(restore)(const double *in)
{
    for (int i = 0; i < BT_FN(count)(); i++) BT_FN(write)(&BT_FN(knobs)[i], in[i]);
}

/* A checked value (profile units) into position i. */
XQC_EXPORT_PUBLIC_API void
BT_FN(put)(int i, double value)
{
    if (i >= 0 && i < BT_FN(count)()) BT_FN(write)(&BT_FN(knobs)[i], value * BT_FN(knobs)[i].scale);
}

/* "algo.key=value;" for every number a profile set, appended at buf+used.
 * Returns the new length, or -1 when it doesn't fit. */
XQC_EXPORT_PUBLIC_API int
BT_FN(describe)(char *buf, size_t len, size_t used, const char *algo)
{
    BT_CC_LOAD_DEFAULTS();
    for (int i = 0; i < BT_FN(count)(); i++) {
        const BT_FN(knob_t) *k = &BT_FN(knobs)[i];
        if (!BT_FN(was_set)[i]) continue;
        int n = snprintf(buf + used, used < len ? len - used : 0, "%s.%s=%.9g;", algo, k->name,
                         BT_FN(read)(k) / k->scale);
        if (n < 0 || used + (size_t)n >= len) return -1;
        used += (size_t)n;
    }
    return (int)used;
}
