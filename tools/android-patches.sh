#!/usr/bin/env bash
# Bondtun's changes to the engine's Android SDK: the Kotlin and JNI parts that
# Gradle builds with the app (the native engine itself is changed by
# engine-patches.sh). They open up the engine settings the stock SDK leaves
# out, so the S26 takes every [Engine] setting a Bondtun profile has, the same
# as the iPhone. CI runs this after checking the engine out; each change stops
# the build if the source no longer looks as expected.
#   tools/android-patches.sh [engine dir, default engine/mqvpn]
set -euo pipefail
E=${1:-engine/mqvpn}

python3 - "$E" <<'PY'
import sys

E = sys.argv[1]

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
PY
