package com.dweekly.cyrinx.chat.app.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp

/** What the app does, what to expect and what to beware of, before any sound. See
 * [com.dweekly.cyrinx.chat.app.StartActivity]. */
@Composable
fun StartScreen(
    soundSupported: Boolean,
    microphoneDenied: Boolean,
    onSound: () -> Unit,
    onDemo: () -> Unit,
    onOpenSettings: () -> Unit,
) {
    // The buttons are always in sight, also when large text fills the screen.
    Scaffold(
        bottomBar = {
            Column(
                Modifier.navigationBarsPadding().padding(horizontal = 24.dp, vertical = 12.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Button(onClick = onSound, enabled = soundSupported, modifier = Modifier.fillMaxWidth()) {
                    Text("Chat by sound")
                }
                OutlinedButton(onClick = onDemo, modifier = Modifier.fillMaxWidth()) {
                    Text("Try a demo without sound")
                }
            }
        },
    ) { innerPadding ->
        Column(
            modifier = Modifier.padding(innerPadding).verticalScroll(rememberScrollState()).padding(24.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Text("Cyrinx Chat", style = MaterialTheme.typography.headlineMedium)
            Text(
                "Send messages, contact cards and small pictures to a device beside you, using only sound. " +
                    "No internet, no Bluetooth, no account.",
                style = MaterialTheme.typography.bodyLarge,
            )
            Text(
                "The other device needs Cyrinx Chat too: an Android phone with this same version, a Mac in " +
                    "live mode, or an iPhone, which nobody has tried yet. Both have to be chatting by sound at " +
                    "the same time.",
                style = MaterialTheme.typography.bodyMedium,
            )
            Text(
                "Turn the media volume up and keep the two close together. You will hear chirps. " +
                    "Connecting usually takes less than half a minute, but does not always work. Leaving the app ends " +
                    "the session after about ten seconds.",
                style = MaterialTheme.typography.bodyMedium,
            )
            Text(
                "Anyone in earshot can receive what you send, and nothing proves who sent what you receive. " +
                    "Don't send secrets.",
                style = MaterialTheme.typography.bodyMedium,
            )
            if (!soundSupported) {
                Text("Chat by sound needs Android 9 or newer.", style = MaterialTheme.typography.bodyMedium)
            }
            if (microphoneDenied) {
                Text(
                    "The app can't hear the other device without the microphone. If Android no longer asks, " +
                        "allow it in the app's settings.",
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.error,
                )
                TextButton(onClick = onOpenSettings) { Text("Open settings") }
            }
            Text(
                "This is an experiment. It has been tried on few devices.",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}
