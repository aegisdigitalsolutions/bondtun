// The links to other devices chosen by hand (the Links tab), kept on this phone
// and handed to borrowing (tools/android/BorrowedLines.kt), which applies a
// change within a second or two, without reconnecting. The main and backup line
// are the exception: they reconnect once (Tunnel.settingsKey). They belong to this
// phone, so they are not in the profile, which all devices share.
package com.faxe.bondtun

import android.content.Context
import com.mqvpn.sdk.core.borrow.Borrowing
import com.mqvpn.sdk.core.borrow.LinkPicks
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.updateAndGet

object Links {
    private const val PREFS = "links"
    private const val AUTO = "auto"
    private const val ON = "on"
    private const val OFF = "off"
    private const val MAIN = "main"
    private const val BACKUP = "backup"

    private lateinit var app: Context
    private val state = MutableStateFlow(LinkPicks())
    val picks: StateFlow<LinkPicks> = state.asStateFlow()

    fun init(context: Context) {
        app = context.applicationContext
        val prefs = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        state.value = LinkPicks(
            auto = prefs.getBoolean(AUTO, true),
            choices = prefs.getStringSet(ON, null).orEmpty().associateWith { true } +
                prefs.getStringSet(OFF, null).orEmpty().associateWith { false },
            main = prefs.getString(MAIN, null),
            backup = prefs.getString(BACKUP, null),
        )
        Borrowing.picks = state.value
    }

    fun change(how: (LinkPicks) -> LinkPicks) {
        val next = state.updateAndGet(how)
        Borrowing.picks = next
        app.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putBoolean(AUTO, next.auto)
            .putStringSet(ON, next.choices.filterValues { it }.keys)
            .putStringSet(OFF, next.choices.filterValues { !it }.keys)
            .putString(MAIN, next.main)
            .putString(BACKUP, next.backup)
            .apply()
    }
}
