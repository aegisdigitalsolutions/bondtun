// What Bondtun and the engine did, newest last, so a problem on the phone can
// be read (More → Log) and copied out without a computer. Kept in memory only.
package com.faxe.bondtun

import android.util.Log
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

object EventLog {
    private const val MAX = 400
    private val lines = ArrayDeque<String>()
    private val state = MutableStateFlow<List<String>>(emptyList())
    val entries: StateFlow<List<String>> = state.asStateFlow()

    @Synchronized
    fun add(text: String) {
        Log.i("Bondtun", text)
        val time = SimpleDateFormat("HH:mm:ss", Locale.US).format(Date())
        lines.addLast("$time $text")
        while (lines.size > MAX) lines.removeFirst()
        state.value = lines.toList()
    }

    @Synchronized
    fun clear() {
        lines.clear()
        state.value = emptyList()
    }
}
