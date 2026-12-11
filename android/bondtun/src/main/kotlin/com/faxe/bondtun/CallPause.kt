// No lending during a call ([Lines] pause-on-calls). A borrowed line runs on
// this phone's own radio, the one a call rides on, so while this phone rings
// or is on a call (a regular call or an app call), ShareService stops lending:
// its lines are reported down and the devices borrowing them move off. Lending
// comes back RESUME_AFTER_MS after the call ends, so call waiting or a quick
// call-back doesn't flap it. The call is read from Android's audio mode, which
// covers both kinds of call and needs no permission.
package com.faxe.bondtun

object CallPause {
    const val RESUME_AFTER_MS = 5_000L

    // android.media.AudioManager: MODE_RINGTONE 1, MODE_IN_CALL 2,
    // MODE_IN_COMMUNICATION 3 (app calls), MODE_CALL_SCREENING 4,
    // MODE_CALL_REDIRECT 5, MODE_COMMUNICATION_REDIRECT 6
    private val CALL_MODES = 1..6

    fun inCall(audioMode: Int): Boolean = audioMode in CALL_MODES

    /** [endedAgoMs]: since the last call ended; null when none has ended lately. */
    fun paused(setting: Boolean, inCall: Boolean, endedAgoMs: Long?): Boolean =
        setting && (inCall || (endedAgoMs != null && endedAgoMs < RESUME_AFTER_MS))
}
