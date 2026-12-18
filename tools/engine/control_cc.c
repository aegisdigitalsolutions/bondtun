/* Bondtun (tools/engine-patches.sh 12): the server's BBR2 / BBR numbers,
 * read and changed while it runs, through the control API (127.0.0.1 only):
 *
 *   {"cmd":"bondtun_get_cc","algo":"bbr2","name":"cwnd-gain"}
 *     {"ok":true,"algo":"bbr2","name":"cwnd-gain","value":5,"base":2}
 *   {"cmd":"bondtun_set_cc","algo":"bbr2","name":"cwnd-gain","value":3}
 *     the same answer, with the number now in effect
 *
 * algo defaults to bbr2; names and ranges are tools/engine/cc_knobs.tsv.
 * The numbers are xquic's, shared by every connection, and BBR2 reads them as
 * it goes (each gain at its next phase, min-cwnd at once), so a change
 * reaches phones already connected, without a restart. bondtun.conf is still
 * what the server starts with. tools/bondtun-tune.py is what uses this.
 * Pasted into control_socket.c before its dispatch table. The setters are
 * weak: the engine's own control-socket test builds this file without
 * xquic, and there these commands answer that the build has no such numbers. */
int mqvpn_bondtun_set_cc_value(const char *algo, const char *name, double value)
    __attribute__((weak));
int xqc_bondtun_bbr2_get(const char *name, double *value) __attribute__((weak));
int xqc_bondtun_bbr2_base(const char *name, double *value) __attribute__((weak));
int xqc_bondtun_bbr_get(const char *name, double *value) __attribute__((weak));
int xqc_bondtun_bbr_base(const char *name, double *value) __attribute__((weak));

static int
ctrl_bondtun_cc_answer(const char *algo, const char *name, char *resp, size_t resp_len)
{
    int (*get)(const char *, double *) = NULL;
    int (*base)(const char *, double *) = NULL;
    double v, b;
    if (strcmp(algo, "bbr2") == 0) {
        get = xqc_bondtun_bbr2_get;
        base = xqc_bondtun_bbr2_base;
    } else if (strcmp(algo, "bbr") == 0) {
        get = xqc_bondtun_bbr_get;
        base = xqc_bondtun_bbr_base;
    } else {
        return ctrl_error(resp, resp_len, "algo must be bbr2 or bbr");
    }
    if (!get || !base) return ctrl_error(resp, resp_len, "this build has no such numbers");
    if (get(name, &v) < 0 || base(name, &b) < 0) return ctrl_error(resp, resp_len, "no such number");

    yyjson_mut_doc *doc = yyjson_mut_doc_new(NULL);
    yyjson_mut_val *root = yyjson_mut_obj(doc);
    yyjson_mut_doc_set_root(doc, root);
    bool ok = yyjson_mut_obj_add_bool(doc, root, "ok", true);
    ok &= yyjson_mut_obj_add_strcpy(doc, root, "algo", algo);
    ok &= yyjson_mut_obj_add_strcpy(doc, root, "name", name);
    ok &= yyjson_mut_obj_add_real(doc, root, "value", v);
    ok &= yyjson_mut_obj_add_real(doc, root, "base", b);
    if (!ok) {
        yyjson_mut_doc_free(doc);
        return ctrl_reply(NULL, resp, resp_len);
    }
    return ctrl_reply(doc, resp, resp_len);
}

/* algo (bbr2 when left out) and name from the request; -1 without a name. */
static int
ctrl_bondtun_cc_args(yyjson_val *req, char *algo, size_t alen, char *name, size_t nlen)
{
    yyjson_val *a = yyjson_obj_get(req, "algo");
    if (!a) {
        snprintf(algo, alen, "bbr2");
    } else if (json_copy_str(a, algo, alen) < 0) {
        return -1;
    }
    return json_copy_str(yyjson_obj_get(req, "name"), name, nlen);
}

static int
ctrl_cmd_bondtun_get_cc(yyjson_val *req, char *resp, size_t resp_len, ctrl_socket_t *cs)
{
    char algo[8], name[48];
    (void)cs;
    if (ctrl_bondtun_cc_args(req, algo, sizeof algo, name, sizeof name) < 0)
        return ctrl_error(resp, resp_len, "name required");
    return ctrl_bondtun_cc_answer(algo, name, resp, resp_len);
}

static int
ctrl_cmd_bondtun_set_cc(yyjson_val *req, char *resp, size_t resp_len, ctrl_socket_t *cs)
{
    char algo[8], name[48];
    yyjson_val *val = yyjson_obj_get(req, "value");
    (void)cs;
    if (ctrl_bondtun_cc_args(req, algo, sizeof algo, name, sizeof name) < 0)
        return ctrl_error(resp, resp_len, "name required");
    if (!yyjson_is_num(val)) return ctrl_error(resp, resp_len, "value must be a number");
    if (!mqvpn_bondtun_set_cc_value) return ctrl_error(resp, resp_len, "this build has no such numbers");
    int rc = mqvpn_bondtun_set_cc_value(algo, name, yyjson_get_num(val));
    if (rc == -2) return ctrl_error(resp, resp_len, "not physically possible");
    if (rc < 0) return ctrl_error(resp, resp_len, "no such number");
    LOG_INF("control: %s.%s = %g", algo, name, yyjson_get_num(val));
    return ctrl_bondtun_cc_answer(algo, name, resp, resp_len);
}
