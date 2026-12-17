// Profile [Lines] both-sims = true: a data line on each SIM. It can't be done
// by an app, so this only says so in the log.
//
// Android hands an ordinary app internet on the data SIM only. Its
// PhoneSwitcher (frameworks/opt/telephony, data/PhoneSwitcher.java,
// phoneIdForRequest) drops any unrestricted INTERNET request aimed at the other
// SIM: "we assume multi-SIM devices will only support one Internet PDN
// connection". Only restricted requests get through, and those need
// CONNECTIVITY_USE_RESTRICTED_NETWORKS, a system-only permission. Until
// Dec 2026 this file asked for the other SIM's data anyway; Android never
// answered, so the S26 never had a second SIM line.
package com.faxe.bondtun

import android.content.Context
import com.mqvpn.sdk.core.model.MqvpnState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

object SimLines {
    fun init(context: Context, scope: CoroutineScope) {
        scope.launch {
            var said = false
            Tunnel.state.collect { s ->
                if (s is MqvpnState.Connected && ProfileStore.values.bothSims && !said) {
                    said = true
                    EventLog.add("Both SIMs: Android gives apps internet on the data SIM only, so the other SIM can't be a second line. Put it in a hotspot and join its Wi-Fi instead.")
                }
            }
        }
    }
}
