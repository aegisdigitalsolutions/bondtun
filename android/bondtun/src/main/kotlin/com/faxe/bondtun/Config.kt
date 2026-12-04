// Bondtun settings: everything the screens edit, saved on the phone and turned
// into the engine's configuration when connecting. Mirrors the iPhone app.
package com.faxe.bondtun

import android.content.Context
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.updateAndGet
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.util.UUID

// MARK: modes

@Serializable
enum class Mode(val title: String, val summary: String) {
    SPEED(
        "Speed",
        "Every line works at once. Each connection gets a lane, and big transfers spread across all of them.",
    ),
    CALLS(
        "Calls",
        "Lowest delay. Everything your calls send (SIP, Wi-Fi calling apps, WhatsApp, video chat) is copied " +
            "onto every line, so a line dropping out never drops the call.",
    ),
    MONEY(
        "Money",
        "One steady line at a time while the other waits as backup, so banks and payment apps see a stable " +
            "connection. Apps you set to skip the VPN use this phone's own connection.",
    ),
    SECURITY(
        "Security",
        "Everything goes through the exit server. Nothing skips it: the skip list and Go direct rules are ignored.",
    ),
}

// MARK: locations (exit servers)

@Serializable
data class Exit(
    val id: String = UUID.randomUUID().toString(),
    val name: String,
    val host: String,
    val port: Int = 10020,
    val key: String,
    val pin: String = "",
)

// MARK: rules

@Serializable
enum class RuleKind(val title: String, val tag: String, val placeholder: String, val help: String) {
    DOMAIN_SUFFIX(
        "Website + subdomains", "DOMAIN-SUFFIX", "chase.com",
        "Matches the site and its www. address. Looked up when you connect. For a whole app, " +
            "Apps that skip the VPN works better.",
    ),
    DOMAIN(
        "Exact website", "DOMAIN", "secure.chase.com",
        "Matches exactly this name. Looked up when you connect.",
    ),
    IP_RANGE(
        "IP address or range", "IP-CIDR", "17.0.0.0/8 or 1.2.3.4",
        "One address (1.2.3.4) or a whole range in CIDR form (17.0.0.0/8). IPv4 or IPv6.",
    ),
    PORT(
        "Port (calls)", "DST-PORT", "5060",
        "A UDP port to protect in Speed, Money and Security (SIP is usually 5060). Packets to it are " +
            "copied onto every line. Calls mode already copies all call traffic. Up to 15 ports.",
    ),
}

@Serializable
enum class RuleAction(val title: String, val help: String) {
    DIRECT(
        "Go direct",
        "Skips the exit server and uses this phone's normal connection.",
    ),
    CALL_BOOST(
        "Call boost",
        "Copies the packets onto every line.",
    ),
}

@Serializable
data class Rule(
    val id: String = UUID.randomUUID().toString(),
    val kind: RuleKind,
    val value: String,
    val action: RuleAction,
    val enabled: Boolean = true,
) {
    companion object {
        /** null = fine; otherwise what is wrong, in plain words. */
        fun problem(kind: RuleKind, value: String): String? {
            val v = value.trim()
            if (v.isEmpty()) return "Enter a value."
            return when (kind) {
                RuleKind.DOMAIN, RuleKind.DOMAIN_SUFFIX ->
                    if (v.contains('.') && v.none { it.isWhitespace() || it == '/' || it == ':' }) null
                    else "Enter a website name like chase.com (no https://)."
                RuleKind.IP_RANGE ->
                    if (Cidr.normalize(v) == null) "Enter an address like 1.2.3.4 or a range like 17.0.0.0/8." else null
                RuleKind.PORT -> {
                    val p = v.toIntOrNull()
                    if (p != null && p in 1..65535) null else "Enter a port number from 1 to 65535."
                }
            }
        }

        fun actionFor(kind: RuleKind): RuleAction =
            if (kind == RuleKind.PORT) RuleAction.CALL_BOOST else RuleAction.DIRECT
    }
}

/** Ready-made rule sets offered in the Rules screen. */
object RulePresets {
    val calls: List<Rule> = listOf("5060", "5061", "3478", "4500").map {
        Rule(kind = RuleKind.PORT, value = it, action = RuleAction.CALL_BOOST)
    }

    val banks: List<Rule> = listOf(
        "chase.com", "bankofamerica.com", "wellsfargo.com", "capitalone.com", "citi.com",
        "usbank.com", "navyfederal.org", "americanexpress.com", "discover.com", "paypal.com",
        "venmo.com", "cash.app", "squareup.com", "zellepay.com", "plaid.com",
    ).map { Rule(kind = RuleKind.DOMAIN_SUFFIX, value = it, action = RuleAction.DIRECT) }
}

// MARK: lines and engine options

@Serializable
data class LinesConfig(
    val wifi: Boolean = true,
    val cellular: Boolean = true,
    /** Lend this phone's lines to the iPhones and iPad. */
    val share: Boolean = false,
    val shareCellular: Boolean = true,
    val shareWifi: Boolean = false,
    val teamKey: String = "",
    val deviceName: String = "S26",
)

@Serializable
enum class PacketSize(val title: String, val detail: String, val mtu: Int) {
    STANDARD("Standard", "Full-size packets. Best unless something breaks.", 0),
    SAFE("Safe for double tunnels", "1350 bytes. Use when another VPN or a hotspot is in the path.", 1350),
    SMALL("Small", "1300 bytes. For networks that drop big packets.", 1300),
}

/** DNS server sets offered in More → DNS. */
enum class DnsPreset(val title: String, val servers: List<String>) {
    FASTEST("Fastest: Cloudflare + Google", listOf("1.1.1.1", "8.8.8.8", "1.0.0.1", "8.8.4.4")),
    FASTEST_BACKUPS(
        "Fastest, with extra backups (+ Quad9)",
        listOf("1.1.1.1", "8.8.8.8", "9.9.9.9", "1.0.0.1", "8.8.4.4", "149.112.112.112"),
    ),
    BLOCK_ADS("Block ads and trackers: AdGuard", listOf("94.140.14.14", "94.140.15.15")),
    BLOCK_MALWARE("Block malware: Cloudflare + Quad9", listOf("1.1.1.2", "9.9.9.9", "1.0.0.2", "149.112.112.112")),
    CONTROL_D("Control D (no filtering)", listOf("76.76.2.0", "76.76.10.0")),
}

@Serializable
data class EngineConfig(
    val dns: List<String> = DnsPreset.FASTEST.servers,
    /** Every DNS lookup goes out on every line at once; the fastest answer wins. */
    val dnsBoost: Boolean = true,
    val reorder: Boolean = true,
    val hybridTcp: Boolean = true,
    val packetSize: PacketSize = PacketSize.STANDARD,
    /** Private addresses (printers, casting, this phone's hotspot) stay outside the tunnel. */
    val lanBypass: Boolean = true,
)

// MARK: everything together

@Serializable
data class AppConfig(
    val mode: Mode = Mode.SPEED,
    val exits: List<Exit> = emptyList(),
    val activeExit: String? = null,
    /** Package names of apps that never use the tunnel. */
    val skipApps: List<String> = emptyList(),
    val rules: List<Rule> = RulePresets.calls,
    val lines: LinesConfig = LinesConfig(),
    val engine: EngineConfig = EngineConfig(),
    /** Addresses of the Go direct websites, looked up at the last connect. */
    val resolvedDirect: List<String> = emptyList(),
) {
    val currentExit: Exit?
        get() = exits.firstOrNull { it.id == activeExit } ?: exits.firstOrNull()

    /** Up to 15 call-boost ports (the engine takes 16; one is kept for DNS). */
    fun callPorts(): List<Int> = rules.asSequence()
        .filter { it.enabled && it.kind == RuleKind.PORT && it.action == RuleAction.CALL_BOOST }
        .mapNotNull { it.value.trim().toIntOrNull() }
        .filter { it in 1..65535 }
        .distinct()
        .take(15)
        .toList()

    fun directCidrs(): List<String> = rules
        .filter { it.enabled && it.kind == RuleKind.IP_RANGE && it.action == RuleAction.DIRECT }
        .mapNotNull { Cidr.normalize(it.value) }

    /** Go direct websites: (name, whether its www. address counts too). */
    fun directDomains(): List<Pair<String, Boolean>> = rules
        .filter {
            it.enabled && it.action == RuleAction.DIRECT &&
                (it.kind == RuleKind.DOMAIN || it.kind == RuleKind.DOMAIN_SUFFIX)
        }
        .map {
            val name = it.value.trim().lowercase().removePrefix("https://").removePrefix("http://").trimEnd('/')
            name to (it.kind == RuleKind.DOMAIN_SUFFIX)
        }
}

// MARK: storage

object ConfigStore {
    private const val PREFS = "bondtun"
    private const val KEY = "config.v1"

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
        val saved = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY, null)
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
        if (team.isNotEmpty()) lines = lines.copy(teamKey = team, share = true)
        if (name.isNotEmpty() && name.length <= 12 && !name.startsWith("SM-")) lines = lines.copy(deviceName = name)
        return AppConfig(lines = lines)
    }
}
