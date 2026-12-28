// Bondtun (tools/android-patches.sh 9, copied into the engine's SDK).
package com.mqvpn.sdk.core.borrow

import com.mqvpn.sdk.core.MqvpnTunnel
import com.mqvpn.sdk.runtime.ExecutorStoppedException
import com.mqvpn.sdk.runtime.MqvpnExecutor
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * Tells the engine which lines to fill first and which last
 * ([LinkPicks.priorities]): this phone's own and the borrowed ones, once a
 * second, so a change in the Links tab and a line that comes back both count
 * without reconnecting. The engine ignores a priority it already has, and tells
 * the server, for downloads (tools/engine-patches.sh 21).
 */
internal class LinePriority(private val executor: MqvpnExecutor, private val tunnel: MqvpnTunnel) {
    fun start(scope: CoroutineScope) {
        scope.launch(Dispatchers.IO) {
            while (isActive) {
                try {
                    executor.call {
                        val picks = Borrowing.picks
                        for (p in tunnel.getPaths()) tunnel.setPathPriority(p.handle, picks.priorityOf(p.iface))
                    }
                } catch (e: ExecutorStoppedException) {
                    return@launch
                }
                delay(1000)
            }
        }
    }
}
