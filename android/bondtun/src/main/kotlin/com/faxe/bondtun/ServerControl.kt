// The way into your server from inside Bondtun (More → Switches → Server
// buttons / Server terminal). SSH on the phone's own Wi-Fi or cellular, not
// through the tunnel, so it works when Bondtun is what's broken. The SSH part
// is Go, shared with the iPhone app (serverctl/).
//
// This phone's key is made here and never leaves it. It is kept encrypted by
// Android's Keystore, behind the fingerprint or the screen lock; the password
// is used once and not kept. Nothing here is in the profile (which is shared
// with your other devices) or in the event log.
package com.faxe.bondtun

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.util.Base64
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import serverctl.Client
import serverctl.Lines
import serverctl.Login
import serverctl.Serverctl
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

@Serializable
data class ServerRecord(
    val id: String = UUID.randomUUID().toString(),
    val name: String,
    val host: String,
    val port: Int = 22,
    val user: String = "root",
    /** The server's own key, approved the first time. */
    val hostKey: String = "",
    /** This phone's key has worked here. */
    val ready: Boolean = false,
)

@Serializable
data class ServerButton(val id: String, val title: String, val detail: String, val confirm: String = "")

@Serializable
data class ServerStatusRow(val title: String, val value: String, val state: String = "")

/** A server whose key has not been approved yet: shown, then asked. */
class Newcomer(val hostKey: String, val fingerprint: String, val password: String)

/** Everything here runs on the main thread; only the waiting is done elsewhere. */
object ServerControl {
    data class State(
        val buttonsOn: Boolean = false,
        val terminalOn: Boolean = false,
        val unlocked: Boolean = false,
        val servers: List<ServerRecord> = emptyList(),
        val selected: String? = null,
        val busy: String? = null,
        val problem: String? = null,
        val client: Client? = null,
        val rows: List<ServerStatusRow> = emptyList(),
        val newcomer: Newcomer? = null,
        /** The saved server key doesn't match: offers to forget it. */
        val changed: Boolean = false,
    ) {
        val current: ServerRecord? get() = servers.firstOrNull { it.id == selected } ?: servers.firstOrNull()
    }

    private const val PREFS = "bondtun.server"
    private const val STAY_UNLOCKED_MS = 120_000L

    private lateinit var app: Context
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val flow = MutableStateFlow(State())
    val state: StateFlow<State> = flow.asStateFlow()

    private var key = ""
    /** Goes up whenever a connection being made is no longer wanted. */
    private var turn = 0
    private var awaySince = 0L
    private var awayJob: Job? = null

    private val prefs get() = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
    private val records = ListSerializer(ServerRecord.serializer())

    val buttons: List<ServerButton> by lazy {
        ConfigStore.json.decodeFromString(ListSerializer(ServerButton.serializer()), Serverctl.actions())
    }

    fun init(context: Context) {
        app = context.applicationContext
        val saved = prefs.getString("servers", null)
            ?.let { runCatching { ConfigStore.json.decodeFromString(records, it) }.getOrNull() }
        flow.value = State(
            buttonsOn = prefs.getBoolean("buttons", false),
            terminalOn = prefs.getBoolean("terminal", false),
            servers = saved.orEmpty(),
            selected = prefs.getString("selected", null),
        )
    }

    fun setSwitches(buttons: Boolean = flow.value.buttonsOn, terminal: Boolean = flow.value.terminalOn) {
        prefs.edit().putBoolean("buttons", buttons).putBoolean("terminal", terminal).apply()
        flow.update { it.copy(buttonsOn = buttons, terminalOn = terminal) }
        if (!buttons && !terminal) lock()
    }

    private fun save(servers: List<ServerRecord>, selected: String? = flow.value.selected) {
        prefs.edit()
            .putString("servers", ConfigStore.json.encodeToString(records, servers))
            .putString("selected", selected)
            .apply()
        flow.update { it.copy(servers = servers, selected = selected) }
    }

    private fun change(id: String, edit: (ServerRecord) -> ServerRecord) =
        save(flow.value.servers.map { if (it.id == id) edit(it) else it })

    // MARK: servers

    fun add(r: ServerRecord) {
        save(flow.value.servers + r)
        select(r.id)
    }

    fun select(id: String) {
        disconnect()
        save(flow.value.servers, id)
        if (flow.value.unlocked && flow.value.current?.ready == true) connect()
    }

    /** Another address or account is another server: approved and set up again. */
    fun update(r: ServerRecord) {
        disconnect()
        change(r.id) { old ->
            val sameHost = old.host == r.host && old.port == r.port
            r.copy(
                hostKey = if (sameHost) old.hostKey else "",
                ready = sameHost && old.user == r.user && old.ready,
            )
        }
    }

    fun forget(id: String) {
        disconnect()
        val left = flow.value.servers.filter { it.id != id }
        save(left, left.firstOrNull()?.id)
    }

    fun forgetHostKey() {
        val r = flow.value.current ?: return
        flow.update { it.copy(changed = false, problem = null) }
        change(r.id) { it.copy(hostKey = "") }
    }

    // MARK: lock

    /** Right after the fingerprint or screen lock was accepted (ServerActivity). */
    fun unlocked() {
        scope.launch {
            val got = withContext(Dispatchers.IO) { runCatching { DeviceKey.load(app) } }
            val (pem, isNew) = got.getOrElse { e ->
                flow.update { it.copy(problem = "Android didn't hand over this phone's key: ${e.message}") }
                return@launch
            }
            key = pem
            // a new key is on no server yet (new phone, or the screen lock was removed)
            if (isNew) save(flow.value.servers.map { it.copy(ready = false) })
            flow.update { it.copy(unlocked = true, problem = null) }
            if (flow.value.current?.ready == true) connect()
        }
    }

    fun say(problem: String?) = flow.update { it.copy(problem = problem) }

    fun lock() {
        disconnect()
        key = ""
        flow.update { it.copy(unlocked = false, problem = null) }
    }

    /** Two minutes away from the server screens locks. */
    fun away() {
        awaySince = SystemClock.elapsedRealtime()
        awayJob?.cancel()
        awayJob = scope.launch {
            delay(STAY_UNLOCKED_MS)
            lock()
        }
    }

    fun back() {
        awayJob?.cancel()
        val since = awaySince
        awaySince = 0
        if (since != 0L && SystemClock.elapsedRealtime() - since >= STAY_UNLOCKED_MS) lock()
        val c = flow.value.client ?: return
        scope.launch {
            val alive = withContext(Dispatchers.IO) { c.alive() }
            if (!alive && flow.value.client === c) {
                disconnect()
                if (flow.value.current?.ready == true) connect()
            }
        }
    }

    // MARK: connection

    fun disconnect() {
        turn++
        val c = flow.value.client
        flow.update { it.copy(client = null, rows = emptyList(), busy = null, changed = false, newcomer = null) }
        if (c != null) scope.launch(Dispatchers.IO) { c.close() }
    }

    /**
     * With a password: signs in once with it, puts this phone's key on the
     * server, then connects with the key.
     */
    fun connect(password: String = "") {
        val r = flow.value.current ?: return
        if (!flow.value.unlocked || flow.value.busy != null) return
        disconnect()
        val mine = turn
        flow.update { it.copy(busy = "Connecting", problem = null) }
        val login = Login().apply {
            host = r.host
            port = r.port.toLong()
            user = r.user
            hostKey = r.hostKey
            if (password.isEmpty()) privateKey = key else this.password = password
        }
        val pub = if (password.isEmpty()) "" else publicKey
        scope.launch {
            val got = withContext(Dispatchers.IO) { runCatching { Serverctl.connect(login, PhoneLines(app)) } }
            val c = got.getOrNull()
            if (mine != turn) {
                if (c != null) withContext(Dispatchers.IO) { c.close() }
                return@launch
            }
            if (c == null) {
                flow.update { it.copy(busy = null) }
                explain(login, got.exceptionOrNull()?.message.orEmpty(), password, r)
                return@launch
            }
            if (password.isNotEmpty()) {
                flow.update { it.copy(busy = "Adding this phone's key") }
                val added = withContext(Dispatchers.IO) {
                    try {
                        runCatching { c.installKey(pub) }
                    } finally {
                        c.close()
                    }
                }
                if (mine != turn) return@launch
                flow.update { it.copy(busy = null, problem = added.exceptionOrNull()?.message) }
                if (added.isSuccess) connect()
                return@launch
            }
            flow.update { it.copy(busy = null, client = c) }
            change(r.id) { it.copy(ready = true) }
            refresh()
        }
    }

    private fun explain(login: Login, message: String, password: String, r: ServerRecord) {
        when (login.problem) {
            Serverctl.ProblemNewHost ->
                flow.update { it.copy(newcomer = Newcomer(login.seenHostKey, login.seenFingerprint, password)) }
            Serverctl.ProblemChangedHost -> flow.update {
                it.copy(
                    changed = true,
                    problem = "Stopped: this is not the server you approved before. Its key is now ${login.seenFingerprint}. " +
                        "If you just reinstalled or replaced the server, forget the old key and connect again. " +
                        "If not, don't: someone could be in between.",
                )
            }
            Serverctl.ProblemAuth -> if (password.isNotEmpty()) {
                say("The server didn't take that password for ${r.user}. Many servers only allow keys: use the command below instead.")
            } else {
                change(r.id) { it.copy(ready = false) }
                say("This phone's key isn't on the server for ${r.user} yet.")
            }
            Serverctl.ProblemUnreachable ->
                say("Couldn't reach ${r.host} on any line. Is the server on, and is SSH open on port ${r.port}?")
            else -> say(message)
        }
    }

    fun approve(n: Newcomer) {
        val r = flow.value.current ?: return
        flow.update { it.copy(newcomer = null) }
        change(r.id) { it.copy(hostKey = n.hostKey) }
        connect(n.password)
    }

    fun reject() = flow.update { it.copy(newcomer = null) }

    fun refresh() {
        val c = flow.value.client ?: return
        scope.launch {
            val got = withContext(Dispatchers.IO) {
                runCatching { ConfigStore.json.decodeFromString(ListSerializer(ServerStatusRow.serializer()), c.status()) }
            }
            if (flow.value.client !== c) return@launch
            got.onSuccess { rows -> flow.update { it.copy(rows = rows) } }
                .onFailure { e -> say(e.message) }
        }
    }

    /** Takes this phone's key off the server, then forgets the server here. */
    fun removeAccess() {
        val c = flow.value.client ?: return
        val r = flow.value.current ?: return
        val pub = publicKey
        flow.update { it.copy(busy = "Removing this phone's key") }
        scope.launch {
            val done = withContext(Dispatchers.IO) { runCatching { c.removeKey(pub) } }
            flow.update { it.copy(busy = null, problem = done.exceptionOrNull()?.message) }
            if (done.isSuccess) forget(r.id)
        }
    }

    // MARK: what the screens show

    private val publicKey: String
        get() = runCatching { Serverctl.publicKey(key, ProfileStore.values.deviceName) }.getOrDefault("")

    val installCommand: String get() = Serverctl.installCommand(publicKey)

    /** Which way the connection goes. */
    fun route(c: Client): String {
        val line = c.line().substringBefore(':')
        return if (line.isEmpty()) {
            "Connected the phone's normal way, which is through Bondtun while it is on: none of your lines got through " +
                "on its own. Restarting Bondtun can cut this screen off; the server still finishes the job."
        } else {
            "Connected over $line, outside Bondtun."
        }
    }
}

/** The phone's own lines for the Go side. A socket tied to one doesn't go into the tunnel. */
private class PhoneLines(ctx: Context) : Lines {
    private val lines: Map<String, Network>

    init {
        val cm = ctx.getSystemService(ConnectivityManager::class.java)
        val found = mutableListOf<Triple<Int, String, Network>>()
        @Suppress("DEPRECATION")
        for (n in cm?.allNetworks.orEmpty()) {
            val c = cm?.getNetworkCapabilities(n) ?: continue
            if (!c.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) ||
                !c.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
            ) continue
            val (rank, name) = when {
                c.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> 0 to "Wi-Fi"
                c.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> 1 to "the cable"
                c.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> 2 to "cellular"
                c.hasTransport(NetworkCapabilities.TRANSPORT_BLUETOOTH) -> 3 to "Bluetooth"
                else -> continue
            }
            found += Triple(rank, "$name:${n.networkHandle}", n)
        }
        lines = found.sortedBy { it.first }.associate { it.second to it.third }
    }

    override fun list(): String = lines.keys.joinToString(",")

    override fun resolve(line: String, host: String): String {
        val n = lines[line] ?: return ""
        return runCatching { n.getAllByName(host).mapNotNull { it.hostAddress }.joinToString(",") }.getOrDefault("")
    }

    override fun bind(fd: Long, line: String): Boolean {
        val n = lines[line] ?: return false
        return try {
            // fromFd duplicates the descriptor; binding the duplicate binds the socket
            ParcelFileDescriptor.fromFd(fd.toInt()).use { n.bindSocket(it.fileDescriptor) }
            true
        } catch (e: Exception) {
            false
        }
    }
}

/**
 * This phone's key, encrypted with a Keystore key that Android only lets the
 * app use for 30 seconds after the fingerprint or screen lock.
 */
private object DeviceKey {
    private const val ALIAS = "bondtun.server"
    private const val FILE = "bondtun.server.key"
    private const val VALUE = "key"

    /** The key, made the first time; true: it is new. */
    fun load(ctx: Context): Pair<String, Boolean> {
        val prefs = ctx.getSharedPreferences(FILE, Context.MODE_PRIVATE)
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val saved = prefs.getString(VALUE, null)
        val lock = store.getKey(ALIAS, null) as? SecretKey
        if (saved != null && lock != null) {
            try {
                val (iv, data) = saved.split(".").map { Base64.decode(it, Base64.NO_WRAP) }
                val c = Cipher.getInstance("AES/GCM/NoPadding")
                c.init(Cipher.DECRYPT_MODE, lock, GCMParameterSpec(128, iv))
                return String(c.doFinal(data), Charsets.UTF_8) to false
            } catch (e: KeyPermanentlyInvalidatedException) {
                // the screen lock was removed since: Android threw the key away
            }
        }
        val pem = Serverctl.newKey("")
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, newLock())
        val data = c.doFinal(pem.toByteArray(Charsets.UTF_8))
        prefs.edit()
            .putString(VALUE, Base64.encodeToString(c.iv, Base64.NO_WRAP) + "." + Base64.encodeToString(data, Base64.NO_WRAP))
            .commit()
        return pem to true
    }

    private fun newLock(): SecretKey {
        val spec = KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setUserAuthenticationRequired(true)
        if (Build.VERSION.SDK_INT >= 30) {
            spec.setUserAuthenticationParameters(
                30, KeyProperties.AUTH_BIOMETRIC_STRONG or KeyProperties.AUTH_DEVICE_CREDENTIAL,
            )
        } else {
            @Suppress("DEPRECATION")
            spec.setUserAuthenticationValidityDurationSeconds(30)
        }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
            .apply { init(spec.build()) }
            .generateKey()
    }
}
