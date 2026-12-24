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
 * The chat screen, by sound or as a demonstration; [StartActivity] is the screen before it. Reads
 * `chat.scenario`/`chat.seed`/`chat.simulated` from this Activity's own
 * launching `Intent` extras (CONTRACT.md section 5: "Android: instrumentation
 * args / `Intent` extras with the identical keys, e.g. `am start -e
 * chat.scenario happyPair`").
 *
 * Live mode (`-e chat.simulated false`; Apps/Chat/LIVE.md) starts when the person chooses it in
 * [StartActivity], or from the adb shell in debuggable builds. The microphone permission comes
 * before any audio opens, and the screen stays on while the session runs. The session survives a
 * rotation and a short time in the background ([ChatViewModel.BACKGROUND_GRACE_MS], or
 * [ChatViewModel.SYSTEM_SCREEN_GRACE_MS] after opening a system screen), then ends. Ending lets
 * the last sound play out, so the audio closes a moment later.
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
        !launchConfig.simulated && (intent?.component?.className == LaunchChoice.SOUND_CHAT || liveFromShell)
    }

    /** The bench run, too, needs a launch from the shell: a debuggable build AND the
     * shell-only property `debug.cyrinx.chat.live` set to 1 (`adb shell setprop`) AND a launch
     * through the shell-only `.LiveLaunch` alias. The exported launcher cannot be driven into
     * recording or sending by another app's intent. Only starting depends on this: a rotation reads
     * the property again, so teardown asks the view model instead ([ChatViewModel.isLive]). */
    private val liveFromShell: Boolean by lazy {
        !launchConfig.simulated && ChatViewModelFactory.isDebuggable(this) && fromLiveLaunch(intent) &&
            trustedLiveLaunch()
    }

    /** The debug-only alias `.LiveLaunch` (debug manifest) is protected by the DUMP permission,
     * which the adb shell holds and ordinary apps cannot: only it may start a bench run. */
    private fun fromLiveLaunch(intent: android.content.Intent?) =
        intent?.component?.className == LaunchChoice.LIVE_LAUNCH

    private fun trustedLiveLaunch(): Boolean =
        try {
            val process = ProcessBuilder("getprop", "debug.cyrinx.chat.live").start()
            process.inputStream.bufferedReader().readText().trim() == "1"
        } catch (e: java.io.IOException) {
            false
        }

    /** singleTask: a later start arrives here, and may replace this session with a fresh activity and
     * view model. See [LaunchChoice.replacesSession]. */
    override fun onNewIntent(intent: android.content.Intent) {
        super.onNewIntent(intent)
        val hasChatArguments = intent.extras?.keySet().orEmpty().any { it.startsWith("chat.") }
        val ended = viewModel.uiState.value.liveEnded
        if (LaunchChoice.replacesSession(intent.component?.className, hasChatArguments, viewModel.isLive, ended)) {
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
        if (viewModel.isLive) viewModel.onForegrounded()
    }

    override fun onStop() {
        super.onStop()
        if (viewModel.isLive && !isChangingConfigurations) viewModel.onBackgrounded()
    }
}
