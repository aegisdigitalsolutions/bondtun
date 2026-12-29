/* Bondtun: the protocol's own BBR2 and BBR numbers as bondtun.conf lines,
 * all commented out, for the server's template (tools/server-engine.sh).
 * Reads cc_knobs.tsv on stdin and asks the built engine for each number's
 * own value, so the file shows exactly what the server runs with when a line
 * is left out. The 8 pacing gains print as one pacing-gains line, as in a
 * phone's profile; true / false numbers print as true / false. Linked against
 * the patched xquic (tools/engine-patches.sh section 5). */
#include <stdio.h>
#include <string.h>

int xqc_bondtun_bbr2_base(const char *name, double *value);
int xqc_bondtun_bbr_base(const char *name, double *value);

static void
put(char *out, size_t n, double v, char type)
{
    if (type == 'b')
        snprintf(out, n, "%s", v != 0 ? "true" : "false");
    else if (v == (double)(long long)v && v < 1e15 && v > -1e15)
        snprintf(out, n, "%lld", (long long)v);
    else
        snprintf(out, n, "%.6g", v);
}

int
main(void)
{
    char line[512], section[16] = "", gains[256] = "";
    int ngains = 0;
    while (fgets(line, sizeof line, stdin)) {
        char *algo = strtok(line, "\t\n"), *key = strtok(NULL, "\t\n");
        strtok(NULL, "\t\n"); /* the engine's variable */
        char *type = strtok(NULL, "\t\n");
        if (!algo || *algo == '#' || !key || !type) continue;
        if (!strcmp(key, "max-queue-ms")) continue; /* a phone's sending only (line_queue.c) */
        double v;
        int r = !strcmp(algo, "bbr2") ? xqc_bondtun_bbr2_base(key, &v)
                : !strcmp(algo, "bbr") ? xqc_bondtun_bbr_base(key, &v)
                                       : -1;
        if (r != 0) continue;
        if (strcmp(section, algo)) {
            snprintf(section, sizeof section, "%s", algo);
            printf("\n[%s]\n", !strcmp(algo, "bbr2") ? "BBR2" : "BBR");
        }
        char val[64];
        put(val, sizeof val, v, type[0]);
        if (!strncmp(key, "pacing-gain-", 12)) {
            size_t used = strlen(gains);
            snprintf(gains + used, sizeof gains - used, "%s%s", ngains ? ", " : "", val);
            if (++ngains == 8) {
                printf("# pacing-gains = %s\n", gains);
                gains[0] = '\0';
                ngains = 0;
            }
            continue;
        }
        printf("# %s = %s\n", key, val);
    }
    return 0;
}
