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

    /**
     * The whole call: AT&T-owned internet (owner, from the DNS check), or a
     * capped router / attlocal.net. Jeff's rule: such a Wi-Fi carries no bulk.
     */
    fun decide(owner: Boolean?, gateways: List<String>, domains: String?, list: List<String>): Boolean =
        owner == true || matches(gateways, domains, list)

    /** Records a look; true when it changed. */
    fun update(look: Look): Boolean {
        val changed = state.value != look
        state.value = look
        return changed
    }
}

/**
 * The two tiny DNS questions that tell whose internet a Wi-Fi is: this
 * network's public address (myip.opendns.com at OpenDNS), then its owner
 * (Team Cymru's origin.asn TXT record). AT&T-owned (the box or the hotspot)
 * is capped, whatever the router's address. Pure byte work, no sockets.
 */
object DnsWire {
    const val TYPE_A = 1
    const val TYPE_TXT = 16

    /** 7018 AT&T Services (box), 20057 AT&T Mobility (hotspot). */
    val cappedAsns = setOf(7018, 20057)

    fun query(id: Int, name: String, type: Int): ByteArray {
        val b = mutableListOf<Byte>()
        fun u8(v: Int) { b += v.toByte() }
        u8(id shr 8); u8(id); u8(1); u8(0); u8(0); u8(1); repeat(6) { u8(0) }
        for (label in name.split('.').filter { it.isNotEmpty() }) {
            val bytes = label.toByteArray().take(63)
            u8(bytes.size); b += bytes
        }
        u8(0); u8(type shr 8); u8(type); u8(0); u8(1)
        return b.toByteArray()
    }

    private fun u(m: ByteArray, i: Int) = m[i].toInt() and 0xFF

    private fun skipName(m: ByteArray, start: Int): Int? {
        var i = start
        while (i < m.size) {
            val len = u(m, i)
            if (len == 0) return i + 1
            if (len and 0xC0 == 0xC0) return if (i + 2 <= m.size) i + 2 else null
            i += 1 + len
        }
        return null
    }

    /** The answers' data of [type] in a reply to question [id]. */
    fun answers(m: ByteArray, id: Int, type: Int): List<ByteArray> {
        if (m.size < 12 || (u(m, 0) shl 8 or u(m, 1)) != (id and 0xFFFF) || u(m, 2) and 0x80 == 0 || u(m, 3) and 0x0F != 0) return emptyList()
        val qd = u(m, 4) shl 8 or u(m, 5)
        val an = u(m, 6) shl 8 or u(m, 7)
        var i = 12
        repeat(qd) {
            val n = skipName(m, i) ?: return emptyList()
            if (n + 4 > m.size) return emptyList()
            i = n + 4
        }
        val out = mutableListOf<ByteArray>()
        for (k in 0 until an) {
            val n = skipName(m, i) ?: break
            if (n + 10 > m.size) break
            val t = u(m, n) shl 8 or u(m, n + 1)
            val len = u(m, n + 8) shl 8 or u(m, n + 9)
            val start = n + 10
            if (start + len > m.size) break
            if (t == type) out += m.copyOfRange(start, start + len)
            i = start + len
        }
        return out
    }

    fun ipv4(rdata: ByteArray): String? =
        if (rdata.size == 4) rdata.joinToString(".") { (it.toInt() and 0xFF).toString() } else null

    fun txt(rdata: ByteArray): String {
        val s = StringBuilder()
        var i = 0
        while (i < rdata.size) {
            val len = rdata[i].toInt() and 0xFF
            val end = minOf(rdata.size, i + 1 + len)
            s.append(String(rdata, i + 1, end - i - 1))
            i = end
        }
        return s.toString()
    }

    /** "68.49.177.64.origin.asn.cymru.com" for 64.177.49.68. */
    fun asnName(ip: String): String? {
        val p = ip.split('.')
        if (p.size != 4 || p.any { it.toIntOrNull()?.let { n -> n in 0..255 } != true }) return null
        return p.reversed().joinToString(".") + ".origin.asn.cymru.com"
    }

    /** "7018 | 12.0.0.0/9 | US | arin | " -> 7018 (the first of several owners). */
    fun asn(txt: String): Int? = txt.split('|').firstOrNull()?.trim()?.split(' ')?.firstNotNullOfOrNull { it.toIntOrNull() }
}
