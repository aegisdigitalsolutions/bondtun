// A profile's text, line by line (the same rules as the iPhone's
// ios/App/Profile.swift): writing changes only the lines that changed, so
// notes, order and spacing survive edits made on the settings screen.
package com.faxe.bondtun.profile

class ProfileDocument(text: String) {
    val lines: MutableList<String> = text.replace("\r\n", "\n").split("\n").toMutableList()

    val text: String get() = lines.joinToString("\n")

    /** [name] as written, without brackets ("" before the first header); [header] = -1 for that part. */
    data class Section(val name: String, val header: Int, val bodyStart: Int, val bodyEnd: Int) {
        val body: IntRange get() = bodyStart until bodyEnd
    }

    fun sections(): List<Section> {
        val out = mutableListOf<Section>()
        var name = ""
        var header = -1
        lines.forEachIndexed { i, l ->
            val n = headerName(l)
            if (n != null) {
                out += Section(name, header, header + 1, i)
                name = n
                header = i
            }
        }
        out += Section(name, header, header + 1, lines.size)
        return out
    }

    private fun keyOf(l: String): String? = if (isComment(l)) null else keyValue(l)?.first

    private fun commentedKeyOf(l: String): String? = if (isComment(l)) keyValue(uncommented(l))?.first else null

    private fun findSection(section: String): Section? =
        sections().lastOrNull { it.header >= 0 && it.name.lowercase() == section.lowercase() }

    /** Where a new [section] goes: before the first section that comes after it in the usual order. */
    private fun insertionPoint(section: String): Int {
        val rank = ORDER.indexOf(section.lowercase()).let { if (it < 0) ORDER.size else it }
        for (s in sections()) {
            if (s.header < 0) continue
            val r = ORDER.indexOf(s.name.lowercase())
            if (r >= 0 && r > rank) return s.header
        }
        return lines.size
    }

    private fun addSection(section: String, body: List<String>) {
        val at = insertionPoint(section)
        val block = mutableListOf("[$section]")
        block += body
        block += ""
        if (at > 0 && trimmed(lines[at - 1]).isNotEmpty()) block.add(0, "")
        if (at == lines.size && lines.isNotEmpty() && trimmed(lines.last()).isEmpty()) block.removeAt(block.size - 1)
        lines.addAll(at, block)
    }

    /** Sets [key] in [section], or turns its line into a note when [value] is null. */
    fun set(section: String, key: String, value: String?) {
        val low = key.lowercase()
        val s = findSection(section)
        if (s == null) {
            if (value != null) addSection(section, listOf("$key = $value"))
            return
        }
        // the line that counts is the last one (later lines win when reading)
        val existing = s.body.reversed().firstOrNull { keyOf(lines[it]) == low }
        if (existing != null) {
            val indent = lines[existing].takeWhile { it == ' ' || it == '\t' }
            lines[existing] = if (value != null) "$indent$key = $value" else "$indent# ${trimmed(lines[existing])}"
            return
        }
        if (value == null) return
        val commented = s.body.firstOrNull { commentedKeyOf(lines[it]) == low }
        if (commented != null) {
            lines[commented] = "$key = $value"
            return
        }
        var at = s.header + 1
        for (i in s.body) if (trimmed(lines[i]).isNotEmpty()) at = i + 1
        lines.add(at, "$key = $value")
    }

    /** Replaces a section's lines with [body], keeping first the lines [keep] accepts. */
    fun replaceBody(section: String, body: List<String>, keep: (String) -> Boolean) {
        val s = findSection(section)
        if (s == null) {
            if (body.isNotEmpty()) addSection(section, body)
            return
        }
        val kept = s.body.map { lines[it] }.filter { trimmed(it).isNotEmpty() && keep(it) }
        val isLast = s.bodyEnd == lines.size
        val replacement = kept + body + (if (isLast) emptyList() else listOf(""))
        for (i in s.bodyEnd - 1 downTo s.bodyStart) lines.removeAt(i)
        lines.addAll(s.bodyStart, replacement)
    }

    companion object {
        private val ORDER = listOf("general", "engine", "lines", "bbr2", "bbr", "rule", "location")
        private val INLINE_NOTE = Regex("""\s+#\s.*$""")

        fun trimmed(l: String): String = l.trim()

        fun headerName(l: String): String? {
            val t = trimmed(l)
            if (!t.startsWith("[") || !t.endsWith("]") || t.length <= 2) return null
            return t.substring(1, t.length - 1).trim()
        }

        fun isComment(l: String): Boolean {
            val t = trimmed(l)
            return t.startsWith("#") || t.startsWith(";") || t.startsWith("//")
        }

        /** The text of a comment line without its marker. */
        fun uncommented(l: String): String {
            var t = trimmed(l)
            t = when {
                t.startsWith("//") -> t.substring(2)
                t.startsWith("#") || t.startsWith(";") -> t.substring(1)
                else -> t
            }
            return trimmed(t)
        }

        /** "key = value" (the value without a trailing " # note"); the key lowercased. */
        fun keyValue(l: String): Pair<String, String>? {
            val eq = l.indexOf('=')
            if (eq < 0) return null
            val key = trimmed(l.substring(0, eq))
            if (key.isEmpty() || key.contains(' ') || key.contains(',')) return null
            val value = INLINE_NOTE.replace(l.substring(eq + 1), "")
            return key.lowercase() to trimmed(value)
        }
    }
}
