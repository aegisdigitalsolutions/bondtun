// What became of one [BBR2] / [BBR] number (engine-patches.sh 13): whether
// this phone took it, and whether the server runs this phone's downloads on
// it ("ask the server to match"). Shown under the number in Profile; the same
// words as the iPhone (ios/Shared/CcStatus.swift).
package com.faxe.bondtun.profile

object CcStatus {
    enum class Tone { OK, WARN, BAD }

    /** What the tunnel reported at connect (TunnelInfo), for the screen. */
    data class Live(val sent: String?, val server: String?, val refusedHere: List<String>)

    @Volatile var live: Live? = null

    /** The engine names behind a profile key: pacing-gains is 8 numbers. */
    fun names(keyId: String): List<String> =
        if (keyId.endsWith(".pacing-gains")) {
            val algo = keyId.removeSuffix(".pacing-gains")
            (1..8).map { "$algo.pacing-gain-$it" }
        } else listOf(keyId)

    /** "used=N;refused=a.k:why,..." -> a.k to why */
    fun refused(answer: String): Map<String, String> {
        val i = answer.indexOf("refused=")
        if (i < 0) return emptyMap()
        return answer.substring(i + 8).split(',').mapNotNull { item ->
            val parts = item.split(':', limit = 2)
            parts[0].takeIf { it.isNotEmpty() }?.let { it to (parts.getOrNull(1) ?: "refused") }
        }.toMap()
    }

    /** "a.k=v;..." -> the names sent */
    fun sent(text: String): Set<String> = text.split(';').mapNotNull { it.split('=').firstOrNull()?.takeIf(String::isNotEmpty) }.toSet()

    /** One line for the key, or null when there is nothing to say (not set, or not connected). */
    fun line(keyId: String, live: Live?, askServer: Boolean): Pair<String, Tone>? {
        live ?: return null
        val ns = names(keyId)
        if (ns.any { it in live.refusedHere }) {
            return "Not possible on this phone (below the lowest it can run, or too big): using the protocol's own" to Tone.BAD
        }
        if (!askServer) {
            return "This phone's uploads use it. Downloads use the server's own (ask the server to match is off)" to Tone.OK
        }
        val sentNames = live.sent?.let(::sent) ?: return null
        if (ns.none { it in sentNames }) return null
        val answer = live.server?.takeIf { it.isNotEmpty() }
            ?: return "This phone uses it. The server didn't answer for downloads (update the server): it uses its own" to Tone.WARN
        val r = refused(answer)
        val why = ns.firstNotNullOfOrNull { r[it] ?: r["all"] }
        if (why != null) {
            val reason = when (why) {
                "unknown" -> "it doesn't know this number (update the server)"
                "not-allowed" -> "it doesn't take phones' numbers"
                else -> "not possible there"
            }
            return "Server refused it ($reason): downloads use the server's own" to Tone.BAD
        }
        return "In use: this phone's uploads, and the server for this phone's downloads" to Tone.OK
    }
}
