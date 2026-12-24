package com.dweekly.cyrinx.chat.app.ui

import android.graphics.Bitmap
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Image
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.dweekly.cyrinx.chat.ChatMessage
import com.dweekly.cyrinx.chat.ChatPicture
import com.dweekly.cyrinx.chat.ChatPictureExchange
import com.dweekly.cyrinx.chat.ChatPictureSender
import com.dweekly.cyrinx.chat.ChatTestTags
import com.dweekly.cyrinx.chat.app.ChatPictureImages
import com.dweekly.cyrinx.chat.app.statusText
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** What a person can do with a picture in the list. */
class PictureActions(
    val stop: (rowId: String) -> Unit = {},
    val resume: (rowId: String) -> Unit = {},
    val sendToCurrentPeer: (rowId: String) -> Unit = {},
)

/** One picture in the message list. A received one stays covered until it is tapped: the sender is
 * unauthenticated, and could be anyone in earshot. */
@Composable
internal fun PictureRow(row: ChatPictureExchange.Row, actions: PictureActions) {
    val isOutgoing = row.direction == ChatMessage.Direction.OUTGOING
    val sending = (row.state as? ChatPictureExchange.Row.State.Sending)?.state
    val isMoving = sending == ChatPictureSender.State.SENDING || row.state == ChatPictureExchange.Row.State.Receiving

    Box(
        modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp).testTag(ChatTestTags.PICTURE_ROW),
        contentAlignment = if (isOutgoing) Alignment.CenterEnd else Alignment.CenterStart,
    ) {
        Column(
            horizontalAlignment = if (isOutgoing) Alignment.End else Alignment.Start,
            modifier = Modifier.width(240.dp),
        ) {
            row.picture?.let { PictureView(it, row.id, isOutgoing) }
            if (isMoving) {
                LinearProgressIndicator(
                    progress = { row.length.toFloat() / row.totalLength },
                    modifier = Modifier.fillMaxWidth().padding(top = 6.dp),
                )
            }
            Text(
                text = row.statusText(),
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(top = 2.dp).testTag(ChatTestTags.PICTURE_STATUS),
            )
            if (sending != null && !sending.isFinal) {
                Row {
                    if (sending == ChatPictureSender.State.STALLED) {
                        TextButton(
                            onClick = { actions.resume(row.id) },
                            modifier = Modifier.testTag(ChatTestTags.PICTURE_CONTINUE_BUTTON),
                        ) { Text("Continue") }
                    } else if (sending == ChatPictureSender.State.OTHER_PEER) {
                        TextButton(
                            onClick = { actions.sendToCurrentPeer(row.id) },
                            modifier = Modifier.testTag(ChatTestTags.PICTURE_CONTINUE_BUTTON),
                        ) { Text("Send to this device") }
                    }
                    TextButton(
                        onClick = { actions.stop(row.id) },
                        modifier = Modifier.testTag(ChatTestTags.PICTURE_STOP_BUTTON),
                    ) { Text("Stop") }
                }
            }
        }
    }
}

@Composable
private fun PictureView(picture: ChatPicture, rowId: String, isOutgoing: Boolean) {
    var isShown by rememberSaveable(rowId) { mutableStateOf(isOutgoing) }
    val bitmap by produceState<Bitmap?>(null, rowId, isShown) {
        value = if (isShown) withContext(Dispatchers.Default) { ChatPictureImages.decode(picture) } else null
    }
    // A very long or very wide picture gets a frame it does not fill.
    val ratio = (picture.width.toFloat() / picture.height).coerceIn(0.5f, 2f)
    Box(
        modifier =
            Modifier
                .fillMaxWidth()
                .aspectRatio(ratio)
                .clip(RoundedCornerShape(12.dp))
                .background(MaterialTheme.colorScheme.surfaceVariant),
        contentAlignment = Alignment.Center,
    ) {
        val shown = bitmap
        if (!isShown) {
            TextButton(onClick = { isShown = true }) { Text("Show picture") }
        } else if (shown != null) {
            Image(
                bitmap = shown.asImageBitmap(),
                contentDescription = if (isOutgoing) "Picture you sent" else "Picture from peer",
                modifier = Modifier.fillMaxSize(),
            )
        }
    }
}

/** The composer's button: a size, then the system's own photo picker, which needs no permission. */
@Composable
internal fun PictureButton(
    enabled: Boolean,
    onOpeningPicker: () -> Unit,
    recipient: () -> String?,
    onSend: (recipient: String, prepare: () -> ChatPicture?) -> Unit,
) {
    // The system's image decoder came with Android 9, as did what live audio needs.
    if (Build.VERSION.SDK_INT < 28) return
    val resolver = LocalContext.current.applicationContext.contentResolver
    var showsSizes by rememberSaveable { mutableStateOf(false) }
    var size by rememberSaveable { mutableStateOf(ChatPictureImages.Size.SMALL) }
    // The device that was connected when the person began to choose.
    var chosenFor by rememberSaveable { mutableStateOf<String?>(null) }
    val picker =
        rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { uri ->
            val chosen = size
            val peer = chosenFor
            if (uri != null && peer != null) onSend(peer) { ChatPictureImages.encode(resolver, uri, chosen) }
        }
    Box {
        IconButton(
            onClick = { showsSizes = true },
            enabled = enabled,
            modifier = Modifier.testTag(ChatTestTags.PICTURE_BUTTON),
        ) {
            Icon(Icons.Filled.Image, contentDescription = "Send a picture")
        }
        DropdownMenu(expanded = showsSizes, onDismissRequest = { showsSizes = false }) {
            for ((choice, label) in listOf(
                ChatPictureImages.Size.SMALL to "Small picture",
                ChatPictureImages.Size.MEDIUM to "Medium picture, up to twice the sound",
                ChatPictureImages.Size.LARGE to "Large picture, up to 6 times the sound",
            )) {
                DropdownMenuItem(
                    text = { Text(label) },
                    onClick = {
                        size = choice
                        chosenFor = recipient()
                        showsSizes = false
                        onOpeningPicker()
                        picker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly))
                    },
                )
            }
        }
    }
}
