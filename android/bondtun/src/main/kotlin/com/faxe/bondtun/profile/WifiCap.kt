// wifi = auto: is the Wi-Fi this phone is on a capped one (the AT&T box or
// hotspot)? Then it is a lane only: no line of its own, never lent.
package com.faxe.bondtun.profile

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

object WifiCap {
    /** What the phone last saw of its Wi-Fi: capped, and its router's address. */
    data class Look(val capped: Boolean = false, val gateway: String? = null)

    private val state = MutableStateFlow(Look())
    val look: StateFlow<Look> = state.asStateFlow()
    val capped: Boolean get() = state.value.capped

    /** AT&T gateways name the LAN attlocal.net; anything else counts by its router address. */
    fun matches(gateways: List<String>, domains: String?, list: List<String>): Boolean {
        if (domains?.split(' ', ',')?.any { it.trim().lowercase().removeSuffix(".") == "attlocal.net" } == true) return true
        val wanted = list.map { it.trim() }.filter { it.isNotEmpty() }.toSet()
        return gateways.any { it in wanted }
    }

    /** Records a look; true when it changed. */
    fun update(look: Look): Boolean {
        val changed = state.value != look
        state.value = look
        return changed
    }
}
