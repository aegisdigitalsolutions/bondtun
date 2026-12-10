// A data line on each SIM (profile: [Lines] both-sims = true).
//
// Android keeps data on one SIM, the data SIM. The tunnel's network watcher
// (the SDK's NetworkMonitor) bonds every validated network it sees, so all it
// takes for a second SIM is asking Android for that SIM's internet: if the
// S26's modem can keep both SIMs' data up at once, the other SIM comes up as
// its own cellular network and the engine bonds it as one more line. If the
// modem can't, the request goes unanswered and is dropped after a while.
//
// Safety: if the data SIM changes while these requests are held (Android
// moved data to the other SIM instead of running both), they are let go for
// the rest of the connection, so Bondtun never makes data flip between SIMs.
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
    /** How long Android has to bring another SIM's data up before we stop asking. */
    private const val ANSWER_MS = 30_000
    private const val CHECK_MS = 5_000L

    private lateinit var app: Context
    private val holds = mutableListOf<ConnectivityManager.NetworkCallback>()
    private var watch: Job? = null
    /** Set when the data SIM changed under our requests: no more asking this connection. */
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

    @Synchronized
    private fun start(scope: CoroutineScope) {
        if (holds.isNotEmpty() || standDown || Build.VERSION.SDK_INT < 30) return
        val subs = app.getSystemService(SubscriptionManager::class.java) ?: return
        val active = try {
            subs.activeSubscriptionInfoList.orEmpty().map { it.subscriptionId }
        } catch (e: SecurityException) {
            EventLog.add("Both SIMs: Bondtun needs the Phone permission to see your SIMs (Settings → Apps → Bondtun → Permissions → Phone)")
            return
        }
        val dataSub = SubscriptionManager.getDefaultDataSubscriptionId()
        val others = otherSims(active, dataSub)
        if (others.isEmpty()) {
            EventLog.add("Both SIMs: ${active.size} SIM(s) active, data on SIM $dataSub: no other SIM to ask for")
            return
        }
        val cm = app.getSystemService(ConnectivityManager::class.java) ?: return
        for (sub in others) {
            val cb = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) =
                    EventLog.add("Both SIMs: SIM $sub's data is up as its own line")
                override fun onLost(network: Network) =
                    EventLog.add("Both SIMs: SIM $sub's data line went away")
                override fun onUnavailable() =
                    EventLog.add("Both SIMs: the S26 didn't bring SIM $sub's data up next to SIM $dataSub's (its modem may run one SIM's data at a time)")
            }
            val request = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_CELLULAR)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .setNetworkSpecifier(TelephonyNetworkSpecifier.Builder().setSubscriptionId(sub).build())
                .build()
            try {
                cm.requestNetwork(request, cb, ANSWER_MS)
                holds += cb
            } catch (e: Exception) {
                EventLog.add("Both SIMs: Android refused the request for SIM $sub: ${e.message}")
            }
        }
        if (holds.isEmpty()) return
        EventLog.add("Both SIMs: asking for SIM ${others.joinToString()}'s data next to SIM $dataSub's")
        watch = scope.launch {
            while (isActive) {
                delay(CHECK_MS)
                val now = SubscriptionManager.getDefaultDataSubscriptionId()
                if (now != dataSub) {
                    EventLog.add("Both SIMs: data moved from SIM $dataSub to SIM $now; letting go of the other-SIM request for this connection so data doesn't flip")
                    standDown = true
                    stop()
                    break
                }
            }
        }
    }

    @Synchronized
    private fun stop() {
        watch?.cancel()
        watch = null
        if (holds.isEmpty()) return
        val cm = app.getSystemService(ConnectivityManager::class.java)
        for (cb in holds) runCatching { cm?.unregisterNetworkCallback(cb) }
        holds.clear()
    }
}
