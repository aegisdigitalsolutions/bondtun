@file:OptIn(ExperimentalMaterial3Api::class)

package com.faxe.bondtun.ui

import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.DeviceHub
import androidx.compose.material.icons.filled.Home
import androidx.compose.material.icons.filled.MoreHoriz
import androidx.compose.material.icons.filled.Public
import androidx.compose.material.icons.filled.Tune
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import com.faxe.bondtun.ConfigStore
import com.faxe.bondtun.HubScreen
import com.faxe.bondtun.ProfileStore
import com.faxe.bondtun.ShareService
import com.faxe.bondtun.keepScreenOn
import kotlinx.coroutines.flow.MutableStateFlow

/** Things that arrive from outside the screens (an mqvpn:// link opened from another app). */
object UiEvents {
    val pendingLink = MutableStateFlow<String?>(null)
}

class MainActivity : ComponentActivity() {
    // [Lines] keep-screen-on (HubScreen.kt): no screen timeout while Bondtun
    // is on and open, dimmed after a minute untouched
    private val handler = Handler(Looper.getMainLooper())
    private var keepOn = false
    private var lastTouch = SystemClock.elapsedRealtime()
    private val dimCheck = object : Runnable {
        override fun run() {
            applyBrightness()
            if (keepOn) handler.postDelayed(this, 5_000)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        takeLink(intent)
        ShareService.sync(this)
        setContent {
            BondtunTheme { Root() }
            val config by ConfigStore.config.collectAsState()
            val profile by ProfileStore.profile.collectAsState()
            val stay = HubScreen.staysOn(profile.values.keepScreenOn, config.on)
            LaunchedEffect(stay) { holdScreen(stay) }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        takeLink(intent)
    }

    override fun onUserInteraction() {
        super.onUserInteraction()
        lastTouch = SystemClock.elapsedRealtime()
        applyBrightness()
    }

    override fun onDestroy() {
        handler.removeCallbacks(dimCheck)
        super.onDestroy()
    }

    private fun holdScreen(on: Boolean) {
        keepOn = on
        if (on) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        lastTouch = SystemClock.elapsedRealtime()
        applyBrightness()
        handler.removeCallbacks(dimCheck)
        if (on) handler.postDelayed(dimCheck, 5_000)
    }

    private fun applyBrightness() {
        val b = HubScreen.brightness(keepOn, SystemClock.elapsedRealtime() - lastTouch)
        val attrs = window.attributes
        if (attrs.screenBrightness != b) {
            attrs.screenBrightness = b
            window.attributes = attrs
        }
    }

    private fun takeLink(intent: Intent?) {
        val data = intent?.data ?: return
        if (data.scheme == "mqvpn") UiEvents.pendingLink.value = data.toString()
    }
}

private enum class Tab(val title: String, val icon: ImageVector) {
    HOME("Home", Icons.Filled.Home),
    LINKS("Links", Icons.Filled.DeviceHub),
    LOCATION("Location", Icons.Filled.Public),
    PROFILE("Profile", Icons.Filled.Tune),
    MORE("More", Icons.Filled.MoreHoriz),
}

@Composable
private fun Root() {
    var tab by rememberSaveable { mutableStateOf(Tab.HOME) }
    val link by UiEvents.pendingLink.collectAsState()
    LaunchedEffect(link) {
        if (link != null) tab = Tab.LOCATION
    }
    Scaffold(
        containerColor = Ground,
        bottomBar = {
            NavigationBar(containerColor = PanelColor) {
                Tab.entries.forEach { t ->
                    NavigationBarItem(
                        selected = tab == t,
                        onClick = { tab = t },
                        icon = { Icon(t.icon, contentDescription = null) },
                        label = { Text(t.title) },
                    )
                }
            }
        },
    ) { padding ->
        Box(Modifier.padding(padding).fillMaxSize()) {
            when (tab) {
                Tab.HOME -> HomeScreen(
                    openProfile = { tab = Tab.PROFILE },
                    openLocation = { tab = Tab.LOCATION },
                )
                Tab.LINKS -> LinksScreen(openProfile = { tab = Tab.PROFILE })
                Tab.LOCATION -> LocationsScreen()
                Tab.PROFILE -> ProfileScreen()
                Tab.MORE -> MoreScreen()
            }
        }
    }
}
