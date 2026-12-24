package com.dweekly.cyrinx.chat.app

import android.Manifest
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.dweekly.cyrinx.chat.ChatLaunchArgs
import com.dweekly.cyrinx.chat.app.ui.ChatTheme
import com.dweekly.cyrinx.chat.app.ui.StartScreen

/**
 * The first screen a person sees: chat by sound, or a demonstration without sound.
 *
 * Nothing listens or plays until the person taps "Chat by sound" and allows the microphone. That
 * tap starts [MainActivity] through the alias `.SoundChat`, which is not exported, so another app
 * cannot start a sound session for the person. A build without the microphone permission (release,
 * for now) has only the demonstration and goes straight to it.
 */
class StartActivity : ComponentActivity() {
    private var microphoneDenied by mutableStateOf(false)

    private val microphone =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            microphoneDenied = !granted
            if (granted) startSound()
        }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (!buildHasSound(this)) {
            startActivity(Intent(this, MainActivity::class.java))
            finish()
            return
        }
        enableEdgeToEdge()
        setContent {
            ChatTheme {
                StartScreen(
                    soundSupported = Build.VERSION.SDK_INT >= MIN_SOUND_SDK,
                    microphoneDenied = microphoneDenied,
                    onSound = {
                        if (hasMicrophone()) startSound() else microphone.launch(Manifest.permission.RECORD_AUDIO)
                    },
                    onDemo = { startActivity(Intent(this, MainActivity::class.java)) },
                    onOpenSettings = {
                        startActivity(
                            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null)),
                        )
                    },
                )
            }
        }
    }

    override fun onStart() {
        super.onStart()
        // The person may have allowed it in the settings meanwhile.
        if (hasMicrophone()) microphoneDenied = false
    }

    private fun hasMicrophone() =
        checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    private fun startSound() {
        startActivity(
            Intent().setComponent(ComponentName(this, SOUND_CHAT)).putExtra(ChatLaunchArgs.SIMULATED, "false"),
        )
    }

    companion object {
        /** The alias of [MainActivity] that only this app can start. */
        const val SOUND_CHAT = "com.dweekly.cyrinx.chat.app.SoundChat"

        /** cyrinx-audio needs Android 9 to describe the microphone it records from. */
        const val MIN_SOUND_SDK = 28

        /** Whether this build asks for the microphone at all. */
        fun buildHasSound(context: Context): Boolean =
            context.packageManager.getPackageInfo(context.packageName, PackageManager.GET_PERMISSIONS)
                .requestedPermissions?.contains(Manifest.permission.RECORD_AUDIO) == true
    }
}
