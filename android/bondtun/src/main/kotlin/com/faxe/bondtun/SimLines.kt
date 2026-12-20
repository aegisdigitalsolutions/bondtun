// Profile [Lines] both-sims = true: a data line on each SIM (experimental).
//
// Android hands an ordinary app internet on the data SIM only. Its
// PhoneSwitcher (frameworks/opt/telephony, data/PhoneSwitcher.java,
// phoneIdForRequest) drops every UNRESTRICTED internet request aimed at the
// other SIM. A RESTRICTED one (no NET_CAPABILITY_NOT_RESTRICTED) is let
// through, and DataNetworkController even lets it past "mobile data off" for
// that SIM (DataAllowedReason.RESTRICTED_REQUEST). Asking for a restricted
// network, and using its sockets, needs CONNECTIVITY_USE_RESTRICTED_NETWORKS,
// which no ordinary app gets, OR the app's uid listed in the global setting
// uids_allowed_on_restricted_networks (ConnectivityService
// hasConnectivityRestrictedNetworksPermission, PermissionMonitor
// isUidAllowedOnRestrictedNetworks). The shell user can write that setting,
// so one paste in Shizuku (SETUP.md, "Both SIMs") opens the door for good.
//
// With the door open this asks for the other SIM's restricted internet. The
// engine's network watcher is told to bond restricted cellular networks too
// (tools/android-patches.sh section 8), so the other SIM comes up as one more
// line. What stays out of any app's hands: the modem. A phone that runs one
// SIM's data at a time (DSDS, PhoneSwitcher mMaxDataAttachModemCount=1)
// either never answers, or moves data off the data SIM. Safety: if the data
// SIM's own line goes away or the data SIM changes while this is held, the
// request is let go for the rest of the connection, so Bondtun never leaves
// the phone with less than it had.
package com.faxe.bondtun

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.TelephonyNetworkSpecifier
import android.os.Build
import android.telephony.SubscriptionManager
import com.mqvpn.sdk.core.model.MqvpnState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

object SimLines {
    /** After this long without the other SIM's line, the log says so (the request stays). */
    private const val ANSWER_MS = 45_000L
    private const val CHECK_MS = 3_000L
    /** The data SIM's own line may blink while the other comes up; this long gone is a loss. */
    private const val MAIN_GONE_MS = 9_000L

    private lateinit var app: Context
    private val holds = mutableListOf<ConnectivityManager.NetworkCallback>()
    private var mainWatch: ConnectivityManager.NetworkCallback? = null
    private val mainLines = mutableSetOf<Network>()
    private val otherUp = mutableSetOf<Network>()
    private var watch: Job? = null
    /** Set when the other SIM cost the data SIM its line: no more asking this connection. */
    private var standDown = false

    fun init(context: Context, scope: CoroutineScope) {
        app = context.applicationContext
        scope.launch {
            Tunnel.state.collect { s ->
                when (s) {
                    is MqvpnState.Connected -> if (ProfileStore.values.bothSims) start(scope)
                    is MqvpnState.Connecting, is MqvpnState.Reconnecting -> {}
                    else -> { stop(); standDown = false }
                }
            }
        }
    }

    /** The one paste for Shizuku that opens the door (same as SETUP.md, "Both SIMs"). */
    const val SHIZUKU_PASTE =
        "U=\$(cmd package list packages -U com.faxe.bondrelay | sed 's/.*uid://'); " +
        "pm grant com.faxe.bondrelay android.permission.READ_PHONE_STATE; " +
        "C=\$(settings get global uids_allowed_on_restricted_networks); " +
        "case \";\$C;\" in *\";\$U;\"*) ;; \";null;\"|\";;\") settings put global uids_allowed_on_restricted_networks \$U ;; " +
        "*) settings put global uids_allowed_on_restricted_networks \"\$C;\$U\" ;; esac; " +
        "settings get global uids_allowed_on_restricted_networks; " +
        "dumpsys telephony.registry | grep -o -i 'maxActiveData[a-z]*=[0-9]*' | head -1"

    @Synchronized
    private fun start(scope: CoroutineScope) {
        if (holds.isNotEmpty() || standDown || Build.VERSION.SDK_INT < 30) return
        val subs = app.getSystemService(SubscriptionManager::class.java) ?: return
        val active = try {
            subs.activeSubscriptionInfoList.orEmpty().map { it.subscriptionId }
        } catch (e: SecurityException) {
            EventLog.add("Both SIMs: no Phone permission yet, so Bondtun can't see your SIMs. Run this once in Shizuku: $SHIZUKU_PASTE")
            return
        }
        val dataSub = SubscriptionManager.getDefaultDataSubscriptionId()
        val others = otherSims(active, dataSub)
        if (others.isEmpty()) {
            EventLog.add("Both SIMs: ${active.size} SIM(s) active, data on SIM $dataSub: no other SIM to ask for")
            return
        }
        val cm = app.getSystemService(ConnectivityManager::class.java) ?: return
        watchMain(cm)
        for (sub in others) {
            val cb = object : ConnectivityManager.NetworkCallback() {
                private var said = false
                override fun onAvailable(network: Network) {
                    synchronized(this@SimLines) { otherUp += network }
                    EventLog.add("Both SIMs: SIM $sub's data is up next to SIM $dataSub's")
                }
                override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                    if (!said && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) {
                        said = true
                        EventLog.add("Both SIMs: SIM $sub's line reaches the internet; the tunnel bonds it as one more line")
                    }
                }
                override fun onLost(network: Network) {
                    synchronized(this@SimLines) { otherUp -= network }
                    EventLog.add("Both SIMs: SIM $sub's data line went away")
                }
            }
            val request = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_CELLULAR)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                // restricted: the only kind PhoneSwitcher serves on the non-data SIM
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED)
                .setNetworkSpecifier(TelephonyNetworkSpecifier.Builder().setSubscriptionId(sub).build())
                .build()
            try {
                // no timeout: the request stays for the whole connection, so a
                // line that comes up late is still taken, and the phone's
                // telephony dump shows what is holding it back
                cm.requestNetwork(request, cb)
                holds += cb
            } catch (e: SecurityException) {
                EventLog.add("Both SIMs: Android won't let Bondtun ask for SIM $sub's data yet. Run this once in Shizuku, then reconnect: $SHIZUKU_PASTE")
            } catch (e: Exception) {
                EventLog.add("Both SIMs: Android refused the request for SIM $sub: ${e.message}")
            }
        }
        if (holds.isEmpty()) { stopMain(cm); return }
        EventLog.add("Both SIMs: asking for SIM ${others.joinToString()}'s data next to SIM $dataSub's (experimental)")
        watch = scope.launch {
            var mainGoneSince = 0L
            val askedAt = System.currentTimeMillis()
            var saidSlow = false
            while (isActive) {
                delay(CHECK_MS)
                val now = SubscriptionManager.getDefaultDataSubscriptionId()
                if (now != dataSub) {
                    giveUp("data moved from SIM $dataSub to SIM $now")
                    break
                }
                val (mainUp, otherOn) = synchronized(this@SimLines) { mainLines.isNotEmpty() to otherUp.isNotEmpty() }
                if (!saidSlow && !otherOn && System.currentTimeMillis() - askedAt >= ANSWER_MS) {
                    saidSlow = true
                    EventLog.add("Both SIMs: Android took the request, but SIM ${others.joinToString()}'s data isn't up after ${ANSWER_MS / 1000} s. Still asking; the reason is in the phone's telephony dump (SETUP.md, \"Both SIMs\", the dump line)")
                }
                if (mainUp || !otherOn) { mainGoneSince = 0L; continue }
                if (mainGoneSince == 0L) mainGoneSince = System.currentTimeMillis()
                if (System.currentTimeMillis() - mainGoneSince >= MAIN_GONE_MS) {
                    giveUp("SIM $dataSub lost its data line while SIM ${others.joinToString()}'s was up (the modem runs one SIM's data at a time)")
                    break
                }
            }
        }
    }

    private fun giveUp(why: String) {
        EventLog.add("Both SIMs: $why; letting go of the other SIM for this connection so you keep your data SIM")
        standDown = true
        stop()
    }

    /** Listens for the data SIM's own (unrestricted) cellular line. */
    private fun watchMain(cm: ConnectivityManager) {
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) { synchronized(this@SimLines) { mainLines += network } }
            override fun onLost(network: Network) { synchronized(this@SimLines) { mainLines -= network } }
        }
        runCatching {
            cm.registerNetworkCallback(
                NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_CELLULAR)
                    .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                    .build(), // NOT_RESTRICTED by default: the data SIM's line only
                cb,
            )
            mainWatch = cb
        }
    }

    private fun stopMain(cm: ConnectivityManager?) {
        mainWatch?.let { cb -> runCatching { cm?.unregisterNetworkCallback(cb) } }
        mainWatch = null
        mainLines.clear()
    }

    @Synchronized
    private fun stop() {
        watch?.cancel()
        watch = null
        val cm = app.getSystemService(ConnectivityManager::class.java)
        stopMain(cm)
        otherUp.clear()
        if (holds.isEmpty()) return
        for (cb in holds) runCatching { cm?.unregisterNetworkCallback(cb) }
        holds.clear()
    }
}
