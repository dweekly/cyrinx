package com.dweekly.cyrinx.chat.app

import android.content.Context
import android.content.pm.ApplicationInfo
import android.net.Uri
import android.os.Build
import android.util.Log
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewmodel.CreationExtras
import com.dweekly.cyrinx.chat.app.live.LiveChatBench
import com.dweekly.cyrinx.chat.app.live.LiveChatTransportClient
import com.dweekly.cyrinx.chat.app.live.LiveLinkPort
import java.io.File

/**
 * Production [ViewModelProvider.Factory]: resolves [ChatLaunchConfig] from
 * [MainActivity]'s own launching `Intent` and constructs [ChatViewModel] with
 * every other constructor parameter left at its production default
 * (real-elapsed-time [com.dweekly.cyrinx.chat.VirtualTimeSource], a
 * ViewModel-owned [kotlinx.coroutines.CoroutineScope] -- see
 * [ChatViewModel]'s class doc comment for why those are constructor
 * parameters rather than baked in). Tests construct [ChatViewModel] directly,
 * never through this factory -- see ChatViewModelTest.
 *
 * Live mode (`chat.simulated false`) gets a live transport factory only after a trusted launch
 * (Apps/Chat/LIVE.md); its bench extras ([LiveChatBench]) write a result file in the app's files
 * directory and log one `chat live` line under [LOG_TAG].
 */
class ChatViewModelFactory(
    private val config: ChatLaunchConfig,
    private val context: Context? = null,
    private val liveBench: LiveChatBench? = null,
    /** A trusted launch (see MainActivity.live); without it live mode only shows why it is off. */
    private val liveTrusted: Boolean = false,
) : ViewModelProvider.Factory {
    override fun <T : ViewModel> create(modelClass: Class<T>, extras: CreationExtras): T {
        val app = context?.applicationContext
        val liveAllowed = app != null && liveTrusted
        @Suppress("UNCHECKED_CAST")
        return ChatViewModel(
            config,
            liveTransportFactory =
                if (liveAllowed && !config.simulated) {
                    { scope -> LiveChatTransportClient(LiveLinkPort.open(app), scope) }
                } else {
                    null
                },
            liveBench = if (liveAllowed) liveBench else null,
            liveResultWriter = { name, json -> app != null && writeResult(app, name, json) },
            liveLog = { line -> Log.i(LOG_TAG, line) },
            liveBenchPicture = { name ->
                val size = ChatPictureImages.Size.entries.firstOrNull { it.name.lowercase() == liveBench?.pictureSize }
                if (app != null && size != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    val file = Uri.fromFile(File(app.filesDir, name))
                    ChatPictureImages.encode(app.contentResolver, file, size)
                } else {
                    null
                }
            },
        ) as T
    }

    companion object {
        const val LOG_TAG = "CyrinxChat"

        fun isDebuggable(context: Context): Boolean =
            context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0

        /** Never overwrites: a result from an earlier run must not pass for this one. */
        private fun writeResult(context: Context, name: String, json: String): Boolean {
            val file = File(context.filesDir, name)
            if (file.canonicalFile.parentFile != context.filesDir.canonicalFile || file.exists()) {
                Log.w(LOG_TAG, "chat live result refused: $name")
                return false
            }
            return try {
                file.writeText(json)
                true
            } catch (e: java.io.IOException) {
                Log.w(LOG_TAG, "chat live result not written: $name")
                false
            }
        }
    }
}
