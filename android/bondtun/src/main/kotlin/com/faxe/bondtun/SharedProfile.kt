// One profile for everybody. Your server keeps it (tools/bondtun-agent.py,
// /v1/profile) and every hello's answer names its version. When you change
// this phone's profile, the change goes to the server at the next hello; when
// the server's version is one this phone hasn't taken, it fetches it and takes
// it, keeping its own parts: its [Lines] settings (which of its lines it uses,
// sharing, name, team key) and its skip list. Server links ([Location]) stay on
// each phone.
package com.faxe.bondtun

import com.faxe.bondtun.profile.ProfileCodec

object SharedProfile {
    enum class Step { PUSH, FETCH, NONE }

    /**
     * What a hello round does about the shared profile: [serverVersion] is
     * the hello's answer (empty: the server has none), [applied] the version
     * this phone last took or sent, [changedHere] whether this phone's
     * profile changed since. [otherServer]: this isn't the server that version
     * was with. After a switch to the backup server this phone's profile goes
     * along, instead of whatever old one that server still has (a copy of the
     * main server has one from the day it was copied).
     */
    fun step(serverVersion: String?, applied: String, changedHere: Boolean, otherServer: Boolean = false): Step = when {
        changedHere -> Step.PUSH
        otherServer -> if (serverVersion == null || serverVersion == applied) Step.NONE else Step.PUSH
        !serverVersion.isNullOrEmpty() && serverVersion != applied -> Step.FETCH
        else -> Step.NONE
    }

    private val setting = Regex("""^\s*#?\s*([A-Za-z0-9][A-Za-z0-9-]*)\s*=""")
    private val header = Regex("""^\s*\[([^\]]+)]\s*$""")

    /**
     * What this phone sends: its whole profile but its own parts, which are
     * left out entirely, notes about them included (a commented-out old team
     * key is still a team key), and its server links.
     */
    fun forServer(text: String): String {
        val own = ProfileCodec.deviceKeys.toSet()
        var section = ""
        val out = mutableListOf<String>()
        for (line in text.lines()) {
            val h = header.find(line)
            if (h != null) {
                section = h.groupValues[1].trim().lowercase()
                if (section != "location") out += line
                continue
            }
            if (section == "location") continue
            val key = setting.find(line)?.groupValues?.get(1)?.lowercase()
            if (key != null && "$section.$key" in own) continue
            out += line
        }
        return out.joinToString("\n")
    }

    /** The shared profile as this phone runs it: its own parts kept. */
    fun onThisPhone(shared: String, local: String): String = ProfileCodec.pasteKeepingLocal(shared, local)
}
