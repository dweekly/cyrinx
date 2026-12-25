package com.dweekly.cyrinx.chat.app.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.ui.Alignment
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.BugReport
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.dweekly.cyrinx.chat.ChatConnectionState
import com.dweekly.cyrinx.chat.ChatTestTags
import com.dweekly.cyrinx.chat.app.ChatBanner
import com.dweekly.cyrinx.chat.app.ChatViewModel

/**
 * Top-level screen: peer browser -> connect -> one conversation (design
 * brief's product scope), plus the always-on chrome (unauthenticated notice,
 * connection banner, link-budget badge, diagnostics sheet). Observes
 * [ChatViewModel.uiState] with [collectAsStateWithLifecycle] -- the design
 * brief's "lifecycle-aware collection" requirement: collection automatically
 * pauses/resumes with this screen's own lifecycle rather than running while
 * backgrounded.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ChatScreen(viewModel: ChatViewModel, modifier: Modifier = Modifier, onLeave: () -> Unit = {}) {
    val uiState by viewModel.uiState.collectAsStateWithLifecycle()
    var composerText by rememberSaveable { mutableStateOf("") }
    var showDiagnostics by rememberSaveable { mutableStateOf(false) }

    val pictureActions =
        remember(viewModel) {
            PictureActions(viewModel::cancelPicture, viewModel::resumePicture, viewModel::sendPictureToCurrentPeer)
        }
    val isOpen = uiState.connection !is ChatConnectionState.Disconnected
    val canSend =
        !uiState.otherDeviceConnected &&
            (uiState.connection is ChatConnectionState.Connected || uiState.connection is ChatConnectionState.Degraded)

    // The screen stays on while a session by sound runs, and not on its "ended" screen.
    val view = LocalView.current
    val keepScreenOn = uiState.liveTransport && !uiState.liveEnded
    SideEffect { view.keepScreenOn = keepScreenOn }

    // As the arrow does: end the chat, and keep the messages on the screen until the next "back".
    BackHandler(enabled = uiState.leavingEndsChat) { viewModel.disconnect() }

    Scaffold(
        modifier = modifier,
        topBar = {
            TopAppBar(
                title = { Text("Cyrinx Chat") },
                navigationIcon = {
                    if (uiState.leavingEndsChat) {
                        IconButton(onClick = { viewModel.disconnect() }) {
                            Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "End this chat")
                        }
                    } else {
                        IconButton(onClick = onLeave) {
                            Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back to the start")
                        }
                    }
                },
                actions = {
                    IconButton(
                        onClick = { showDiagnostics = true },
                        modifier = Modifier.testTag(ChatTestTags.DIAGNOSTICS_BUTTON),
                    ) {
                        Icon(Icons.Filled.BugReport, contentDescription = "Diagnostics")
                    }
                },
            )
        },
    ) { innerPadding ->
        // Above the keyboard, so that the screen shrinks and is not pushed off at the top.
        Column(modifier = Modifier.padding(innerPadding).consumeWindowInsets(innerPadding).imePadding()) {
            UnauthenticatedNotice()

            uiState.banner?.let { banner -> ConnectionBanner(text = banner, isWarning = !uiState.endedByPerson) }
            if (uiState.eventSeqGapDetected) {
                uiState.gapCaption?.let { caption -> GapCaption(text = caption) }
            }
            uiState.transientError?.let { error ->
                ErrorBanner(text = error, onDismiss = { viewModel.dismissTransientError() })
            }

            Row(verticalAlignment = Alignment.CenterVertically) {
                // Live mode shows no badge until the transport reports a budget (the live link
                // reports none); the simulated scenarios always show it.
                if (!uiState.liveTransport || uiState.budgetObserved) {
                    LinkBudgetBadge(budget = uiState.budget, modifier = Modifier.padding(horizontal = 16.dp, vertical = 6.dp))
                }
                if (uiState.connection == ChatConnectionState.Connecting) {
                    CircularProgressIndicator(
                        modifier =
                            Modifier.padding(horizontal = 16.dp, vertical = 6.dp).size(16.dp)
                                .semantics { contentDescription = "Connecting" },
                        strokeWidth = 2.dp,
                    )
                }
                if (uiState.liveTransport && uiState.connection is ChatConnectionState.Connected) {
                    Text(
                        "Connected",
                        modifier = Modifier.padding(horizontal = 16.dp, vertical = 6.dp),
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }

            if (uiState.showsConversation) {
                MessageList(
                    messages = uiState.messages,
                    gapNotices = uiState.messageGapNotices,
                    pictures = uiState.pictureRows,
                    pictureActions = pictureActions,
                    modifier = Modifier.weight(1f),
                    onOpeningContacts = viewModel::onOpeningSystemScreen,
                )
                if (!isOpen) {
                    Text(
                        text = uiState.waitingText,
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(16.dp),
                    )
                }
                uiState.currentPeerIdHex?.takeIf { uiState.otherDeviceConnected }?.let { peer ->
                    Row(
                        modifier = Modifier.padding(horizontal = 16.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(ChatBanner.OTHER_DEVICE_TEXT, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
                        TextButton(onClick = { viewModel.writeTo(peer) }) { Text("Write to it") }
                    }
                }
                if (!uiState.liveEnded) {
                    Composer(
                        text = composerText,
                        onTextChange = { composerText = it },
                        enabled = canSend,
                        onSend = {
                            viewModel.sendMessage(composerText)
                            composerText = ""
                        },
                        onSendContact = viewModel::sendContact,
                        onOpeningPicker = viewModel::onOpeningSystemScreen,
                        pictureRecipient = { viewModel.pictureRecipient },
                        onSendPicture = viewModel::sendPicture,
                    )
                }
            } else {
                PeerBrowser(
                    peers = uiState.offeredPeers,
                    onConnect = { peerIdHex -> viewModel.connectToPeer(peerIdHex) },
                    modifier = Modifier.weight(1f),
                    waitingText = uiState.waitingText,
                )
            }
        }
    }

    if (showDiagnostics) {
        DiagnosticsSheet(onDismiss = { showDiagnostics = false })
    }
}
