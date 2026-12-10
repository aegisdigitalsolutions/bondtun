package com.faxe.bondtun

/** Where a check's tap takes you (MoreScreen). */
enum class Fix { NONE, BATTERY, APP_SETTINGS, DATA_SAVER, VPN_SETTINGS }

data class Check(val title: String, val detail: String, val ok: Boolean, val fix: Fix = Fix.NONE)

/**
 * The S26's "staying connected" checklist (More): what Android and Samsung
 * do to a VPN in the background, read through public APIs. Samsung's own
 * Never sleeping apps list isn't readable; the panel's footer points to it.
 */
object Reliability {
    // ConnectivityManager.getRestrictBackgroundStatus()
    const val DATA_SAVER_OFF = 1
    const val DATA_SAVER_ALLOWED = 2
    const val DATA_SAVER_ON = 3

    fun checks(
        unrestricted: Boolean,
        backgroundRestricted: Boolean,
        dataSaver: Int,
        /** VpnService.isAlwaysOn as of the last connect; null: not connected since the app started. */
        alwaysOn: Boolean?,
        lockdown: Boolean?,
        goDirectAfterSec: Int,
    ): List<Check> = buildList {
        add(
            if (unrestricted) Check("Battery: unrestricted", "Bondtun can run in the background.", true)
            else Check("Battery: restricted", "Tap to let Bondtun run in the background.", false, Fix.BATTERY),
        )
        if (backgroundRestricted) {
            add(Check("Background use: restricted", "Android stops Bondtun in the background. Tap, then Battery → Unrestricted.", false, Fix.APP_SETTINGS))
        }
        add(
            when (dataSaver) {
                DATA_SAVER_ON -> Check("Data saver: on", "It cuts background data. Tap to let Bondtun use data with it on.", false, Fix.DATA_SAVER)
                DATA_SAVER_ALLOWED -> Check("Data saver: on, Bondtun allowed", "Bondtun's data isn't cut.", true)
                else -> Check("Data saver: off", "Nothing cut.", true)
            },
        )
        add(
            when (alwaysOn) {
                true -> Check("Always-on VPN: on", "Android restarts Bondtun after a crash, an update or a restart.", true)
                false -> Check("Always-on VPN: off", "Tap, then the gear next to Bondtun → Always-on VPN, so Android restarts it after a crash or restart.", false, Fix.VPN_SETTINGS)
                null -> Check("Always-on VPN: connect once to check", "Android only tells Bondtun while it's connected.", true, Fix.VPN_SETTINGS)
            },
        )
        if (lockdown == true && goDirectAfterSec > 0) {
            add(Check("go-direct-after can't work", "Block connections without VPN is on, so nothing can go direct while the server is down. Turn one of them off.", false, Fix.VPN_SETTINGS))
        }
    }
}

/** What the VPN service learned at the last connect (VpnService.isAlwaysOn / isLockdownEnabled). */
object VpnFlags {
    @Volatile var alwaysOn: Boolean? = null
    @Volatile var lockdown: Boolean? = null
}
