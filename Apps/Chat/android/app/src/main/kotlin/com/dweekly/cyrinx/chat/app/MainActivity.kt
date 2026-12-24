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
 * Live mode (`-e chat.simulated false`; Apps/Chat/LIVE.md) starts when the person chooses it in
 * [StartActivity], or from the adb shell in debuggable builds. It asks for the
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
            if (liveFromShell) LiveChatBench.fromExtras { key -> intent?.extras?.getString(key) } else null,
            liveTrusted = live,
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

    /** Live mode starts only from a trusted launch: the person's own tap in [StartActivity], whose
     * alias other apps cannot start, or the adb shell ([liveFromShell]). */
    private val live: Boolean by lazy {
        !launchConfig.simulated && (intent?.component?.className == StartActivity.SOUND_CHAT || liveFromShell)
    }

    /** The bench run, too, needs a launch from the shell: a debuggable build AND the
     * shell-only property `debug.cyrinx.chat.live` set to 1 (`adb shell setprop`) AND a launch
     * through the shell-only `.LiveLaunch` alias. The exported launcher cannot be driven into
     * recording or sending by another app's intent. Read once, so teardown never depends on a
     * property changed later. */
    private val liveFromShell: Boolean by lazy {
        !launchConfig.simulated && ChatViewModelFactory.isDebuggable(this) && fromLiveLaunch(intent) &&
            trustedLiveLaunch()
    }

    /** The debug-only alias `.LiveLaunch` (debug manifest) is protected by the DUMP permission,
     * which the adb shell holds and ordinary apps cannot: only it may start live mode. */
    private fun fromLiveLaunch(intent: android.content.Intent?) =
        intent?.component?.className == "com.dweekly.cyrinx.chat.app.LiveLaunch"

    private fun trustedLiveLaunch(): Boolean =
        try {
            val process = ProcessBuilder("getprop", "debug.cyrinx.chat.live").start()
            process.inputStream.bufferedReader().readText().trim() == "1"
        } catch (e: java.io.IOException) {
            false
        }

    /** singleTask: a later launch with chat arguments replaces this session with a fresh one. */
    override fun onNewIntent(intent: android.content.Intent) {
        super.onNewIntent(intent)
        val keys = intent.extras?.keySet().orEmpty()
        if (fromLiveLaunch(intent) && keys.any { it.startsWith("chat.") }) {
            finish()
            startActivity(intent)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Android ended the process and brings the screen back: the session is gone, and a new one
        // needs the person's tap. A rotation keeps its session, held in the non-configuration instance.
        if (live && !liveFromShell && savedInstanceState != null && lastNonConfigurationInstance == null) {
            finish()
            return
        }
        enableEdgeToEdge()
        setContent {
            ChatTheme {
                ChatScreen(viewModel = viewModel, onLeave = ::finish)
            }
        }
        if (liveFromShell) {
            // A trusted live launch shows over the lock screen and wakes the display, as the HIL
            // app does: behind the keyguard the activity stops at once and its session would end
            // (the first bench run with diagnostics showed exactly that).
            if (android.os.Build.VERSION.SDK_INT >= 27) {
                setShowWhenLocked(true)
                setTurnScreenOn(true)
            } else {
                @Suppress("DEPRECATION")
                window.addFlags(
                    WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON,
                )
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

    override fun onStart() {
        super.onStart()
        if (live) viewModel.onForegrounded()
    }

    override fun onStop() {
        super.onStop()
        if (live && !isChangingConfigurations) viewModel.onBackgrounded()
    }
}
