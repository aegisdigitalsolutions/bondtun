#!/usr/bin/env bash
# Bondtun's changes to the engine's Android SDK: the Kotlin and JNI parts that
# Gradle builds with the app (the native engine itself is changed by
# engine-patches.sh). They open up the engine settings the stock SDK leaves
# out, so the S26 takes every [Engine] setting a Bondtun profile has, the same
# as the iPhone, and read the TUN on the engine thread (section 5). CI runs
# this after checking the engine out; each change stops
# the build if the source no longer looks as expected.
#   tools/android-patches.sh [engine dir, default engine/mqvpn]
set -euo pipefail
E=${1:-engine/mqvpn}

python3 - "$E" "$(cd "$(dirname "$0")" && pwd)" <<'PY'
import sys

E = sys.argv[1]
TOOLS = sys.argv[2]

def patch(rel, old, new, what):
    path = f"{E}/{rel}"
    s = open(path).read()
    if s.count(old) != 1:
        print(f"::error::android-patches: {what}: expected text not found once in {rel}")
        sys.exit(1)
    open(path, "w").write(s.replace(old, new))
    print(f"android-patches: {what}")

JNI = "android/sdk-native/src/main/jni/mqvpn_jni.c"
BRIDGE = "android/sdk-native/src/main/kotlin/com/mqvpn/sdk/native_/NativeBridge.kt"
CONFIG = "android/sdk-core/src/main/kotlin/com/mqvpn/sdk/core/model/MqvpnConfig.kt"
TUNNEL = "android/sdk-core/src/main/kotlin/com/mqvpn/sdk/core/MqvpnTunnel.kt"
REACTOR = "src/platform/android/reactor.c"
REACTOR_H = "src/platform/android/reactor.h"
SESSION = "android/sdk-core/src/main/kotlin/com/mqvpn/sdk/core/Session.kt"

# 1. JNI: one thin wrapper per engine setter, like the SDK's own.
macro = "#define JNI_FN(name) Java_com_mqvpn_sdk_native_1_NativeBridge_##name\n"
patch(JNI, macro, macro + r"""
/* ─── Bondtun (tools/android-patches.sh): engine settings the SDK leaves out ─── */

/* Added to the engine by tools/engine-patches.sh (mqvpn_conn_settings.c). */
void mqvpn_bondtun_set_upload_queue(uint32_t packets, size_t fair_queue_bytes);
/* Added to the engine by tools/engine-patches.sh (mqvpn_client.c): Faxe Tun. */
void mqvpn_bondtun_set_faxe_mtu(int mtu);
/* Added to the engine by tools/engine-patches.sh (mqvpn_conn_settings.c): hold limit. */
void mqvpn_bondtun_set_hold_limit(uint32_t packets);
/* Added to the engine by tools/engine-patches.sh section 11: dead-after. */
void mqvpn_bondtun_set_dead_after(uint32_t ms);
/* Added to the engine by tools/engine-patches.sh: BBR2 / BBR numbers (tools/engine/cc_knobs.tsv). */
int mqvpn_bondtun_set_cc_value(const char *algo, const char *name, double value);
void mqvpn_bondtun_reset_cc_values(void);
/* Added to the engine by tools/engine-patches.sh section 6: the upload limit and follow-%. */
void mqvpn_bondtun_set_upload_limits(uint64_t limit_bps, uint32_t follow_percent,
                                     uint32_t follow_window_ms, uint64_t follow_start_bps,
                                     uint32_t burst_bytes);
void mqvpn_bondtun_upload_stats(uint64_t *rate_bps, uint64_t *delivered_bps);

JNIEXPORT jint JNICALL
JNI_FN(configSetTunMtu)(JNIEnv *env, jobject thiz, jlong cfg, jint mtu)
{
    (void)env;
    (void)thiz;
    return mqvpn_config_set_tun_mtu((mqvpn_config_t *)(intptr_t)cfg, (int)mtu);
}

JNIEXPORT jint JNICALL
JNI_FN(configSetBbr2FastConvergence)(JNIEnv *env, jobject thiz, jlong cfg, jboolean on)
{
    (void)env;
    (void)thiz;
    return mqvpn_config_set_bbr2_fast_convergence((mqvpn_config_t *)(intptr_t)cfg, on ? 1 : 0);
}

JNIEXPORT jint JNICALL
JNI_FN(configSetBbr2RttvarCompensation)(JNIEnv *env, jobject thiz, jlong cfg, jboolean on)
{
    (void)env;
    (void)thiz;
    return mqvpn_config_set_bbr2_rttvar_compensation((mqvpn_config_t *)(intptr_t)cfg, on ? 1 : 0);
}

JNIEXPORT jint JNICALL
JNI_FN(configSetReorderWait)(JNIEnv *env, jobject thiz, jlong cfg, jint maxWaitMs)
{
    (void)env;
    (void)thiz;
    if (maxWaitMs < 1) return MQVPN_ERR_INVALID_ARG;
    return mqvpn_config_set_reorder_wait((mqvpn_config_t *)(intptr_t)cfg, (uint32_t)maxWaitMs);
}

JNIEXPORT jint JNICALL
JNI_FN(configSetHybridLimits)(JNIEnv *env, jobject thiz, jlong cfg, jint maxFlows, jint idleSec)
{
    (void)env;
    (void)thiz;
    if (maxFlows < 1 || idleSec < 1) return MQVPN_ERR_INVALID_ARG;
    return mqvpn_config_set_hybrid_limits((mqvpn_config_t *)(intptr_t)cfg, (uint32_t)maxFlows,
                                          (uint32_t)idleSec);
}

JNIEXPORT jint JNICALL
JNI_FN(configSetReinjection)(JNIEnv *env, jobject thiz, jlong cfg, jint mode)
{
    (void)env;
    (void)thiz;
    return mqvpn_config_set_reinjection((mqvpn_config_t *)(intptr_t)cfg, (mqvpn_reinjection_t)mode);
}

JNIEXPORT jint JNICALL
JNI_FN(configSetRecvRateLimit)(JNIEnv *env, jobject thiz, jlong cfg, jlong bytesPerSec)
{
    (void)env;
    (void)thiz;
    if (bytesPerSec < 0) return MQVPN_ERR_INVALID_ARG;
    return mqvpn_config_set_recv_rate_limit((mqvpn_config_t *)(intptr_t)cfg, (uint64_t)bytesPerSec);
}

JNIEXPORT void JNICALL
JNI_FN(bondtunSetUploadQueue)(JNIEnv *env, jobject thiz, jint packets, jlong fairQueueBytes)
{
    (void)env;
    (void)thiz;
    mqvpn_bondtun_set_upload_queue(packets > 0 ? (uint32_t)packets : 0,
                                   fairQueueBytes > 0 ? (size_t)fairQueueBytes : 0);
}

JNIEXPORT void JNICALL
JNI_FN(bondtunSetFaxeMtu)(JNIEnv *env, jobject thiz, jint mtu)
{
    (void)env;
    (void)thiz;
    mqvpn_bondtun_set_faxe_mtu(mtu > 0 ? (int)mtu : 0);
}

JNIEXPORT void JNICALL
JNI_FN(bondtunSetHoldLimit)(JNIEnv *env, jobject thiz, jint packets)
{
    (void)env;
    (void)thiz;
    mqvpn_bondtun_set_hold_limit(packets > 0 ? (uint32_t)packets : 0);
}

JNIEXPORT void JNICALL
JNI_FN(bondtunSetDeadAfter)(JNIEnv *env, jobject thiz, jint ms)
{
    (void)env;
    (void)thiz;
    mqvpn_bondtun_set_dead_after(ms > 0 ? (uint32_t)ms : 0);
}

JNIEXPORT jint JNICALL
JNI_FN(bondtunSetCcValue)(JNIEnv *env, jobject thiz, jstring algo, jstring name, jdouble value)
{
    (void)thiz;
    if (!algo || !name) return -1;
    const char *a = (*env)->GetStringUTFChars(env, algo, NULL);
    const char *n = (*env)->GetStringUTFChars(env, name, NULL);
    int rc = (a && n) ? mqvpn_bondtun_set_cc_value(a, n, (double)value) : -1;
    if (a) (*env)->ReleaseStringUTFChars(env, algo, a);
    if (n) (*env)->ReleaseStringUTFChars(env, name, n);
    return rc;
}

JNIEXPORT void JNICALL
JNI_FN(bondtunResetCcValues)(JNIEnv *env, jobject thiz)
{
    (void)env;
    (void)thiz;
    mqvpn_bondtun_reset_cc_values();
}

JNIEXPORT void JNICALL
JNI_FN(bondtunSetUploadLimits)(JNIEnv *env, jobject thiz, jlong limitBps, jint followPercent,
                               jint followWindowMs, jlong followStartBps, jint burstBytes)
{
    (void)env;
    (void)thiz;
    mqvpn_bondtun_set_upload_limits(limitBps > 0 ? (uint64_t)limitBps : 0,
                                    followPercent > 0 ? (uint32_t)followPercent : 0,
                                    followWindowMs > 0 ? (uint32_t)followWindowMs : 0,
                                    followStartBps > 0 ? (uint64_t)followStartBps : 0,
                                    burstBytes > 0 ? (uint32_t)burstBytes : 0);
}

JNIEXPORT jlongArray JNICALL
JNI_FN(bondtunUploadStats)(JNIEnv *env, jobject thiz)
{
    (void)thiz;
    uint64_t rate = 0, delivered = 0;
    mqvpn_bondtun_upload_stats(&rate, &delivered);
    jlongArray out = (*env)->NewLongArray(env, 2);
    if (!out) return NULL;
    jlong v[2] = {(jlong)rate, (jlong)delivered};
    (*env)->SetLongArrayRegion(env, out, 0, 2, v);
    return out;
}
""", "JNI wrappers for the Bondtun engine settings")

# 2. Their Kotlin declarations.
anchor = "    external fun configSetHybridTcpMode(cfg: Long, mode: Int): Int\n"
patch(BRIDGE, anchor, anchor + """
    // ---- Bondtun (tools/android-patches.sh): settings the stock SDK leaves out ----

    /** mqvpn_config_set_tun_mtu(cfg, mtu): 1280-9000, a ceiling under what one packet carries */
    external fun configSetTunMtu(cfg: Long, mtu: Int): Int

    /** mqvpn_config_set_bbr2_fast_convergence(cfg, on) */
    external fun configSetBbr2FastConvergence(cfg: Long, on: Boolean): Int

    /** mqvpn_config_set_bbr2_rttvar_compensation(cfg, on) */
    external fun configSetBbr2RttvarCompensation(cfg: Long, on: Boolean): Int

    /** mqvpn_config_set_reorder_wait(cfg, maxWaitMs) */
    external fun configSetReorderWait(cfg: Long, maxWaitMs: Int): Int

    /** mqvpn_config_set_hybrid_limits(cfg, tcpMaxFlows, tcpIdleTimeoutSec) */
    external fun configSetHybridLimits(cfg: Long, maxFlows: Int, idleSec: Int): Int

    /** mqvpn_config_set_reinjection(cfg, mode: 0=OFF, 1=DEADLINE, 2=IDLE) */
    external fun configSetReinjection(cfg: Long, mode: Int): Int

    /** mqvpn_config_set_recv_rate_limit(cfg, bytesPerSec); 0 = no cap */
    external fun configSetRecvRateLimit(cfg: Long, bytesPerSec: Long): Int

    /** Bondtun's upload queue sizes (engine-patches.sh), process-wide; 0 keeps the built-in value. */
    external fun bondtunSetUploadQueue(packets: Int, fairQueueBytes: Long)

    /** Faxe Tun's tunnel size (engine-patches.sh), process-wide; 0 is Bond Tun. Used only while the TCP lane is on. */
    external fun bondtunSetFaxeMtu(mtu: Int)

    /** Upload packets a connection may hold, waiting or sent and not yet confirmed (engine-patches.sh), process-wide; 0 keeps stock. */
    external fun bondtunSetHoldLimit(packets: Int)

    /** Silence before the connection counts as dead, ms (engine-patches.sh section 11), process-wide; 0 keeps stock (120 s). */
    external fun bondtunSetDeadAfter(ms: Int)

    /** One BBR2 / BBR number (engine-patches.sh, tools/engine/cc_knobs.tsv): 0 set, -1 unknown, -2 out of range. */
    external fun bondtunSetCcValue(algo: String, name: String, value: Double): Int

    /** Every BBR2 / BBR number back to the protocol's own. */
    external fun bondtunResetCcValues()

    /** The upload limit and follow-% (engine-patches.sh section 6), from the next packet on; 0 turns each off. */
    external fun bondtunSetUploadLimits(limitBps: Long, followPercent: Int, followWindowMs: Int, followStartBps: Long, burstBytes: Int)

    /** The upload budget now and what the server confirmed lately, bits a second ([0, 0] while off). */
    external fun bondtunUploadStats(): LongArray?
""", "NativeBridge declarations")

# 3. The settings themselves, appended to the config (callers may construct it
# positionally, so new fields only go at the end), and congestion "none".
patch(CONFIG, "    val serverPin: String? = null,\n) : Parcelable {\n",
      """    val serverPin: String? = null,
    // ---- Bondtun (tools/android-patches.sh) ----
    /** TUN MTU, 1280-9000; 0 = automatic. A ceiling: never above what one packet on the line carries. */
    val tunMtu: Int = 0,
    /** BBRv2 fast convergence: -1 = the engine's default, 0 = off, 1 = on. */
    val bbr2FastConvergence: Int = -1,
    /** BBRv2 RTT-variance compensation: -1 = the engine's default, 0 = off, 1 = on. */
    val bbr2RttvarCompensation: Int = -1,
    /** Longest a packet waits in the reorder buffer, ms; 0 = the reorder profile's own value. */
    val reorderMaxWaitMs: Int = 0,
    /** TCP lane: most connections at once; 0 = the engine's default. */
    val hybridMaxFlows: Int = 0,
    /** TCP lane: seconds before an idle connection closes; 0 = the engine's default. */
    val hybridIdleTimeoutSec: Int = 0,
    /** Reinjection (TCP lane only): -1 = the engine's default (off), 0 = off, 1 = deadline, 2 = idle. */
    val reinjection: Int = -1,
    /** Download cap, bytes per second: -1 = not set, 0 = no cap. */
    val recvRateLimit: Long = -1,
    /** Upload queue sizes (engine-patches.sh), process-wide; 0 keeps the built-in values. */
    val uploadQueuePackets: Int = 0,
    val uploadFairQueueBytes: Long = 0,
    /** Faxe Tun (engine-patches.sh): tunnel size while the TCP lane is on, up to 9000; 0 = Bond Tun. */
    val faxeMtu: Int = 0,
    /** Hold limit (engine-patches.sh): upload packets held, waiting or sent and not yet confirmed; 0 keeps stock. */
    val holdPackets: Int = 0,
    /** Dead-after (engine-patches.sh section 11): ms of silence before the connection counts as dead; 0 keeps stock. */
    val deadAfterMs: Int = 0,
    /** BBR2 / BBR numbers ("bbr2.loss-threshold" to 10.0); unset ones keep the protocol's. */
    val ccValues: Map<String, Double> = emptyMap(),
    /** Upload limit and follow-% (engine-patches.sh section 6); 0 turns each off. */
    val uploadLimitBps: Long = 0,
    val followPercent: Int = 0,
    val followWindowMs: Int = 1000,
    val followStartBps: Long = 10_000_000,
    val uploadBurstBytes: Int = 64 * 1024,
) : Parcelable {
""", "MqvpnConfig: Bondtun engine settings")
patch(CONFIG, "        CUBIC(2),\n    }\n", "        CUBIC(2),\n        NONE(3),\n    }\n",
      "congestion control: none")

# 4. Hand them to the engine. The TCP lane's limits and the download cap go in
# before the lane is switched on, as on the iPhone.
patch(TUNNEL,
      """            NativeBridge.configSetHybridEnabled(cfg, config.hybridEnabled)
            NativeBridge.configSetHybridTcpMode(cfg, config.hybridTcpMode.native)
            NativeBridge.configSetAndroidClock(cfg)
            applyReorder(cfg, planReorder(config))
            applyRedundant(cfg, config)
            return cfg
""",
      """            fun warnIf(rc: Int, what: String) {
                if (rc != 0) Log.w(TAG, "$what failed (rc=$rc)")
            }
            NativeBridge.configSetHybridTcpMode(cfg, config.hybridTcpMode.native)
            // Bondtun (tools/android-patches.sh): the lane's limits and the download cap first
            if (config.hybridMaxFlows > 0 && config.hybridIdleTimeoutSec > 0) {
                warnIf(
                    NativeBridge.configSetHybridLimits(cfg, config.hybridMaxFlows, config.hybridIdleTimeoutSec),
                    "configSetHybridLimits",
                )
            }
            if (config.recvRateLimit >= 0) {
                warnIf(NativeBridge.configSetRecvRateLimit(cfg, config.recvRateLimit), "configSetRecvRateLimit")
            }
            NativeBridge.configSetHybridEnabled(cfg, config.hybridEnabled)
            if (config.hybridEnabled && config.reinjection >= 0) {
                warnIf(NativeBridge.configSetReinjection(cfg, config.reinjection), "configSetReinjection")
            }
            if (config.tunMtu > 0) warnIf(NativeBridge.configSetTunMtu(cfg, config.tunMtu), "configSetTunMtu")
            if (config.bbr2FastConvergence >= 0) {
                warnIf(
                    NativeBridge.configSetBbr2FastConvergence(cfg, config.bbr2FastConvergence == 1),
                    "configSetBbr2FastConvergence",
                )
            }
            if (config.bbr2RttvarCompensation >= 0) {
                warnIf(
                    NativeBridge.configSetBbr2RttvarCompensation(cfg, config.bbr2RttvarCompensation == 1),
                    "configSetBbr2RttvarCompensation",
                )
            }
            NativeBridge.bondtunSetUploadQueue(config.uploadQueuePackets, config.uploadFairQueueBytes)
            NativeBridge.bondtunSetFaxeMtu(config.faxeMtu)
            NativeBridge.bondtunSetHoldLimit(config.holdPackets)
            NativeBridge.bondtunSetDeadAfter(config.deadAfterMs)
            // BBR2 / BBR numbers: the protocol's first, then the profile's
            NativeBridge.bondtunResetCcValues()
            for ((k, v) in config.ccValues.toSortedMap()) {
                val dot = k.indexOf('.')
                if (dot > 0) warnIf(NativeBridge.bondtunSetCcValue(k.substring(0, dot), k.substring(dot + 1), v), "BBR number $k")
            }
            NativeBridge.bondtunSetUploadLimits(
                config.uploadLimitBps, config.followPercent, config.followWindowMs,
                config.followStartBps, config.uploadBurstBytes,
            )
            NativeBridge.configSetAndroidClock(cfg)
            applyReorder(cfg, planReorder(config))
            if (config.reorderEnabled && config.reorderMaxWaitMs > 0) {
                warnIf(NativeBridge.configSetReorderWait(cfg, config.reorderMaxWaitMs), "configSetReorderWait")
            }
            applyRedundant(cfg, config)
            return cfg
""", "MqvpnTunnel hands the settings to the engine")

# 5. The TUN read on the engine thread (profile: tun-reader) and the engine
# thread's priority (thread-priority). Stock, a coroutine reads the TUN on an
# IO thread, another batches the packets and hands them to the engine thread,
# one JNI call each, and a packet the core refuses is dropped. With
# tun-reader engine the reactor polls the TUN with the lines and reads it
# itself (tools/android/tun_reader.c): every packet waiting, up to 64 a poll,
# straight to the core; one it refuses waits for it. tun-reader sdk keeps the
# stock reader. The priority is set from the engine thread when a session
# opens; unset puts back what the thread had.
patch(REACTOR,
      "typedef struct {\n    mqvpn_android_reactor_entry_state_t state;",
      "/* Bondtun (tools/android-patches.sh 5): the TUN, read on the engine thread. */\n"
      "static int\n"
      "bt_tun_core_readable(void *client)\n"
      "{\n"
      "    mqvpn_interest_t it;\n"
      "    return mqvpn_client_get_interest((const mqvpn_client_t *)client, &it) == MQVPN_OK &&\n"
      "           it.tun_readable;\n"
      "}\n"
      "#define BT_TUN_READABLE(client) bt_tun_core_readable(client)\n"
      "#define BT_TUN_FEED(client, pkt, len) \\\n"
      "    mqvpn_client_on_tun_packet((mqvpn_client_t *)(client), (pkt), (len))\n"
      "#define BT_TUN_AGAIN MQVPN_ERR_AGAIN\n"
      "#define BT_TUN_LOG(...) LOG_WRN(__VA_ARGS__)\n"
      + open(f"{TOOLS}/android/tun_reader.c").read() +
      "\ntypedef struct {\n    mqvpn_android_reactor_entry_state_t state;",
      "reactor: the TUN reader")
patch(REACTOR,
      "    uint64_t rx_datagrams;\n};\n",
      "    uint64_t rx_datagrams;\n"
      "    bt_tun_t tun; /* Bondtun: the TUN while the engine thread reads it */\n"
      "};\n",
      "reactor: holds the TUN")
patch(REACTOR,
      "    r->wake_fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);\n",
      "    r->tun.fd = -1; /* Bondtun: no TUN yet */\n"
      "    r->wake_fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);\n",
      "reactor: starts without a TUN")
patch(REACTOR,
      "    struct pollfd pfd[MQVPN_MAX_PATHS + 1];\n",
      "    struct pollfd pfd[MQVPN_MAX_PATHS + 2]; /* Bondtun: + the TUN */\n",
      "reactor: room for the TUN in the poll")
patch(REACTOR,
      "    pfd[n].fd = r->wake_fd;\n"
      "    pfd[n].events = POLLIN;\n"
      "    pfd[n].revents = 0;\n"
      "\n"
      "    int rc = poll(pfd, (nfds_t)(n + 1), timeout_ms);\n",
      "    pfd[n].fd = r->wake_fd;\n"
      "    pfd[n].events = POLLIN;\n"
      "    pfd[n].revents = 0;\n"
      "\n"
      "    /* Bondtun: the TUN while the core takes packets. When the packet it\n"
      "     * refused went in just now, it is ticked out at once, not after the wait. */\n"
      "    nfds_t nfds = (nfds_t)(n + 1);\n"
      "    size_t held = r->tun.held_len;\n"
      "    if (bt_tun_before_poll(&r->tun, client)) {\n"
      "        pfd[n + 1].fd = r->tun.fd;\n"
      "        pfd[n + 1].events = POLLIN;\n"
      "        pfd[n + 1].revents = 0;\n"
      "        nfds++;\n"
      "    }\n"
      "    if (held && !r->tun.held_len) timeout_ms = 0;\n"
      "\n"
      "    int rc = poll(pfd, nfds, timeout_ms);\n",
      "reactor: polls the TUN")
patch(REACTOR,
      "    if (pfd[n].revents & POLLIN) consume_wake(r);\n    return drains;\n",
      "    /* Bondtun: what apps sent, to the core (a read error stops it, logged) */\n"
      "    if (nfds > (nfds_t)(n + 1) && pfd[n + 1].revents &&\n"
      "        bt_tun_drain(&r->tun, client, REACTOR_DRAIN_BUDGET) > 0)\n"
      "        drains++;\n"
      "    if (pfd[n].revents & POLLIN) consume_wake(r);\n    return drains;\n",
      "reactor: reads the TUN")
patch(REACTOR,
      "void\n"
      "mqvpn_android_reactor_client_destroy(mqvpn_android_reactor_t *r, mqvpn_client_t *client)\n"
      "{\n",
      "void\n"
      "mqvpn_android_reactor_client_destroy(mqvpn_android_reactor_t *r, mqvpn_client_t *client)\n"
      "{\n"
      "    bt_tun_set(&r->tun, -1); /* Bondtun: the TUN goes with the client */\n",
      "reactor: lets go of the TUN with the client")
patch(REACTOR,
      "int\n"
      "mqvpn_android_reactor_entry_state(const mqvpn_android_reactor_t *r,\n",
      "/* Bondtun: read this TUN on the engine thread from the next wait on (made\n"
      " * non-blocking), or none with -1. 0, or -1 when it can't be. Tick thread. */\n"
      "int\n"
      "mqvpn_android_reactor_set_tun(mqvpn_android_reactor_t *r, int fd)\n"
      "{\n"
      "    return bt_tun_set(&r->tun, fd);\n"
      "}\n"
      "\n"
      "int\n"
      "mqvpn_android_reactor_entry_state(const mqvpn_android_reactor_t *r,\n",
      "reactor: the TUN's setter")
patch(REACTOR_H,
      "#ifdef __cplusplus\n}\n#endif\n#endif /* MQVPN_ANDROID_REACTOR_H */\n",
      "/* Bondtun (tools/android-patches.sh 5): read this TUN on the engine thread\n"
      " * from the next wait on, or none (-1). 0, or -1 when it can't be. */\n"
      "int mqvpn_android_reactor_set_tun(mqvpn_android_reactor_t *r, int fd);\n"
      "\n"
      "#ifdef __cplusplus\n}\n#endif\n#endif /* MQVPN_ANDROID_REACTOR_H */\n",
      "reactor.h: the TUN's setter")
patch(JNI,
      "    return mqvpn_android_reactor_wait((mqvpn_android_reactor_t *)(intptr_t)reactor,\n"
      "                                      (mqvpn_client_t *)(intptr_t)client, (int)timeoutMs);\n"
      "}\n",
      "    return mqvpn_android_reactor_wait((mqvpn_android_reactor_t *)(intptr_t)reactor,\n"
      "                                      (mqvpn_client_t *)(intptr_t)client, (int)timeoutMs);\n"
      "}\n"
      "\n"
      "/* Bondtun: reactorSetTun(reactor, fd) -> int: read this TUN on the engine\n"
      " * thread, or none (-1). Engine thread. */\n"
      "JNIEXPORT jint JNICALL\n"
      "JNI_FN(reactorSetTun)(JNIEnv *env, jobject thiz, jlong reactor, jint fd)\n"
      "{\n"
      "    (void)env;\n"
      "    (void)thiz;\n"
      "    return mqvpn_android_reactor_set_tun((mqvpn_android_reactor_t *)(intptr_t)reactor, (int)fd);\n"
      "}\n",
      "JNI: reactorSetTun")
patch(BRIDGE,
      "    external fun reactorWait(reactor: Long, client: Long, timeoutMs: Int): Int\n",
      "    external fun reactorWait(reactor: Long, client: Long, timeoutMs: Int): Int\n"
      "\n"
      "    /** Bondtun: read this TUN on the engine thread, or none (-1); 0 or -1. Engine thread. */\n"
      "    external fun reactorSetTun(reactor: Long, fd: Int): Int\n",
      "NativeBridge: reactorSetTun")
patch(TUNNEL,
      "    fun setTunActive(active: Boolean, tunFd: Int): Int =\n"
      "        live(ERR_INVALID_STATE) { NativeBridge.clientSetTunActive(it, active, tunFd) }\n",
      "    fun setTunActive(active: Boolean, tunFd: Int): Int =\n"
      "        live(ERR_INVALID_STATE) { NativeBridge.clientSetTunActive(it, active, tunFd) }\n"
      "\n"
      "    /** Bondtun: the engine thread reads this TUN itself, or none (-1). 0 or -1. */\n"
      "    fun setTunReader(fd: Int): Int = NativeBridge.reactorSetTun(reactorHandle, fd)\n",
      "MqvpnTunnel: setTunReader")
patch(CONFIG,
      "    val uploadBurstBytes: Int = 64 * 1024,\n) : Parcelable {\n",
      "    val uploadBurstBytes: Int = 64 * 1024,\n"
      "    /** The TUN read on the engine thread (tools/android/tun_reader.c); false: the SDK's own reader. */\n"
      "    val tunOnEngineThread: Boolean = true,\n"
      "    /** The engine thread's priority as Linux nice, -20 to 19; null: as Android starts it. */\n"
      "    val enginePriority: Int? = null,\n"
      ") : Parcelable {\n",
      "MqvpnConfig: TUN reader and engine thread priority")
patch(SESSION,
      "import android.os.ParcelFileDescriptor\n",
      "import android.os.ParcelFileDescriptor\nimport android.os.Process\n",
      "Session: imports Process")
patch(SESSION,
      "    fun open(reactorHandle: Long): Boolean {\n        machine.started()\n",
      "    fun open(reactorHandle: Long): Boolean {\n        machine.started()\n"
      "        applyEnginePriority()\n",
      "Session: the engine thread's priority when a session opens")
patch(SESSION,
      "    fun handleBadFd(handle: Long) {\n",
      "    /** Bondtun: the engine thread's priority (thread-priority); unset puts back what it had. Engine thread. */\n"
      "    private fun applyEnginePriority() {\n"
      "        val tid = Process.myTid()\n"
      "        val want = config.enginePriority\n"
      "        try {\n"
      "            if (want != null) {\n"
      "                if (startPriority?.first != tid) startPriority = tid to Process.getThreadPriority(tid)\n"
      "                Process.setThreadPriority(want)\n"
      "                service.onLog(1, \"engine thread priority $want (now ${Process.getThreadPriority(tid)})\")\n"
      "            } else {\n"
      "                val start = startPriority\n"
      "                if (start != null && start.first == tid && Process.getThreadPriority(tid) != start.second) {\n"
      "                    Process.setThreadPriority(start.second)\n"
      "                    service.onLog(1, \"engine thread priority back to ${start.second}\")\n"
      "                }\n"
      "            }\n"
      "        } catch (e: Exception) {\n"
      "            service.onLog(2, \"engine thread priority ${want ?: startPriority?.second}: Android refused it (${e.message})\")\n"
      "        }\n"
      "    }\n"
      "\n"
      "    fun handleBadFd(handle: Long) {\n",
      "Session: applyEnginePriority")
patch(SESSION,
      "            monitor?.stop()\n            bridge?.stop()\n",
      "            monitor?.stop()\n            bridge?.stop()\n"
      "            t?.setTunReader(-1) // Bondtun: before the TUN is closed\n",
      "Session: lets go of the TUN when it closes")
patch(SESSION,
      "        // On reconnect: stop the old bridge, close the old TUN\n"
      "        bridge?.stop()\n"
      "        tunPfd?.close()\n"
      "        tunPfd = pfd\n"
      "\n"
      "        bridge = TunnelBridge(executor, t::onTunPacket).also {\n"
      "            it.startTunReader(FileInputStream(pfd.fileDescriptor), mtu, scope)\n"
      "            it.startSender(scope)\n"
      "        }\n",
      "        // On reconnect: stop the old bridge, close the old TUN\n"
      "        bridge?.stop()\n"
      "        bridge = null\n"
      "        t.setTunReader(-1) // Bondtun: the engine thread lets go of the old TUN first\n"
      "        tunPfd?.close()\n"
      "        tunPfd = pfd\n"
      "\n"
      "        // Bondtun: the engine thread reads the TUN itself (tun-reader engine),\n"
      "        // or the SDK's reader does\n"
      "        if (config.tunOnEngineThread && t.setTunReader(pfd.fd) == 0) {\n"
      "            service.onLog(1, \"TUN: read on the engine thread\")\n"
      "        } else {\n"
      "            if (config.tunOnEngineThread) service.onLog(2, \"TUN: the engine thread can't read it, so the SDK's reader does\")\n"
      "            bridge = TunnelBridge(executor, t::onTunPacket).also {\n"
      "                it.startTunReader(FileInputStream(pfd.fileDescriptor), mtu, scope)\n"
      "                it.startSender(scope)\n"
      "            }\n"
      "        }\n",
      "Session: the TUN reader")
patch(SESSION,
      "        private const val REORDER_STATS_INTERVAL_MS = 1000L\n",
      "        private const val REORDER_STATS_INTERVAL_MS = 1000L\n"
      "\n"
      "        /** Bondtun: the engine thread's priority before thread-priority changed it (thread id, nice). */\n"
      "        private var startPriority: Pair<Int, Int>? = null\n",
      "Session: the engine thread's own priority")

# 6. A line that comes back while the engine waits out its reconnect backoff
# (5 s, doubling up to 60 s) retries now, as on the iPhone (PathBinder ->
# retryNowIfWaiting): out of a dead zone the phone reconnects with the signal
# instead of up to a minute later. The engine's manual connect from
# RECONNECTING (state 5) disarms the pending retry and re-arms it if this
# attempt can't start.
PATHS = "android/sdk-core/src/main/kotlin/com/mqvpn/sdk/core/internal/PathManager.kt"
patch(PATHS,
      "            if (!connected) {\n"
      "                tunnel.setServerAddr(serverHost, serverPort)\n"
      "                tunnel.connect()\n"
      "                connected = true\n"
      "            }\n",
      "            if (!connected) {\n"
      "                tunnel.setServerAddr(serverHost, serverPort)\n"
      "                tunnel.connect()\n"
      "                connected = true\n"
      "            } else if (tunnel.getState() == 5) { // MQVPN_STATE_RECONNECTING\n"
      "                // Bondtun: a line came back while the engine waits to reconnect: now\n"
      "                Log.i(TAG, \"Path $name came back while waiting to reconnect: retrying now\")\n"
      "                tunnel.connect()\n"
      "            }\n",
      "PathManager: a line that comes back retries the connection now")

# 8. The voice-only line (engine-patches.sh 15). With wifi = lane, or auto on
# the capped AT&T Wi-Fi, the app sets wifiVoiceOnly: the Wi-Fi path is added
# with MQVPN_PATH_FLAG_VOICE, so calls get the AT&T box and bulk never does.
patch(CONFIG,
      "    val enginePriority: Int? = null,\n) : Parcelable {\n",
      "    val enginePriority: Int? = null,\n"
      "    /** Bondtun: the Wi-Fi path carries call copies only (MQVPN_PATH_FLAG_VOICE). */\n"
      "    val wifiVoiceOnly: Boolean = false,\n"
      ") : Parcelable {\n",
      "MqvpnConfig: wifiVoiceOnly")
patch(BRIDGE,
      "    const val PATH_FLAG_BACKUP: Int = 1\n",
      "    const val PATH_FLAG_BACKUP: Int = 1\n"
      "    /** Bondtun: a voice-only path (MQVPN_PATH_FLAG_VOICE). */\n"
      "    const val PATH_FLAG_VOICE: Int = 2\n",
      "NativeBridge: PATH_FLAG_VOICE")
patch(TUNNEL,
      "    fun addPath(fd: Int, iface: String, backup: Boolean = false): Long = live(-1L) {\n"
      "        NativeBridge.reactorAddPath(\n"
      "            reactorHandle, it, fd, iface, if (backup) NativeBridge.PATH_FLAG_BACKUP else 0,\n"
      "        )\n"
      "    }\n",
      "    fun addPath(fd: Int, iface: String, backup: Boolean = false, voice: Boolean = false): Long = live(-1L) {\n"
      "        NativeBridge.reactorAddPath(\n"
      "            reactorHandle, it, fd, iface,\n"
      "            (if (backup) NativeBridge.PATH_FLAG_BACKUP else 0) or (if (voice) NativeBridge.PATH_FLAG_VOICE else 0),\n"
      "        )\n"
      "    }\n",
      "MqvpnTunnel: addPath takes voice")
patch(PATHS,
      "    private val isBackup: (NetworkPath) -> Boolean = { false },\n",
      "    private val isBackup: (NetworkPath) -> Boolean = { false },\n"
      "    /** Bondtun: whether a network joins as a voice-only path (MQVPN_PATH_FLAG_VOICE). */\n"
      "    private val isVoice: (NetworkPath) -> Boolean = { false },\n",
      "PathManager: isVoice")
patch(PATHS,
      "            val h = tunnel.addPath(fd, name, isBackup(event.path))\n",
      "            val voice = isVoice(event.path)\n"
      "            val h = tunnel.addPath(fd, name, isBackup(event.path), voice)\n"
      "            if (voice && h >= 0) Log.i(TAG, \"Path $name is voice-only: calls ride it, nothing else\")\n",
      "PathManager: adds the voice-only line")
patch(SESSION,
      "                isBackup = { path -> isBackupPath(config, path) },\n",
      "                isBackup = { path -> isBackupPath(config, path) },\n"
      "                // Bondtun: the capped Wi-Fi carries calls only\n"
      "                isVoice = { path -> config.wifiVoiceOnly && path.type == com.mqvpn.sdk.network.PathType.WIFI },\n",
      "Session: the Wi-Fi is voice-only when the config says so")

# 7. Borrowed lines: the S26 bonds the lines your other devices lend (their
# cellular, through the lender on UDP 4600), as the iPhone does. The reactor
# takes a path whose datagrams go to a lender (relay/bt_relay.c, compiled in
# here) beside the paths with sockets of their own; the app finds the lenders
# on the Wi-Fi (Borrow.kt) and hands the SDK the list (setBorrowedLines), and
# sdk-core keeps one path per line (tools/android/BorrowedLines.kt).
import shutil
shutil.copy(f"{TOOLS}/../relay/bt_relay.h", f"{E}/src/platform/android/bt_relay.h")
CORE = "android/sdk-core/src/main/kotlin/com/mqvpn/sdk/core"
shutil.copy(f"{TOOLS}/android/BorrowedLine.kt", f"{E}/{CORE}/model/BorrowedLine.kt")
shutil.copy(f"{TOOLS}/android/BorrowedLines.kt", f"{E}/{CORE}/internal/BorrowedLines.kt")
print("android-patches: borrowed lines: bt_relay.h, BorrowedLine.kt, BorrowedLines.kt copied in")
SERVICE = "android/sdk-core/src/main/kotlin/com/mqvpn/sdk/core/MqvpnVpnService.kt"

patch(REACTOR,
      "\ntypedef struct {\n    mqvpn_android_reactor_entry_state_t state;",
      "\n/* Bondtun (tools/android-patches.sh 7): borrowed lines (relay/bt_relay.c) */\n"
      + open(f"{TOOLS}/../relay/bt_relay.c").read() +
      "\ntypedef struct {\n    mqvpn_android_reactor_entry_state_t state;",
      "reactor: the relay paths (bt_relay.c)")
patch(REACTOR,
      "    char tag[16];\n} entry_t;\n",
      "    char tag[16];\n"
      "    /* Bondtun: a borrowed line (ctx is a bt_relay path; peer = the server) */\n"
      "    int relay;\n"
      "    struct sockaddr_storage peer;\n"
      "    socklen_t peer_len;\n"
      "} entry_t;\n",
      "reactor: entries can be borrowed lines")
patch(REACTOR,
      "read_rx(const entry_t *e, uint64_t *receives, uint64_t *datagrams)\n{\n",
      "read_rx(const entry_t *e, uint64_t *receives, uint64_t *datagrams)\n{\n"
      "    if (e->relay) { /* Bondtun: a borrowed line counts its own */\n"
      "        bt_relay_status_t rs;\n"
      "        memset(&rs, 0, sizeof(rs));\n"
      "        bt_relay_path_status(e->ctx, &rs);\n"
      "        *receives = rs.rx_datagrams;\n"
      "        *datagrams = rs.rx_datagrams;\n"
      "        return;\n"
      "    }\n",
      "reactor: a borrowed line's receive counts")
patch(REACTOR,
      "            (void)mqvpn_bind_posix_path_drain(e->ctx, client, e->handle,\n"
      "                                              REACTOR_DRAIN_BUDGET);\n",
      "            if (e->relay) /* Bondtun: lender messages and the server's datagrams */\n"
      "                (void)bt_relay_path_drain(e->ctx, client, e->handle,\n"
      "                                          (const struct sockaddr *)&e->peer, e->peer_len,\n"
      "                                          REACTOR_DRAIN_BUDGET);\n"
      "            else\n"
      "                (void)mqvpn_bind_posix_path_drain(e->ctx, client, e->handle,\n"
      "                                                  REACTOR_DRAIN_BUDGET);\n",
      "reactor: drains borrowed lines")
patch(REACTOR,
      "int\n"
      "mqvpn_android_reactor_entry_state(const mqvpn_android_reactor_t *r,\n",
      r"""/* Bondtun (tools/android-patches.sh 7): a borrowed line. As add_path, with a
 * bt_relay path on the BORROWED fd (made non-blocking) in place of the posix
 * bind: datagrams go to the lender at relay, which forwards them to target
 * (the server) out of its uplink. The first hello goes out at once. */
mqvpn_path_handle_t
mqvpn_android_reactor_add_relay_path(mqvpn_android_reactor_t *r, mqvpn_client_t *client,
                                     int fd, const char *iface, uint32_t path_flags,
                                     const struct sockaddr *relay, socklen_t relay_len,
                                     const struct sockaddr *target, socklen_t target_len,
                                     uint8_t uplink, const uint8_t token[8])
{
    entry_t *e = NULL;
    for (int i = 0; i < MQVPN_MAX_PATHS; i++) {
        if (r->e[i].state == MQVPN_REACTOR_ENTRY_FREE) {
            e = &r->e[i];
            break;
        }
    }
    if (!e) {
        LOG_ERR("android-reactor: borrowed line %s: table full", iface ? iface : "");
        return -1;
    }
    if (target_len > sizeof(e->peer)) return -1;
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) < 0) {
        LOG_ERR("android-reactor: borrowed line %s: non-blocking: %s", iface ? iface : "",
                strerror(errno));
        return -1;
    }
    memset(e, 0, sizeof(*e));
    snprintf(e->tag, sizeof(e->tag), "%s", (iface && iface[0]) ? iface : "borrowed");

    mqvpn_path_desc_t desc;
    memset(&desc, 0, sizeof(desc));
    desc.struct_size = sizeof(desc);
    snprintf(desc.iface, sizeof(desc.iface), "%s", e->tag);
    desc.flags = path_flags;
    struct sockaddr_storage ss;
    socklen_t ss_len = sizeof(ss);
    if (getsockname(fd, (struct sockaddr *)&ss, &ss_len) == 0 &&
        ss_len <= sizeof(desc.local_addr)) {
        memcpy(desc.local_addr, &ss, ss_len);
        desc.local_addr_len = ss_len;
    }

    void *ctx = NULL;
    int brc = bt_relay_path_new(fd, relay, relay_len, target, target_len, uplink, token, &ctx);
    if (brc != MQVPN_OK) {
        LOG_ERR("android-reactor: borrowed line %s: %s", e->tag, mqvpn_error_string(brc));
        memset(e, 0, sizeof(*e));
        return -1;
    }
    (void)bt_relay_path_hello(ctx);
    mqvpn_add_path_outcome_t outcome = MQVPN_ADD_PATH_OK;
    mqvpn_path_handle_t h =
        mqvpn_client_add_path(client, &desc, bt_relay_path_ops(), ctx, &outcome);
    if (h < 0) {
        LOG_ERR("android-reactor: borrowed line %s: library refused the path", e->tag);
        bt_relay_path_free(ctx); /* add failed: still ours */
        memset(e, 0, sizeof(*e));
        return -1;
    }
    e->state = MQVPN_REACTOR_ENTRY_ATTACHED;
    e->fd = fd;
    e->handle = h;
    e->ctx = ctx;
    e->relay = 1;
    memcpy(&e->peer, target, target_len);
    e->peer_len = target_len;
    LOG_INF("android-reactor: borrowed line path[%" PRId64 "] (%s) added, outcome=%d", h,
            e->tag, (int)outcome);
    return h;
}

/* Bondtun: a hello to the borrowed line's lender (every couple of seconds).
 * 0, or -1 when the handle is not an attached borrowed line. */
int
mqvpn_android_reactor_relay_hello(mqvpn_android_reactor_t *r, mqvpn_path_handle_t handle)
{
    entry_t *e = find_entry(r, handle);
    if (!e || !e->relay || e->state != MQVPN_REACTOR_ENTRY_ATTACHED) return -1;
    return bt_relay_path_hello(e->ctx);
}

/* Bondtun: out = {ms since the lender last said the line is up (-1: never),
 * its last status (-1: none yet), datagrams sent, datagrams received}.
 * 0, or -1 when the handle is not an attached borrowed line. */
int
mqvpn_android_reactor_relay_status(mqvpn_android_reactor_t *r, mqvpn_path_handle_t handle,
                                   int64_t out[4])
{
    entry_t *e = find_entry(r, handle);
    if (!e || !e->relay || e->state != MQVPN_REACTOR_ENTRY_ATTACHED) return -1;
    bt_relay_status_t st;
    memset(&st, 0, sizeof(st));
    bt_relay_path_status(e->ctx, &st);
    out[0] = st.acked_ms ? (int64_t)(now_ms() - st.acked_ms) : -1;
    out[1] = st.last_status;
    out[2] = (int64_t)st.tx_datagrams;
    out[3] = (int64_t)st.rx_datagrams;
    return 0;
}

int
mqvpn_android_reactor_entry_state(const mqvpn_android_reactor_t *r,
""",
      "reactor: add_relay_path, relay_hello, relay_status")
patch(REACTOR_H,
      "int mqvpn_android_reactor_set_tun(mqvpn_android_reactor_t *r, int fd);\n",
      "int mqvpn_android_reactor_set_tun(mqvpn_android_reactor_t *r, int fd);\n"
      "\n"
      "/* Bondtun (tools/android-patches.sh 7): borrowed lines (relay/bt_relay.h). */\n"
      "#include <stdint.h>\n"
      "#include <sys/socket.h>\n"
      "mqvpn_path_handle_t mqvpn_android_reactor_add_relay_path(\n"
      "    mqvpn_android_reactor_t *r, mqvpn_client_t *client, int fd, const char *iface,\n"
      "    uint32_t path_flags, const struct sockaddr *relay, socklen_t relay_len,\n"
      "    const struct sockaddr *target, socklen_t target_len, uint8_t uplink,\n"
      "    const uint8_t token[8]);\n"
      "int mqvpn_android_reactor_relay_hello(mqvpn_android_reactor_t *r, mqvpn_path_handle_t handle);\n"
      "int mqvpn_android_reactor_relay_status(mqvpn_android_reactor_t *r, mqvpn_path_handle_t handle,\n"
      "                                       int64_t out[4]);\n",
      "reactor.h: borrowed lines")
patch(JNI,
      "/* closeFd(fd) → 0, or the errno of a failed close(2) (NativeBridge.closeFd\n",
      r"""/* Bondtun (tools/android-patches.sh 7): an address from Kotlin's bytes (4 or 16). */
static int
bt_jni_sockaddr(JNIEnv *env, jbyteArray ip, jint port, struct sockaddr_storage *ss,
                socklen_t *len)
{
    memset(ss, 0, sizeof(*ss));
    jsize n = ip ? (*env)->GetArrayLength(env, ip) : 0;
    if (n == 4) {
        struct sockaddr_in *a = (struct sockaddr_in *)ss;
        a->sin_family = AF_INET;
        a->sin_port = htons((uint16_t)port);
        (*env)->GetByteArrayRegion(env, ip, 0, 4, (jbyte *)&a->sin_addr);
        *len = sizeof(*a);
        return 1;
    }
    if (n == 16) {
        struct sockaddr_in6 *a = (struct sockaddr_in6 *)ss;
        a->sin6_family = AF_INET6;
        a->sin6_port = htons((uint16_t)port);
        (*env)->GetByteArrayRegion(env, ip, 0, 16, (jbyte *)&a->sin6_addr);
        *len = sizeof(*a);
        return 1;
    }
    return 0;
}

/* Bondtun: reactorAddRelayPath(...) → long (path handle), -1 on failure with
 * the fd untouched (Kotlin closes it). A borrowed line: datagrams to the
 * lender at relayIp:relayPort, forwarded to targetIp:targetPort. */
JNIEXPORT jlong JNICALL
JNI_FN(reactorAddRelayPath)(JNIEnv *env, jobject thiz, jlong reactor, jlong client, jint fd,
                            jstring iface, jint flags, jbyteArray relayIp, jint relayPort,
                            jbyteArray targetIp, jint targetPort, jint uplink,
                            jbyteArray token)
{
    (void)thiz;
    char name[16] = {0};
    if (iface) {
        const char *n = (*env)->GetStringUTFChars(env, iface, NULL);
        if (!n) return -1;
        snprintf(name, sizeof(name), "%s", n);
        (*env)->ReleaseStringUTFChars(env, iface, n);
    }
    struct sockaddr_storage rs, ts;
    socklen_t rl = 0, tl = 0;
    if (!bt_jni_sockaddr(env, relayIp, relayPort, &rs, &rl) ||
        !bt_jni_sockaddr(env, targetIp, targetPort, &ts, &tl))
        return -1;
    if (!token || (*env)->GetArrayLength(env, token) != 8) return -1;
    uint8_t tok[8];
    (*env)->GetByteArrayRegion(env, token, 0, 8, (jbyte *)tok);
    return (jlong)mqvpn_android_reactor_add_relay_path(
        (mqvpn_android_reactor_t *)(intptr_t)reactor, (mqvpn_client_t *)(intptr_t)client,
        (int)fd, name, (uint32_t)flags, (struct sockaddr *)&rs, rl, (struct sockaddr *)&ts, tl,
        (uint8_t)uplink, tok);
}

/* Bondtun: reactorRelayHello(reactor, pathHandle) → int. Engine thread. */
JNIEXPORT jint JNICALL
JNI_FN(reactorRelayHello)(JNIEnv *env, jobject thiz, jlong reactor, jlong pathHandle)
{
    (void)env;
    (void)thiz;
    return mqvpn_android_reactor_relay_hello((mqvpn_android_reactor_t *)(intptr_t)reactor,
                                             (mqvpn_path_handle_t)pathHandle);
}

/* Bondtun: reactorRelayStatus(reactor, pathHandle) → long[4] or null. Engine thread. */
JNIEXPORT jlongArray JNICALL
JNI_FN(reactorRelayStatus)(JNIEnv *env, jobject thiz, jlong reactor, jlong pathHandle)
{
    (void)thiz;
    int64_t out[4];
    if (mqvpn_android_reactor_relay_status((mqvpn_android_reactor_t *)(intptr_t)reactor,
                                           (mqvpn_path_handle_t)pathHandle, out) != 0)
        return NULL;
    jlongArray a = (*env)->NewLongArray(env, 4);
    if (!a) return NULL;
    jlong v[4] = {(jlong)out[0], (jlong)out[1], (jlong)out[2], (jlong)out[3]};
    (*env)->SetLongArrayRegion(env, a, 0, 4, v);
    return a;
}

/* closeFd(fd) → 0, or the errno of a failed close(2) (NativeBridge.closeFd
""",
      "JNI: borrowed lines")
patch(BRIDGE,
      "    external fun reactorSetTun(reactor: Long, fd: Int): Int\n",
      "    external fun reactorSetTun(reactor: Long, fd: Int): Int\n"
      "\n"
      "    /** Bondtun: a borrowed line (tools/android-patches.sh 7); handle or -1 (the fd stays the caller's). Engine thread. */\n"
      "    external fun reactorAddRelayPath(\n"
      "        reactor: Long, client: Long, fd: Int, iface: String, flags: Int,\n"
      "        relayIp: ByteArray, relayPort: Int, targetIp: ByteArray, targetPort: Int,\n"
      "        uplink: Int, token: ByteArray,\n"
      "    ): Long\n"
      "\n"
      "    /** Bondtun: a hello to a borrowed line's lender; 0 or -1. Engine thread. */\n"
      "    external fun reactorRelayHello(reactor: Long, pathHandle: Long): Int\n"
      "\n"
      "    /** Bondtun: [ms since the lender said up (-1 never), last status, sent, received], null if no such line. */\n"
      "    external fun reactorRelayStatus(reactor: Long, pathHandle: Long): LongArray?\n",
      "NativeBridge: borrowed lines")
patch(TUNNEL,
      "    fun setTunReader(fd: Int): Int = NativeBridge.reactorSetTun(reactorHandle, fd)\n",
      "    fun setTunReader(fd: Int): Int = NativeBridge.reactorSetTun(reactorHandle, fd)\n"
      "\n"
      "    /** Bondtun: a borrowed line; handle (>= 0) or -1, when the caller still owns and closes [fd]. */\n"
      "    fun addRelayPath(\n"
      "        fd: Int, iface: String, backup: Boolean, relayIp: ByteArray, relayPort: Int,\n"
      "        targetIp: ByteArray, targetPort: Int, uplink: Int, token: ByteArray,\n"
      "    ): Long = live(-1L) {\n"
      "        NativeBridge.reactorAddRelayPath(\n"
      "            reactorHandle, it, fd, iface, if (backup) NativeBridge.PATH_FLAG_BACKUP else 0,\n"
      "            relayIp, relayPort, targetIp, targetPort, uplink, token,\n"
      "        )\n"
      "    }\n"
      "\n"
      "    fun relayHello(pathHandle: Long): Int = live(-1) { NativeBridge.reactorRelayHello(reactorHandle, pathHandle) }\n"
      "\n"
      "    fun relayStatus(pathHandle: Long): LongArray? = live(null) { NativeBridge.reactorRelayStatus(reactorHandle, pathHandle) }\n",
      "MqvpnTunnel: borrowed lines")
patch(SESSION,
      "    private var pathManager: PathManager? = null\n",
      "    private var pathManager: PathManager? = null\n"
      "    private var borrowed: com.mqvpn.sdk.core.internal.BorrowedLines? = null // Bondtun\n",
      "Session: holds the borrowed lines")
patch(SESSION,
      "            pathManager = pm\n",
      "            pathManager = pm\n"
      "            // Bondtun: the lines other devices lend (tools/android/BorrowedLines.kt)\n"
      "            borrowed = com.mqvpn.sdk.core.internal.BorrowedLines(\n"
      "                executor, t, scope, config.serverAddress, config.serverPort,\n"
      "                log = { level, msg -> service.onLog(level, msg) },\n"
      "                onFatal = { reason ->\n"
      "                    Log.e(TAG, \"ending the session: $reason\")\n"
      "                    service.stopSession(this)\n"
      "                },\n"
      "            ).also { it.start() }\n",
      "Session: starts the borrowed lines")
patch(SESSION,
      "    fun handleBadFd(handle: Long) {\n",
      "    /** Bondtun: the lines to borrow now. Engine thread. */\n"
      "    fun setBorrowed(lines: List<com.mqvpn.sdk.core.model.BorrowedLine>) {\n"
      "        borrowed?.set(lines)\n"
      "    }\n"
      "\n"
      "    fun handleBadFd(handle: Long) {\n",
      "Session: setBorrowed")
patch(SESSION,
      "        machine.tearingDown()\n",
      "        machine.tearingDown()\n"
      "        borrowed?.stop() // Bondtun: no more hellos or adds\n",
      "Session: stops the borrowed lines first")
patch(SESSION,
      "                pathManager?.closeAllFds() // sockets are ours; closed AFTER the destroy\n",
      "                pathManager?.closeAllFds() // sockets are ours; closed AFTER the destroy\n"
      "                borrowed?.closeAllFds() // Bondtun: the borrowed lines' sockets too\n",
      "Session: closes the borrowed lines' sockets after the destroy")
patch(SERVICE,
      "    private var session: Session? = null // executor thread only\n",
      "    private var session: Session? = null // executor thread only\n"
      "    /** Bondtun: the lines to borrow; a new session starts with them. */\n"
      "    @Volatile private var borrowedLines: List<com.mqvpn.sdk.core.model.BorrowedLine> = emptyList()\n",
      "MqvpnVpnService: keeps the borrowed lines")
patch(SERVICE,
      "            if (!s.open(waiter.reactorHandle)) session = null\n",
      "            if (!s.open(waiter.reactorHandle)) session = null\n"
      "            else s.setBorrowed(borrowedLines) // Bondtun\n",
      "MqvpnVpnService: a new session borrows the current lines")
patch(SERVICE,
      "    // --- Internal cleanup (idempotent) ---\n",
      "    /**\n"
      "     * Bondtun: the lines your other devices lend, to bond beside this\n"
      "     * phone's own (tools/android/BorrowedLines.kt). Any thread; replaces the\n"
      "     * last list.\n"
      "     */\n"
      "    protected fun setBorrowedLines(lines: List<com.mqvpn.sdk.core.model.BorrowedLine>) {\n"
      "        borrowedLines = lines\n"
      "        executor.enqueue { session?.setBorrowed(lines) }\n"
      "    }\n"
      "\n"
      "    // --- Internal cleanup (idempotent) ---\n",
      "MqvpnVpnService: setBorrowedLines")
PY
