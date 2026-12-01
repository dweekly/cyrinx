package com.dweekly.cyrinx.chat.app

import android.Manifest
import android.content.pm.PackageManager
import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.core.content.ContextCompat
import com.dweekly.cyrinx.chat.app.live.LiveChatBench
import com.dweekly.cyrinx.chat.app.ui.ChatScreen
import com.dweekly.cyrinx.chat.app.ui.ChatTheme

/**
 * Single-activity host, per the design brief's small-sample-app scope. Reads
 * `chat.scenario`/`chat.seed`/`chat.simulated` from this Activity's own
 * launching `Intent` extras (CONTRACT.md section 5: "Android: instrumentation
 * args / `Intent` extras with the identical keys, e.g. `am start -e
 * chat.scenario happyPair`").
 *
 * Live mode (`-e chat.simulated false`, debuggable builds only; Apps/Chat/LIVE.md) asks for the
 * microphone through the system permission dialog before any audio opens, keeps the screen on
 * while it runs, and ends the live session when the app leaves the foreground (not on rotation),
 * so no audio thread outlives the visible activity.
 */
class MainActivity : ComponentActivity() {
    private val launchConfig by lazy { ChatLaunchConfig.fromIntent(intent) }

    private val viewModel: ChatViewModel by viewModels {
        ChatViewModelFactory(
            launchConfig,
            this,
            LiveChatBench.fromExtras { key -> intent?.extras?.getString(key) },
        )
    }

    private val microphone =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            if (granted) {
                viewModel.startLive()
            } else {
                viewModel.liveUnavailable(ChatViewModel.MICROPHONE_DENIED_REASON)
            }
        }

    private val live: Boolean
        get() = !launchConfig.simulated && ChatViewModelFactory.isDebuggable(this)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent {
            ChatTheme {
                ChatScreen(viewModel = viewModel)
            }
        }
        if (live) {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            val granted =
                ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) ==
                    PackageManager.PERMISSION_GRANTED
            if (granted) {
                viewModel.startLive()
            } else if (savedInstanceState == null) {
                microphone.launch(Manifest.permission.RECORD_AUDIO)
            }
        }
    }

    override fun onStop() {
        super.onStop()
        if (live && !isChangingConfigurations) viewModel.onBackgrounded()
    }
}
