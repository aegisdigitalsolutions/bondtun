// The S26 as the hub ([Lines] keep-screen-on). Android only keeps Wi-Fi fully
// awake for an app while that app is open on screen (the low-latency Wi-Fi
// lock, which ShareService holds); with the screen off, Wi-Fi naps between the
// router's beacons and the lines this phone lends stall and drop packets. So
// while Bondtun is on, its screen stays on by itself, with no timeout. Left
// untouched for a minute it dims right down, to spare the battery and the
// screen; a touch brings it back.
package com.faxe.bondtun

object HubScreen {
    /** The window's own brightness: follow the system. */
    const val NORMAL = -1f
    /** The lowest the window may set. */
    const val DIM = 0.01f
    const val DIM_AFTER_MS = 60_000L

    fun staysOn(setting: Boolean, bondtunOn: Boolean): Boolean = setting && bondtunOn

    fun brightness(staysOn: Boolean, untouchedMs: Long): Float =
        if (staysOn && untouchedMs >= DIM_AFTER_MS) DIM else NORMAL
}
