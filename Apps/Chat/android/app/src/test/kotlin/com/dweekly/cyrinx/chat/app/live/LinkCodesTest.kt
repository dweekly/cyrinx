package com.dweekly.cyrinx.chat.app.live

import com.dweekly.cyrinx.chat.app.ChatDisplayText
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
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
            "CYRINX_LINK_REASON_NOT_CONNECTED" to LinkCodes.REASON_NOT_CONNECTED,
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
            "CYRINX_LINK_OUTCOME_UNCONFIRMED" to LinkCodes.OUTCOME_UNCONFIRMED,
        )
        for ((name, value) in mirrored) assertEquals(name, header[name], value)
        assertEquals("unconfirmed", LinkCodes.outcomeName(LinkCodes.OUTCOME_UNCONFIRMED))
        assertEquals(header["CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED"], LinkCodes.OUTCOME_RECEIPT_CONFIRMED)
        assertEquals("timeout", LinkCodes.reasonName(header.getValue("CYRINX_LINK_REASON_TIMEOUT")))
        assertEquals("queueFull", LinkCodes.reasonName(header.getValue("CYRINX_LINK_REASON_QUEUE_FULL")))
        assertEquals("renderFailed", LinkCodes.reasonName(header.getValue("CYRINX_LINK_REASON_RENDER_FAILED")))
    }

    /** The fixture the Swift ChatDisplayTextTests also reads, so the two cannot drift. */
    @Test
    fun displayTextMatchesTheSharedFixture() {
        fun utf8(hex: String) = String(ByteArray(hex.length / 2) { hex.substring(it * 2, it * 2 + 2).toInt(16).toByte() }, Charsets.UTF_8)
        val lines = File("../fixtures/display-text.jsonl").readLines().filter { it.isNotBlank() }
        assertTrue(lines.size >= 39)
        for (line in lines) {
            fun field(name: String) = Regex("\"$name\": \"([^\"]*)\"").find(line)!!.groupValues[1]
            assertEquals(field("name"), utf8(field("expected_utf8_hex")), ChatDisplayText.visible(utf8(field("input_utf8_hex"))))
        }
    }

    @Test
    fun embeddedEmojiTableEqualsTheFixture() {
        val pinned = File("../fixtures/emoji-ranges.txt").readLines().filter { it.isNotBlank() }
            .flatMap { line -> line.split(" ").map { it.toInt(16) } }
        assertTrue(pinned.size > 200)
        assertEquals(pinned, ChatDisplayText.EMOJI_RANGES.toList())
    }

    /** Kotlin strings can hold a lone surrogate (Swift strings cannot, so it is not in the fixture). */
    @Test
    fun aLoneSurrogateIsEscaped() {
        assertEquals("a\\u{D800}b", ChatDisplayText.visible("a\uD800b"))
    }
}
