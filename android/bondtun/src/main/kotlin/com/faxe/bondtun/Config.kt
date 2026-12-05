// Bondtun for the S26: one switch. The phone bonds its own lines with one fixed
// set of engine settings and lends its lines to the iPhones and iPad, which
// pick their own modes. What's left to set is where to exit (Location), the
// team key and name for sharing, which lines to use, and apps that skip it.
package com.faxe.bondtun

import android.content.Context
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.updateAndGet
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.util.UUID

/** An exit server: your own (Miami) or a country your server reaches through another VPN. */
@Serializable
data class Exit(
    val id: String = UUID.randomUUID().toString(),
    val name: String,
    val flag: String = "🌐",
    val host: String,
    val port: Int = 10020,
    val key: String,
    val pin: String = "",
    /** Reached through your server and another VPN (link has relay=1). */
    val relayed: Boolean = false,
)

@Serializable
data class LinesConfig(
    val wifi: Boolean = true,
    val cellular: Boolean = true,
    /** Lend this phone's Wi-Fi as well as its cellular (only helps devices not on the same Wi-Fi). */
    val shareWifi: Boolean = false,
    val teamKey: String = "",
    val deviceName: String = "S26",
)

@Serializable
data class AppConfig(
    /** The one switch: bond this phone and share its lines. */
    val on: Boolean = false,
    val exits: List<Exit> = emptyList(),
    val activeExit: String? = null,
    /** Package names of apps that never use the tunnel (banking, payments, carrier apps). */
    val skipApps: List<String> = emptyList(),
    val lines: LinesConfig = LinesConfig(),
) {
    val currentExit: Exit?
        get() = exits.firstOrNull { it.id == activeExit } ?: exits.firstOrNull()

    val canShare: Boolean
        get() = lines.teamKey.isNotBlank()
}

object ConfigStore {
    private const val PREFS = "bondtun"
    // v2: the one-switch app. v1 (modes and rules) still loads: unknown keys are ignored.
    private const val KEY = "config.v2"
    private const val OLD_KEY = "config.v1"

    val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        coerceInputValues = true
    }

    private lateinit var app: Context
    private val state = MutableStateFlow(AppConfig())
    val config: StateFlow<AppConfig> = state.asStateFlow()

    fun init(context: Context) {
        app = context.applicationContext
        val prefs = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val saved = prefs.getString(KEY, null) ?: prefs.getString(OLD_KEY, null)
        state.value = saved
            ?.let { runCatching { json.decodeFromString(AppConfig.serializer(), it) }.getOrNull() }
            ?: fromBondtunShare()
    }

    fun update(change: (AppConfig) -> AppConfig) {
        val next = state.updateAndGet(change)
        app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putString(KEY, json.encodeToString(AppConfig.serializer(), next))
            .apply()
    }

    /** First start over Bondtun Share: keep its team key and name. */
    private fun fromBondtunShare(): AppConfig {
        val old = app.getSharedPreferences("relay", Context.MODE_PRIVATE)
        val team = old.getString("team", "").orEmpty().trim()
        val name = old.getString("name", "").orEmpty().trim()
        var lines = LinesConfig()
        if (team.isNotEmpty()) lines = lines.copy(teamKey = team)
        if (name.isNotEmpty() && name.length <= 12 && !name.startsWith("SM-")) lines = lines.copy(deviceName = name)
        return AppConfig(lines = lines)
    }
}
