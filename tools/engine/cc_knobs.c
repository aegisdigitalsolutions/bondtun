/* Bondtun (tools/engine-patches.sh): a congestion control's numbers as
 * settings. Pasted at the end of xqc_bbr2.c and xqc_bbr.c, after
 *   #define BT_FN(n)     the algorithm's function name for n
 *   #define BT_KNOB_LIST the table's rows, from tools/engine/cc_knobs.tsv
 * Every number starts at the protocol's own value. The phone resets them all
 * and sets the profile's before each connection; a profile that leaves one
 * out gets the protocol's. tools/engine/cc_knobs_test.c builds it alone. */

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

/* 0: set. -1: no such number. -2: outside its range (left as it was). */
XQC_EXPORT_PUBLIC_API int
BT_FN(set)(const char *name, double value)
{
    BT_FN(knob_t) *k;
    BT_FN(capture)();
    k = BT_FN(find)(name);
    if (!k) return -1;
    if (!(value >= k->min && value <= k->max)) return -2; /* NaN fails too */
    BT_FN(write)(k, value * k->scale);
    return 0;
}

/* 0 and the number now (profile units), or -1. */
XQC_EXPORT_PUBLIC_API int
BT_FN(get)(const char *name, double *value)
{
    BT_FN(knob_t) *k;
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
    BT_FN(capture)();
    for (size_t i = 0; i < n; i++) BT_FN(write)(&BT_FN(knobs)[i], BT_FN(knobs)[i].base * BT_FN(knobs)[i].scale);
}
