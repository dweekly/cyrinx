package com.dweekly.cyrinx.chat.app.live

import com.dweekly.cyrinx.chat.app.ChatDisplayText
import org.junit.Assert.assertEquals
import org.junit.Test
import java.io.File

class LinkCodesTest {
    /** The `#define NAME <n>u` values of the C header the adapter mirrors. */
    private val header: Map<String, Int> by lazy {
        val text = File("../../../Sources/CCyrinx/include/cyrinx/cyrinx_link.h").readText()
        Regex("#define (CYRINX_LINK_\\w+)[\\s\\\\]+(\\d+)u").findAll(text).associate { it.groupValues[1] to it.groupValues[2].toInt() }
    }

    @Test
    fun mirroredCodesEqualTheHeader() {
        val mirrored = mapOf(
            "CYRINX_LINK_EVENT_LIFECYCLE" to LinkCodes.EVENT_LIFECYCLE,
            "CYRINX_LINK_EVENT_PEER_FOUND" to LinkCodes.EVENT_PEER_FOUND,
            "CYRINX_LINK_EVENT_PEER_LOST" to LinkCodes.EVENT_PEER_LOST,
            "CYRINX_LINK_EVENT_CONNECTION" to LinkCodes.EVENT_CONNECTION,
            "CYRINX_LINK_EVENT_TRANSFER" to LinkCodes.EVENT_TRANSFER,
            "CYRINX_LINK_EVENT_COMMAND_REJECTED" to LinkCodes.EVENT_COMMAND_REJECTED,
            "CYRINX_LINK_EVENT_EVENTS_LOST" to LinkCodes.EVENT_EVENTS_LOST,
            "CYRINX_LINK_CONNECTION_ESTABLISHING" to LinkCodes.CONNECTION_ESTABLISHING,
            "CYRINX_LINK_CONNECTION_ACTIVE" to LinkCodes.CONNECTION_ACTIVE,
            "CYRINX_LINK_CONNECTION_CLOSED" to LinkCodes.CONNECTION_CLOSED,
            "CYRINX_LINK_CONNECTION_FAILED" to LinkCodes.CONNECTION_FAILED,
            "CYRINX_LINK_DIRECTION_OUTBOUND" to LinkCodes.DIRECTION_OUTBOUND,
            "CYRINX_LINK_DIRECTION_INBOUND" to LinkCodes.DIRECTION_INBOUND,
            "CYRINX_LINK_TRANSFER_ACCEPTED" to LinkCodes.TRANSFER_ACCEPTED,
            "CYRINX_LINK_TRANSFER_RENDERING" to LinkCodes.TRANSFER_RENDERING,
            "CYRINX_LINK_TRANSFER_TERMINAL" to LinkCodes.TRANSFER_TERMINAL,
            "CYRINX_LINK_OUTCOME_BEST_EFFORT_COMPLETE" to LinkCodes.OUTCOME_BEST_EFFORT_COMPLETE,
            "CYRINX_LINK_OUTCOME_RECEIVED" to LinkCodes.OUTCOME_RECEIVED,
            "CYRINX_LINK_OUTCOME_PARTIAL" to LinkCodes.OUTCOME_PARTIAL,
            "CYRINX_LINK_OUTCOME_FAILED" to LinkCodes.OUTCOME_FAILED,
            "CYRINX_LINK_OUTCOME_CANCELLED" to LinkCodes.OUTCOME_CANCELLED,
        )
        for ((name, value) in mirrored) assertEquals(name, header[name], value)
        assertEquals(header["CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED"], LinkCodes.OUTCOME_RECEIPT_CONFIRMED)
        assertEquals("timeout", LinkCodes.reasonName(header.getValue("CYRINX_LINK_REASON_TIMEOUT")))
        assertEquals("queueFull", LinkCodes.reasonName(header.getValue("CYRINX_LINK_REASON_QUEUE_FULL")))
        assertEquals("renderFailed", LinkCodes.reasonName(header.getValue("CYRINX_LINK_REASON_RENDER_FAILED")))
    }

    @Test
    fun displayTextMakesControlsVisible() {
        val plain = "hello\n\tworld — привет 你好 مرحبا 👋 **not bold**"
        assertEquals(plain, ChatDisplayText.visible(plain))
        assertEquals("\\u{001B}[2J", ChatDisplayText.visible("\u001B[2J"))
        assertEquals("a\\u{000D}b\\u{007F}", ChatDisplayText.visible("a\rb\u007F"))
        assertEquals("\\u{009B}31m", ChatDisplayText.visible("\u009B31m"))
        assertEquals("x\\u{202E}gnp.exe", ChatDisplayText.visible("x‮gnp.exe"))
    }
}
