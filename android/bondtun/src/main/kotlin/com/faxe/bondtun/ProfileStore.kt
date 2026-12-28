// This phone's profile: one text file in the same format as the iPhone's
// profiles (profile/*.kt), kept in the app's own files. Every setting the
// tunnel and line sharing use comes from here; Location and the switch stay in
// ConfigStore.
package com.faxe.bondtun

import android.content.Context
import com.faxe.bondtun.profile.Diagnostic
import com.faxe.bondtun.profile.K
import com.faxe.bondtun.profile.ProfileCodec
import com.faxe.bondtun.profile.ProfileValues
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.io.File

object ProfileStore {
    data class State(val text: String, val values: ProfileValues, val diagnostics: List<Diagnostic>) {
        val errors: Int get() = diagnostics.count { it.isError }
    }

    private lateinit var file: File
    private var prefs: android.content.SharedPreferences? = null
    // One profile for everybody (SharedProfile.kt): the version this phone last
    // took from your server or sent it, and how many saves since the last send.
    @Volatile private var changes = 0
    private val state = MutableStateFlow(make(ProfileCodec.template()))
    val profile: StateFlow<State> = state.asStateFlow()

    /** The settings right now, defaults filled in. */
    val values: ProfileValues get() = state.value.values

    /** After ConfigStore.init: the first time, the profile is made from the settings saved before profiles. */
    fun init(context: Context) {
        val dir = File(context.filesDir, "profiles").apply { mkdirs() }
        file = File(dir, "Bondtun.conf")
        prefs = context.getSharedPreferences("bondtun", Context.MODE_PRIVATE)
        changes = prefs?.getInt(CHANGES, 0) ?: 0
        var text = runCatching { file.takeIf { it.exists() }?.readText() }.getOrNull() ?: firstProfile()
        val plain = ProfileCodec.dropCappedWifi(text)
        if (plain != text) {
            writeFile(plain)
            text = plain
        }
        state.value = make(text)
    }

    private fun firstProfile(): String {
        val old = ConfigStore.config.value
        val text = ProfileCodec.firstProfile(
            wifi = old.lines.wifi,
            cellular = old.lines.cellular,
            shareWifi = old.lines.shareWifi,
            teamKey = old.lines.teamKey,
            deviceName = old.lines.deviceName,
            skipApps = old.skipApps,
        )
        writeFile(text)
        EventLog.add("Profile: made from this phone's earlier settings (nothing changed)")
        return text
    }

    /** Saves the whole profile text (Edit as text). The change goes to your server for every device. */
    @Synchronized fun save(text: String) {
        writeFile(text)
        state.value = make(text)
        changes++
        prefs?.edit()?.putInt(CHANGES, changes)?.apply()
    }

    /** The shared profile's version this phone last took or sent ("" before any). */
    val sharedApplied: String get() = prefs?.getString(APPLIED, "") ?: ""

    /** The server that was with ("" before any, or from an earlier version of the app). */
    val sharedWith: String get() = prefs?.getString(APPLIED_AT, "") ?: ""

    /** Saves made here since the last one sent to the server; pass it back to [sharedSent]. */
    val unsentChanges: Int get() = changes

    /** The server at [host] took this phone's profile as [version]: saves since [sentAt] still go next time. */
    @Synchronized fun sharedSent(version: String, sentAt: Int, host: String) {
        changes = (changes - sentAt).coerceAtLeast(0)
        prefs?.edit()?.putString(APPLIED, version)?.putString(APPLIED_AT, host)?.putInt(CHANGES, changes)?.apply()
    }

    /** The server's shared profile, taken with this phone's own parts kept. */
    @Synchronized fun takeShared(shared: String, version: String, host: String) {
        val text = SharedProfile.onThisPhone(shared, state.value.text)
        writeFile(text)
        state.value = make(text)
        prefs?.edit()?.putString(APPLIED, version)?.putString(APPLIED_AT, host)?.apply()
    }

    /** One setting; null goes back to its default. */
    fun set(id: String, value: String?) {
        save(ProfileCodec.set(state.value.text, id, value))
    }

    /**
     * A whole profile copied from another device: its General and Engine
     * settings and rules, with this phone's own Lines and skip list kept.
     * Returns the server links it had ([Location]: name, link).
     */
    fun paste(remote: String): List<Pair<String, String>> {
        save(ProfileCodec.pasteKeepingLocal(remote, state.value.text))
        EventLog.add("Profile: pasted from another device")
        return ProfileCodec.parse(remote).locations
    }

    /** Back to what this phone ran before profiles (keeps the team key, name, lines and skip list). */
    fun resetToDefaults() {
        val v = values
        save(
            ProfileCodec.firstProfile(
                wifi = v.string(K.wifi) != "off",
                cellular = v.string(K.cellular) != "off",
                shareWifi = v.bool(K.shareWifi),
                teamKey = v.string(K.teamKey),
                deviceName = v.string(K.deviceName),
                skipApps = v.list(K.skipApps),
            ),
        )
    }

    private const val APPLIED = "profile.shared.version"
    private const val APPLIED_AT = "profile.shared.server"
    private const val CHANGES = "profile.shared.changes"

    private fun make(text: String): State {
        val p = ProfileCodec.parse(text)
        return State(text, ProfileValues(p.values, p.rules), p.diagnostics)
    }

    private fun writeFile(text: String) {
        if (!::file.isInitialized) return
        val tmp = File(file.parentFile, "${file.name}.tmp")
        tmp.writeText(text)
        if (!tmp.renameTo(file)) {
            file.writeText(text)
            tmp.delete()
        }
    }
}

// What line sharing and the VPN read from the profile.

val ProfileValues.teamKey: String get() = string(K.teamKey)

/** The name the other devices see (as “name cell”). */
val ProfileValues.deviceName: String get() = string(K.deviceName).ifEmpty { "Android" }

val ProfileValues.shareWifi: Boolean get() = bool(K.shareWifi)
/** Seconds reconnecting before traffic goes direct; 0: never. */
val ProfileValues.goDirectAfterSec: Int get() = int(K.goDirectAfter)?.coerceAtLeast(0) ?: 0
/** Bluetooth internet is an extra line whenever it is connected (tools/engine-patches.sh 15). */
val ProfileValues.bluetooth: Boolean get() = string(K.bluetooth).lowercase() != "off"
val ProfileValues.bothSims: Boolean get() = bool(K.bothSims)
/** This phone bonds an iPhone's cellular too (tools/android/BorrowedLines.kt). */
val ProfileValues.borrowCellular: Boolean get() = bool(K.borrowCellular)
/** The team key to borrow with; empty: borrow nothing. */
val ProfileValues.borrowTeamKey: String get() = if (borrowCellular) teamKey.trim() else ""
val ProfileValues.borrowedLagLimitMs: Int get() = int(K.borrowedLagLimit)?.coerceAtLeast(0) ?: 0
val ProfileValues.keepScreenOn: Boolean get() = bool(K.keepScreenOn)
val ProfileValues.pauseOnCalls: Boolean get() = bool(K.pauseOnCalls)

/** Sharing is on and has a team key to share with. */
val ProfileValues.canShare: Boolean get() = bool(K.share) && teamKey.isNotBlank()

val ProfileValues.skipApps: List<String> get() = list(K.skipApps)

val ProfileValues.wifiLine: Boolean get() = string(K.wifi).lowercase() != "off"

val ProfileValues.cellularLine: Boolean get() = string(K.cellular).lowercase() != "off"
