// Bondtun test mode: settings tried live on the running tunnel, not saved. The
// engine runs in this process, so the tried numbers go straight to it and take
// effect on the next packet, without reconnecting. Keep puts them in the
// profile; Undo, or any connect or disconnect, goes back to the profile.
package com.faxe.bondtun

import com.faxe.bondtun.profile.EngineSettings
import com.mqvpn.sdk.core.model.MqvpnState
import com.mqvpn.sdk.native_.NativeBridge
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

object TestMode {
    private val state = MutableStateFlow<Map<String, String>>(emptyMap())

    /** What is being tried, key id to value. */
    val values: StateFlow<Map<String, String>> = state.asStateFlow()

    /** Tries [value] for [id], with whatever else is being tried (null puts that one back). False while not connected. */
    fun tryLive(id: String, value: String?): Boolean {
        if (Tunnel.state.value !is MqvpnState.Connected) return false
        val next = state.value.toMutableMap()
        if (value == null) next.remove(id) else next[id] = value
        apply(next)
        state.value = next
        return true
    }

    /** Back to the profile's own numbers. */
    fun undo() {
        if (Tunnel.state.value is MqvpnState.Connected) apply(emptyMap())
        state.value = emptyMap()
    }

    /** What was tried goes into the profile (which then applies it as usual). */
    fun keep() {
        val tried = state.value
        state.value = emptyMap()
        for ((id, v) in tried) ProfileStore.set(id, v)
    }

    /** A connect or disconnect starts from the profile again. */
    fun clear() {
        state.value = emptyMap()
    }

    /** The upload budget now and what got through lately, Mbit/s; null while neither limit is on. */
    fun uploadStats(): Pair<Double, Double>? {
        val s = runCatching { NativeBridge.bondtunUploadStats() }.getOrNull() ?: return null
        if (s.size < 2 || s[0] <= 0) return null
        return s[0] / 1e6 to s[1] / 1e6
    }

    private fun apply(tried: Map<String, String>) {
        val e = EngineSettings.live(ProfileStore.values, tried)
        NativeBridge.bondtunResetCcValues()
        for ((k, v) in e.ccValues.toSortedMap()) {
            val dot = k.indexOf('.')
            if (dot > 0) NativeBridge.bondtunSetCcValue(k.substring(0, dot), k.substring(dot + 1), v)
        }
        NativeBridge.bondtunSetUploadLimits(
            e.uploadLimitBps, e.followPercent, e.followWindowMs, e.followStartBps, e.uploadBurstBytes,
        )
        EventLog.add(
            if (tried.isEmpty()) "Test mode: back to the profile"
            else "Test mode: trying " + tried.entries.sortedBy { it.key }.joinToString { "${it.key} = ${it.value}" },
        )
    }
}
