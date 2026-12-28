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
/* Added to the engine by tools/engine-patches.sh section 17: a call's home line. */
void mqvpn_bondtun_set_call_line(int line);
/* Sections 16 and 19: rescue-uploads and thin-confirmations. */
void xqc_bondtun_set_rescue_uploads(int on);
void xqc_bondtun_set_thin_acks(int on);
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

JNIEXPORT void JNICALL
JNI_FN(bondtunSetCallLine)(JNIEnv *env, jobject thiz, jint line)
{
    (void)env;
    (void)thiz;
    mqvpn_bondtun_set_call_line(line);
}

JNIEXPORT void JNICALL
JNI_FN(bondtunSetUplinkHelp)(JNIEnv *env, jobject thiz, jboolean rescue_uploads, jboolean thin_acks)
{
    (void)env;
    (void)thiz;
    xqc_bondtun_set_rescue_uploads(rescue_uploads);
    xqc_bondtun_set_thin_acks(thin_acks);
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

    /** The line calls run on (engine-patches.sh section 17), process-wide: 0 the least delay, 1 own cellular, 2 own Wi-Fi, 3 borrowed, 4 off. */
    external fun bondtunSetCallLine(line: Int)

    /** rescue-uploads and thin-confirmations (engine-patches.sh sections 16 and 19), process-wide. */
    external fun bondtunSetUplinkHelp(rescueUploads: Boolean, thinAcks: Boolean)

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
    /** The line calls run on (engine-patches.sh section 17): 0 the least delay, 1 own cellular, 2 own Wi-Fi, 3 borrowed, 4 off. */
    val callLine: Int = 1,
    /** rescue-uploads and thin-confirmations (engine-patches.sh sections 16 and 19). */
    val rescueUploads: Boolean = true,
    val thinConfirmations: Boolean = true,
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
            NativeBridge.bondtunSetCallLine(config.callLine)
            NativeBridge.bondtunSetUplinkHelp(config.rescueUploads, config.thinConfirmations)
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

# 7. "Ask the server to match" carries this phone's BBR numbers too
# (engine-patches.sh 13): what was sent, the server's answer and the
# profile's numbers this phone itself refused ride in TunnelInfo, for the
# app to show beside each number.
TINFO = "android/sdk-core/src/main/kotlin/com/mqvpn/sdk/core/model/TunnelInfo.kt"
patch(JNI, macro, macro + r"""
/* engine-patches.sh 13: what this phone asks the server to match, and its answer. */
int xqc_bondtun_cc_describe(char *buf, size_t len);
int mqvpn_client_bondtun_cc_echo(mqvpn_client_t *client, char *buf, size_t len);

JNIEXPORT jstring JNICALL
JNI_FN(bondtunCcDescribe)(JNIEnv *env, jobject thiz)
{
    (void)thiz;
    char buf[2048];
    if (xqc_bondtun_cc_describe(buf, sizeof buf) < 0) buf[0] = '\0';
    return (*env)->NewStringUTF(env, buf);
}

JNIEXPORT jstring JNICALL
JNI_FN(bondtunCcEcho)(JNIEnv *env, jobject thiz, jlong client)
{
    (void)thiz;
    char buf[600];
    if (mqvpn_client_bondtun_cc_echo((mqvpn_client_t *)(intptr_t)client, buf, sizeof buf) < 0)
        buf[0] = '\0';
    return (*env)->NewStringUTF(env, buf);
}
""", "JNI: the numbers sent to the server, and its answer")
patch(BRIDGE,
      "    external fun bondtunResetCcValues()\n",
      "    external fun bondtunResetCcValues()\n\n"
      "    /** The BBR numbers this phone's profile sets, as sent for the server to match (\"algo.key=value;...\"). */\n"
      "    external fun bondtunCcDescribe(): String\n\n"
      "    /** The server's answer on this connection: \"used=N;refused=algo.key:why,...\", \"\" for none. */\n"
      "    external fun bondtunCcEcho(client: Long): String\n",
      "NativeBridge: the numbers sent to the server, and its answer")
patch(TUNNEL,
      "    fun getState(): Int = live(STATE_CLOSED) { NativeBridge.getState(it) }\n",
      "    fun getState(): Int = live(STATE_CLOSED) { NativeBridge.getState(it) }\n\n"
      "    /** Bondtun: the server's answer to this phone's BBR numbers (\"\" for none). */\n"
      "    fun ccEcho(): String = live(\"\") { NativeBridge.bondtunCcEcho(it) }\n",
      "MqvpnTunnel: the server's answer")
patch(TUNNEL,
      "            NativeBridge.bondtunResetCcValues()\n"
      "            for ((k, v) in config.ccValues.toSortedMap()) {\n"
      "                val dot = k.indexOf('.')\n"
      "                if (dot > 0) warnIf(NativeBridge.bondtunSetCcValue(k.substring(0, dot), k.substring(dot + 1), v), \"BBR number $k\")\n"
      "            }\n",
      "            NativeBridge.bondtunResetCcValues()\n"
      "            val refused = mutableListOf<String>()\n"
      "            for ((k, v) in config.ccValues.toSortedMap()) {\n"
      "                val dot = k.indexOf('.')\n"
      "                if (dot <= 0) continue\n"
      "                val rc = NativeBridge.bondtunSetCcValue(k.substring(0, dot), k.substring(dot + 1), v)\n"
      "                warnIf(rc, \"BBR number $k\")\n"
      "                if (rc != 0) refused += k\n"
      "            }\n"
      "            ccRefusedHere = refused\n",
      "MqvpnTunnel: keeps the numbers the engine refused")
patch(TUNNEL,
      "    companion object {\n",
      "    companion object {\n"
      "        /** Bondtun: the profile's BBR numbers the engine refused at the last connect (physically impossible). */\n"
      "        @Volatile var ccRefusedHere: List<String> = emptyList()\n",
      "MqvpnTunnel: where the refused numbers are kept")
patch(TINFO,
      "    val connectedAtMs: Long = 0,\n)\n",
      "    val connectedAtMs: Long = 0,\n"
      "    /** Bondtun: the BBR numbers sent for the server to match (null: not asked). */\n"
      "    val ccSent: String? = null,\n"
      "    /** Bondtun: the server's answer (\"used=N;refused=algo.key:why,...\"; null: none). */\n"
      "    val ccServer: String? = null,\n"
      "    /** Bondtun: the profile's BBR numbers this phone itself refused. */\n"
      "    val ccRefusedHere: List<String> = emptyList(),\n)\n",
      "TunnelInfo: the numbers and the server's answer")
patch(SESSION,
      "            requestedScheduler = config.scheduler.takeIf { config.requestServerScheduler },\n"
      "            connectedAtMs = System.currentTimeMillis(),\n",
      "            requestedScheduler = config.scheduler.takeIf { config.requestServerScheduler },\n"
      "            connectedAtMs = System.currentTimeMillis(),\n"
      "            ccSent = if (config.requestServerScheduler) com.mqvpn.sdk.native_.NativeBridge.bondtunCcDescribe().ifEmpty { null } else null,\n"
      "            ccServer = t.ccEcho().ifEmpty { null },\n"
      "            ccRefusedHere = MqvpnTunnel.ccRefusedHere,\n",
      "Session: the numbers and the server's answer reach the app")

# 8. [Lines] both-sims (the app's SimLines.kt): the other SIM's line is a
# RESTRICTED cellular network, the only kind Android serves on the non-data
# SIM, and the watcher's request matches unrestricted networks only. With the
# switch on it matches restricted ones too, cellular only: Wi-Fi and the rest
# stay as they were. Off (the default), nothing changes.
MONITOR = "android/sdk-network/src/main/kotlin/com/mqvpn/sdk/network/NetworkMonitor.kt"
patch(MONITOR,
      "            .addCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)\n"
      "            .build()\n",
      "            .addCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)\n"
      "            .apply { if (restrictedCellular) removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED) }\n"
      "            .build()\n",
      "NetworkMonitor: both-sims also watches restricted networks")
patch(MONITOR,
      "                val type = classifyTransport(capabilities)\n",
      "                // Bondtun both-sims: a restricted network counts only if it is cellular\n"
      "                if (!capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED) &&\n"
      "                    !capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) return\n"
      "                val type = classifyTransport(capabilities)\n",
      "NetworkMonitor: restricted networks only when cellular")
patch(MONITOR,
      "        private const val TAG = \"NetworkMonitor\"\n",
      "        private const val TAG = \"NetworkMonitor\"\n\n"
      "        /** Bondtun [Lines] both-sims: also bond restricted cellular networks (read at start). */\n"
      "        @JvmStatic @Volatile var restrictedCellular: Boolean = false\n",
      "NetworkMonitor: the both-sims switch")

# 9. [Lines] borrow-cellular: the S26 bonds an iPhone's cellular, lent over the
# local network the two share (its own hotspot, say), as the iPhones have
# always done with the S26's lines (relay/bt_relay.h, ios RelayManager.swift).
# The relay transport is the iPhone's own C code; the reactor learns to poll a
# borrowed line next to the phone's own (tools/android/relay_reactor.c), and
# BorrowedLines.kt finds the lenders and adds and drops their lines. Off (the
# default), none of it runs.
import shutil
RELAY = f"{TOOLS}/../relay"
for f in ("bt_relay.c", "bt_relay.h"):
    shutil.copy(f"{RELAY}/{f}", f"{E}/src/platform/android/{f}")
patch("CMakeLists.txt",
      "                   src/platform/android/reactor.c)\n",
      "                   src/platform/android/reactor.c src/platform/android/bt_relay.c)\n",
      "the engine's own reactor test builds with it")
patch(REACTOR_H,
      "#include \"libmqvpn.h\"\n",
      "#include \"bt_relay.h\"\n#include \"libmqvpn.h\"\n",
      "reactor.h: the relay transport")
patch(REACTOR_H,
      "int mqvpn_android_reactor_set_tun(mqvpn_android_reactor_t *r, int fd);\n",
      "int mqvpn_android_reactor_set_tun(mqvpn_android_reactor_t *r, int fd);\n\n"
      "/* Bondtun (tools/android-patches.sh 9): a line borrowed from the device at\n"
      " * `lender`, which forwards to `server` (the address the client was given)\n"
      " * out of its `uplink`. fd as in add_path: non-blocking, borrowed, untouched\n"
      " * on failure (-1). Leaves through remove_path and path_released. */\n"
      "mqvpn_path_handle_t mqvpn_android_reactor_add_relay(\n"
      "    mqvpn_android_reactor_t *r, mqvpn_client_t *client, int fd, const char *name,\n"
      "    const struct sockaddr *lender, socklen_t lender_len, const struct sockaddr *server,\n"
      "    socklen_t server_len, uint8_t uplink, const uint8_t token[8], uint32_t path_flags);\n"
      "/* Its hello (every couple of seconds), and what the lender last answered.\n"
      " * 0, or -1 when this is no borrowed line in use. */\n"
      "int mqvpn_android_reactor_relay_hello(mqvpn_android_reactor_t *r, mqvpn_path_handle_t handle);\n"
      "int mqvpn_android_reactor_relay_status(mqvpn_android_reactor_t *r, mqvpn_path_handle_t handle,\n"
      "                                       bt_relay_status_t *out);\n"
      "/* All of them forward to another server from now on (section 11). */\n"
      "void mqvpn_android_reactor_relay_set_server(mqvpn_android_reactor_t *r,\n"
      "                                            const struct sockaddr *server, socklen_t server_len);\n",
      "reactor.h: borrowed lines")
patch(REACTOR,
      "    char tag[16];\n} entry_t;\n",
      "    char tag[16];\n"
      "    int relay; /* Bondtun: a borrowed line; ctx is a bt_relay path */\n"
      "    struct sockaddr_storage peer; /* the server, as the client was given it */\n"
      "    socklen_t peer_len;\n} entry_t;\n",
      "reactor.c: borrowed lines in the table")
patch(REACTOR,
      "read_rx(const entry_t *e, uint64_t *receives, uint64_t *datagrams)\n{\n",
      "read_rx(const entry_t *e, uint64_t *receives, uint64_t *datagrams)\n{\n"
      "    if (e->relay) { /* Bondtun: one datagram per receive */\n"
      "        bt_relay_status_t rs;\n"
      "        bt_relay_path_status(e->ctx, &rs);\n"
      "        *receives = *datagrams = rs.rx_datagrams;\n"
      "        return;\n"
      "    }\n",
      "reactor.c: a borrowed line's totals")
patch(REACTOR,
      "            (void)mqvpn_bind_posix_path_drain(e->ctx, client, e->handle,\n"
      "                                              REACTOR_DRAIN_BUDGET);\n",
      "            if (e->relay) /* Bondtun: borrowed */\n"
      "                (void)bt_relay_path_drain(e->ctx, client, e->handle,\n"
      "                                          (const struct sockaddr *)&e->peer,\n"
      "                                          e->peer_len, REACTOR_DRAIN_BUDGET);\n"
      "            else\n"
      "                (void)mqvpn_bind_posix_path_drain(e->ctx, client, e->handle,\n"
      "                                                  REACTOR_DRAIN_BUDGET);\n",
      "reactor.c: reads a borrowed line")
patch(REACTOR,
      "\nint\nmqvpn_android_reactor_remove_path(",
      open(f"{TOOLS}/android/relay_reactor.c").read() + "\nint\nmqvpn_android_reactor_remove_path(",
      "reactor.c: adds a borrowed line")
patch(JNI,
      "    int tun_fd;           /* cached for fast write() in tun_output */\n",
      "    int tun_fd;           /* cached for fast write() in tun_output */\n"
      "    struct sockaddr_storage server; /* Bondtun: what clientSetServerAddr resolved */\n"
      "    socklen_t server_len;\n",
      "JNI: room for the server's address")
patch(JNI,
      "    int rc = mqvpn_client_set_server_addr(c, res->ai_addr, (socklen_t)res->ai_addrlen);\n",
      "    int rc = mqvpn_client_set_server_addr(c, res->ai_addr, (socklen_t)res->ai_addrlen);\n"
      "    /* Bondtun: a borrowed line's lender is told where to forward to. Engine\n"
      "     * thread, like relayAddPath, which reads it. */\n"
      "    jni_ctx_t *ctx = ctx_lookup(c, 0);\n"
      "    if (rc == MQVPN_OK && ctx && res->ai_addrlen <= sizeof(ctx->server)) {\n"
      "        memcpy(&ctx->server, res->ai_addr, res->ai_addrlen);\n"
      "        ctx->server_len = (socklen_t)res->ai_addrlen;\n"
      "    }\n",
      "JNI: keeps the server's address")
patch(JNI,
      "/* clientTick(client) → int */\n",
      "/* Bondtun: that address, for relay_jni.c. */\n"
      "int bt_jni_server_addr(mqvpn_client_t *client, struct sockaddr_storage *out, socklen_t *len);\n"
      "int\n"
      "bt_jni_server_addr(mqvpn_client_t *client, struct sockaddr_storage *out, socklen_t *len)\n"
      "{\n"
      "    jni_ctx_t *ctx = ctx_lookup(client, 0);\n"
      "    if (!ctx || !ctx->server_len) return 0;\n"
      "    *out = ctx->server;\n"
      "    *len = ctx->server_len;\n"
      "    return 1;\n"
      "}\n\n"
      "/* clientTick(client) → int */\n",
      "JNI: hands out the server's address")
shutil.copy(f"{TOOLS}/android/relay_jni.c", f"{E}/android/sdk-native/src/main/jni/relay_jni.c")
patch("android/sdk-native/src/main/jni/CMakeLists.txt",
      "    ${MQVPN_ROOT}/src/platform/android/reactor.c)\n",
      "    relay_jni.c\n"
      "    ${MQVPN_ROOT}/src/platform/android/bt_relay.c\n"
      "    ${MQVPN_ROOT}/src/platform/android/reactor.c)\n"
      "target_include_directories(mqvpn_jni PRIVATE ${MQVPN_ROOT}/src/platform/android)\n",
      "JNI: borrowed lines built in")
patch(BRIDGE,
      "    external fun bondtunResetCcValues()\n",
      "    external fun bondtunResetCcValues()\n\n"
      "    /** Borrowed lines (tools/android/relay_jni.c): a socket for one, or for the search; -1: none. Any thread. */\n"
      "    external fun relaySocket(): Int\n\n"
      "    /** This phone's name in UTF-8, sent to every lender from now on. Any thread. */\n"
      "    external fun relaySetName(name: ByteArray)\n\n"
      "    /** Fill this line first (1) or last (-1); 0 normal (tools/engine-patches.sh 21). */\n"
      "    external fun clientSetPathPriority(client: Long, handle: Long, level: Int): Int\n\n"
      "    /** Asks the device at [ip] (4 bytes) which lines it lends. */\n"
      "    external fun relayProbe(fd: Int, ip: ByteArray, token: ByteArray): Int\n\n"
      "    /** The next answer: 4 bytes of address, the lines (1 cellular, 2 Wi-Fi), the name in UTF-8; null: none waiting. */\n"
      "    external fun relayReadOffer(fd: Int): ByteArray?\n\n"
      "    /** Bonds the cellular of the device at [ip]: the path handle, or -1 with [fd] untouched. [name]: 1-15 bytes. */\n"
      "    external fun relayAddPath(reactor: Long, client: Long, fd: Int, name: ByteArray, ip: ByteArray, token: ByteArray, flags: Int): Long\n\n"
      "    /** Keeps the line open on the lender; -1: no borrowed line in use. */\n"
      "    external fun relayHello(reactor: Long, handle: Long): Int\n\n"
      "    /** [the lender's last answer, ms since it said it forwards, ms of refused sends]; null: no borrowed line in use. */\n"
      "    external fun relayStatus(reactor: Long, client: Long, handle: Long): LongArray?\n",
      "NativeBridge: borrowed lines")
patch(TUNNEL,
      "    /** Orderly removal; the caller closes the fd afterwards, then calls [pathReleased]. */\n",
      "    /** Bondtun: bonds the cellular of the lender at [ip] (borrow/BorrowedLines.kt). As [addPath]. */\n"
      "    internal fun addRelayPath(fd: Int, name: String, ip: ByteArray, token: ByteArray, backup: Boolean): Long = live(-1L) {\n"
      "        NativeBridge.relayAddPath(\n"
      "            reactorHandle, it, fd, name.toByteArray(), ip, token, if (backup) NativeBridge.PATH_FLAG_BACKUP else 0,\n"
      "        )\n"
      "    }\n\n"
      "    internal fun setPathPriority(pathHandle: Long, level: Int): Int =\n"
      "        live(ERR_INVALID_STATE) { NativeBridge.clientSetPathPriority(it, pathHandle, level) }\n\n"
      "    internal fun relayHello(pathHandle: Long): Int =\n"
      "        live(ERR_INVALID_STATE) { NativeBridge.relayHello(reactorHandle, pathHandle) }\n\n"
      "    internal fun relayStatus(pathHandle: Long): LongArray? =\n"
      "        live(null) { NativeBridge.relayStatus(reactorHandle, it, pathHandle) }\n\n"
      "    /** Orderly removal; the caller closes the fd afterwards, then calls [pathReleased]. */\n",
      "MqvpnTunnel: borrowed lines")
patch(CONFIG,
      "    val enginePriority: Int? = null,\n",
      "    val enginePriority: Int? = null,\n"
      "    /** Borrow the cellular of devices with this team key (borrow/BorrowedLines.kt); empty: off. */\n"
      "    val borrowTeamKey: String = \"\",\n"
      "    /** A borrowed line this slow (ms) next to a much faster one is benched for a while; 0: never. */\n"
      "    val borrowedLagLimitMs: Int = 0,\n",
      "MqvpnConfig: borrowed lines")
import os
BORROW = f"{E}/android/sdk-core/src/main/kotlin/com/mqvpn/sdk/core/borrow"
os.makedirs(BORROW, exist_ok=True)
for f in ("BorrowPolicy.kt", "BorrowedLines.kt", "LinkPicks.kt", "LinePriority.kt"):
    shutil.copy(f"{TOOLS}/android/{f}", f"{BORROW}/{f}")
patch(SESSION,
      "    private var bridge: TunnelBridge? = null\n",
      "    private var borrowed: com.mqvpn.sdk.core.borrow.BorrowedLines? = null // Bondtun: only with borrow-cellular\n"
      "    private var bridge: TunnelBridge? = null\n",
      "Session: borrowed lines")
patch(SESSION,
      "            pathManager = pm\n",
      "            pathManager = pm\n"
      "            com.mqvpn.sdk.core.borrow.LinePriority(executor, t).start(scope) // Bondtun\n"
      "            // Bondtun: other devices' cellular, once this phone's own lines have the tunnel up\n"
      "            com.mqvpn.sdk.core.borrow.BorrowPolicy.token(config.borrowTeamKey)?.let { token ->\n"
      "                borrowed = com.mqvpn.sdk.core.borrow.BorrowedLines(\n"
      "                    executor, t, token, config.borrowedLagLimitMs,\n"
      "                    backup = config.scheduler == MqvpnConfig.Scheduler.FAILOVER,\n"
      "                    protect = { fd -> service.protect(fd) },\n"
      "                    checkReleased = pm::checkReleased,\n"
      "                    log = service::onLog,\n"
      "                ).also { it.start(scope) }\n"
      "            }\n",
      "Session: starts borrowing")
patch(SESSION,
      "        pathManager?.handleBadFd(handle)\n",
      "        if (borrowed?.handleBadFd(handle) == true) return // Bondtun\n"
      "        pathManager?.handleBadFd(handle)\n",
      "Session: a borrowed line's closed socket")
patch(SESSION,
      "                pathManager?.closeAllFds() // sockets are ours; closed AFTER the destroy\n",
      "                pathManager?.closeAllFds() // sockets are ours; closed AFTER the destroy\n"
      "                borrowed?.close() // Bondtun: and the borrowed lines'\n",
      "Session: closes the borrowed lines")

# 10. [Lines] bluetooth: Bluetooth internet as an extra line. The network
# watcher announces it (bluetoothPathEnabled), and it joins with
# MQVPN_PATH_FLAG_BACKUP under every scheduler: under wlb that makes it a line
# for uploads (engine-patches.sh 15). LineRenewal.kt opens lines again that the
# engine gave up on meanwhile.
BLUETOOTH = f"{E}/android/sdk-core/src/main/kotlin/com/mqvpn/sdk/core/bluetooth"
os.makedirs(BLUETOOTH, exist_ok=True)
shutil.copy(f"{TOOLS}/android/LineRenewal.kt", f"{BLUETOOTH}/LineRenewal.kt")
PATHS = "android/sdk-core/src/main/kotlin/com/mqvpn/sdk/core/internal/PathManager.kt"
patch(PATHS,
      "    config.scheduler == MqvpnConfig.Scheduler.FAILOVER && when (path.type) {\n",
      "    (config.scheduler == MqvpnConfig.Scheduler.FAILOVER || path.type == PathType.BLUETOOTH) && when (path.type) {\n",
      "PathManager: Bluetooth is flagged under every scheduler")
patch(PATHS,
      "    private val pathFds = mutableMapOf<Long, Int>()           // pathHandle → fd\n",
      "    private val pathFds = mutableMapOf<Long, Int>()           // pathHandle → fd\n\n"
      "    /** Bondtun: the line on this network, if it has one. Engine thread. */\n"
      "    fun handleOf(network: Network): Long? = pathHandles[network]\n",
      "PathManager: which line a network has")
patch(SESSION,
      "            m.start { event -> scope.launch(Dispatchers.IO) { pm.handleEvent(event) } }\n",
      "            m.start { event -> scope.launch(Dispatchers.IO) { pm.handleEvent(event) } }\n"
      "            // Bondtun: lines given up on while Bluetooth keeps the tunnel up\n"
      "            if (config.bluetoothPathEnabled) {\n"
      "                com.mqvpn.sdk.core.bluetooth.BluetoothCompanion(\n"
      "                    executor, t, m, pm,\n"
      "                    covered = { network -> borrowed?.covers(network) == true },\n"
      "                    log = service::onLog,\n"
      "                ).start(scope)\n"
      "            }\n",
      "Session: opens given-up lines again next to Bluetooth")

# 11. The backup server (profile: auto-switch, off by default): while a server
# doesn't answer, the session moves its client to the other one
# (engine-patches.sh 20, tools/android/BackupServer.kt) without the VPN service
# stopping in between. Without a backup in the config nothing here runs.
shutil.copy(f"{TOOLS}/android/backup_jni.c", f"{E}/android/sdk-native/src/main/jni/backup_jni.c")
patch("android/sdk-native/src/main/jni/CMakeLists.txt",
      "    relay_jni.c\n",
      "    relay_jni.c\n    backup_jni.c\n",
      "JNI: the backup server built in")
patch(JNI,
      "/* Bondtun: that address, for relay_jni.c. */\n",
      "/* Bondtun: the client moved to another server (backup_jni.c). */\n"
      "void bt_jni_set_server_addr(mqvpn_client_t *client, const struct sockaddr *addr, socklen_t len);\n"
      "void\n"
      "bt_jni_set_server_addr(mqvpn_client_t *client, const struct sockaddr *addr, socklen_t len)\n"
      "{\n"
      "    jni_ctx_t *ctx = ctx_lookup(client, 0);\n"
      "    if (!ctx || len > sizeof(ctx->server)) return;\n"
      "    memset(&ctx->server, 0, sizeof(ctx->server));\n"
      "    memcpy(&ctx->server, addr, len);\n"
      "    ctx->server_len = len;\n"
      "}\n\n"
      "/* Bondtun: that address, for relay_jni.c. */\n",
      "JNI: the server's address after a switch")
patch(BRIDGE,
      "    external fun bondtunResetCcValues()\n",
      "    external fun bondtunResetCcValues()\n\n"
      "    /** Another server for a client that isn't connected (tools/android/backup_jni.c): 0, or -1 with nothing changed. */\n"
      "    external fun switchServer(\n"
      "        reactor: Long, client: Long, ip: ByteArray, host: String, port: Int, site: String, key: String, pin: String,\n"
      "    ): Int\n",
      "NativeBridge: the backup server")
patch(TUNNEL,
      "    fun connect(): Int = live(ERR_INVALID_STATE) { NativeBridge.clientConnect(it) }\n",
      "    fun connect(): Int = live(ERR_INVALID_STATE) { NativeBridge.clientConnect(it) }\n\n"
      "    /** Bondtun: tries [to], at [ip], from now on (backup/BackupServer.kt); not 0: not now, nothing changed. */\n"
      "    internal fun switchServer(to: com.mqvpn.sdk.core.backup.ServerChoice, ip: ByteArray): Int = live(ERR_INVALID_STATE) {\n"
      "        NativeBridge.switchServer(reactorHandle, it, ip, to.host, to.port, to.siteName, to.key, to.pin)\n"
      "    }\n",
      "MqvpnTunnel: the backup server")
patch(CONFIG,
      "    val borrowedLagLimitMs: Int = 0,\n",
      "    val borrowedLagLimitMs: Int = 0,\n"
      "    /** Where to go when the server doesn't answer (backup/BackupServer.kt); null: nowhere, wait for it. */\n"
      "    val backupServer: com.mqvpn.sdk.core.backup.ServerChoice? = null,\n",
      "MqvpnConfig: the backup server")
BACKUP = f"{E}/android/sdk-core/src/main/kotlin/com/mqvpn/sdk/core/backup"
os.makedirs(BACKUP, exist_ok=True)
shutil.copy(f"{TOOLS}/android/BackupServer.kt", f"{BACKUP}/BackupServer.kt")
MACHINE = "android/sdk-core/src/main/kotlin/com/mqvpn/sdk/core/internal/SessionStateMachine.kt"
patch(MACHINE,
      "    fun started() = set(MqvpnState.Connecting)\n",
      "    /** Bondtun: with a backup server a start that fails goes on trying. */\n"
      "    var keepTrying = false\n\n"
      "    /** Bondtun: true when another server is tried instead of ending the session. */\n"
      "    var turnedAway: (Int) -> Boolean = { false }\n\n"
      "    /** Bondtun: no connection, but one is being made. */\n"
      "    val waiting: Boolean get() = !tearingDown && (last is MqvpnState.Connecting || last is MqvpnState.Reconnecting)\n\n"
      "    /** Bondtun: no server is left to try. */\n"
      "    fun giveUp(errorCode: Int) {\n"
      "        terminal(MqvpnError.fromNativeCode(errorCode))\n"
      "        stop()\n"
      "    }\n\n"
      "    fun started() = set(MqvpnState.Connecting)\n",
      "SessionStateMachine: another server to try")
patch(MACHINE,
      "        // request-level failure (bad key, non-200, rejected cert): the QUIC\n",
      "        if (!tearingDown && turnedAway(errorCode)) return // Bondtun\n"
      "        // request-level failure (bad key, non-200, rejected cert): the QUIC\n",
      "SessionStateMachine: turned away by one server")
patch(MACHINE,
      "        if (!established) {\n",
      "        if (!established && !keepTrying) {\n",
      "SessionStateMachine: a start that goes on trying")
patch(SESSION,
      "    private var bridge: TunnelBridge? = null\n",
      "    private var switching: com.mqvpn.sdk.core.backup.ServerSwitching? = null // Bondtun: only with a backup server\n"
      "    private var bridge: TunnelBridge? = null\n",
      "Session: the backup server")
patch(SESSION,
      "            pathManager = pm\n",
      "            pathManager = pm\n"
      "            // Bondtun: the backup server, while the profile lets it switch by itself\n"
      "            config.backupServer?.let { backup ->\n"
      "                val main = com.mqvpn.sdk.core.backup.ServerChoice(\n"
      "                    config.serverAddress, config.serverPort, config.tlsServerName.orEmpty(),\n"
      "                    config.authKey, config.serverPin.orEmpty(),\n"
      "                )\n"
      "                val s = com.mqvpn.sdk.core.backup.ServerSwitching(\n"
      "                    executor, t, main, backup,\n"
      "                    waiting = { machine.waiting },\n"
      "                    giveUp = machine::giveUp,\n"
      "                    log = service::onLog,\n"
      "                )\n"
      "                switching = s\n"
      "                machine.keepTrying = true\n"
      "                machine.turnedAway = s::turnedAway\n"
      "                s.start(scope)\n"
      "            }\n",
      "Session: starts watching the server")
patch(SESSION,
      "        machine.tearingDown()\n",
      "        machine.tearingDown()\n"
      "        switching?.close() // Bondtun\n",
      "Session: stops watching the server")
PY
