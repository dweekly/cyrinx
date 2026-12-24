package com.dweekly.cyrinxhil

import java.util.Locale

/**
 * Whose turn it is in a scripted conversation on one open connection: `total` numbered texts,
 * alternating. The end with `first` sends number 1 once its opening is over; after that each end
 * sends the next number `thinkMs` after the previous text reached it. No clock of its own, so
 * tests can drive it.
 */
class HeldConversation(private val total: Int, private val first: Boolean, private val thinkMs: Long) {
    private var latest = 0 // the highest number sent or received here
    private var next = 0 // the number this end sends, 0 when it waits for the other
    private var dueMs = 0L

    init {
        require(total in 0..MAX_TEXTS) { "exchange must be 0 to $MAX_TEXTS" }
        require(thinkMs in 0..MAX_THINK_MS) { "think_ms must be 0 to $MAX_THINK_MS" }
    }

    /** Every text has been sent or received here. */
    val done: Boolean get() = latest >= total

    /** This end's opening message has its outcome and the other's has arrived. Repeats change nothing. */
    fun opened(nowMs: Long) {
        if (first && latest == 0 && next == 0) schedule(1, nowMs)
    }

    /** A text arrived. Anything but the number expected next is left alone. */
    fun received(text: String, nowMs: Long) {
        val n = PATTERN.matchEntire(text)?.groupValues?.get(1)?.toInt() ?: return
        if (n != latest + 1 || next != 0) return
        latest = n
        schedule(n + 1, nowMs)
    }

    /** The number to send now, once; 0 when nothing is due. */
    fun due(nowMs: Long): Int {
        if (next == 0 || nowMs < dueMs) return 0
        latest = next
        next = 0
        return latest
    }

    private fun schedule(n: Int, nowMs: Long) {
        if (n > total) return
        next = n
        dueMs = nowMs + thinkMs
    }

    companion object {
        const val MAX_TEXTS = 99
        const val MAX_THINK_MS = 60_000L
        private val PATTERN = Regex("x(\\d\\d) \\.+")

        /** Text number `n`: 40 bytes, as long as the opening texts of the cold-start trials. */
        fun text(n: Int): String = String.format(Locale.ROOT, "x%02d ", n).padEnd(40, '.')
    }
}
