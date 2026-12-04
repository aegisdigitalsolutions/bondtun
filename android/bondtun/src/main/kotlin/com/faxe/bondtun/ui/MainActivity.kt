@file:OptIn(ExperimentalMaterial3Api::class)

package com.faxe.bondtun.ui

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Home
import androidx.compose.material.icons.filled.MoreHoriz
import androidx.compose.material.icons.filled.Public
import androidx.compose.material.icons.filled.SignalCellularAlt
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
import com.faxe.bondtun.ShareService
import kotlinx.coroutines.flow.MutableStateFlow

/** Things that arrive from outside the screens (an mqvpn:// link opened from another app). */
object UiEvents {
    val pendingLink = MutableStateFlow<String?>(null)
}

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        takeLink(intent)
        ShareService.sync(this)
        setContent {
            BondtunTheme { Root() }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        takeLink(intent)
    }

    private fun takeLink(intent: Intent?) {
        val data = intent?.data ?: return
        if (data.scheme == "mqvpn") UiEvents.pendingLink.value = data.toString()
    }
}

private enum class Tab(val title: String, val icon: ImageVector) {
    HOME("Home", Icons.Filled.Home),
    LINES("Lines", Icons.Filled.SignalCellularAlt),
    RULES("Rules", Icons.Filled.Tune),
    LOCATION("Location", Icons.Filled.Public),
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
                    openLines = { tab = Tab.LINES },
                    openLocation = { tab = Tab.LOCATION },
                )
                Tab.LINES -> LinesScreen()
                Tab.RULES -> RulesScreen()
                Tab.LOCATION -> LocationsScreen()
                Tab.MORE -> MoreScreen()
            }
        }
    }
}
