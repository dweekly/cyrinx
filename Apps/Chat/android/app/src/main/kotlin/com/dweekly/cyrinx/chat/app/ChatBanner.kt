package com.dweekly.cyrinx.chat.app

import com.dweekly.cyrinx.chat.ChatReasonStrings

/**
 * The design brief's pinned plain-language banner map (both platforms, EN only
 * for 3.0): "peerSilenceTimeout" -> "Peer stopped responding. Move the devices
 * closer and reconnect."; "userInitiated" -> "Disconnected."; "stopped" ->
 * "Session ended."; "peerLost" -> "Peer lost."; unknown reason -> the raw reason
 * string verbatim.
 *
 * The four known keys are [ChatReasonStrings]' own constants (already pinned,
 * byte-identical with Swift, by CONTRACT.md's own scenario-script reason
 * literals) rather than re-declared string literals here, so this map cannot
 * silently drift from the vocabulary CONTRACT.md's scenarios actually emit.
 */
object ChatBanner {
    /** Pinned degraded-connection banner text (design brief, verbatim). */
    const val DEGRADED_TEXT: String = "Link degraded — move devices closer"

    /** DECISION (not pinned by the brief): exact caption wording for
     * [ChatUiState.gapCaption] -- the brief pins that a small, non-banner
     * caption must exist and be sticky once any eventSeq gap is observed, not
     * this literal string. */
    const val GAP_CAPTION_TEXT: String = "Some events were dropped — state may be stale"

    /** The caption between the messages with one device and those with the next. */
    const val OTHER_DEVICE_CAPTION: String = "Another device connected"

    /** Before the person may write to it. */
    const val OTHER_DEVICE_TEXT: String =
        "Another device is connected now, or the same one after a restart. Do you want to write to it?"

    /**
     * Sequence amendment (CONTRACT.md section 4's "Model-trace cross-
     * reference" paragraph): orchestrator-pinned, EXACT text for a consumed
     * `messageGap` [com.dweekly.cyrinx.chat.ChatEvent]'s system caption --
     * "text exactly `Messages missing: sequences X-Y` (X=fromSequence,
     * Y=toSequence; single missing sequence renders X-X)." A single missing
     * sequence renders `X-X` for free ([fromSequence] == [toSequence] in that
     * case; no special-casing needed). Rendered via `.toULong()`, matching
     * chatkit's own `ChatTraceJson`/[com.dweekly.cyrinx.chat.ChatMessage
     * .toString] convention for `sequence`-typed fields (the exact u64 wire
     * bit pattern, never [Long]'s signed decimal form).
     */
    fun messageGapNoticeText(fromSequence: Long, toSequence: Long): String =
        "Messages missing: sequences ${fromSequence.toULong()}-${toSequence.toULong()}"

    /**
     * Maps a `ChatConnectionState.Disconnected.reason` (or, per
     * [ChatUiState.peerLostRecoveryReason], the reused literal
     * [ChatReasonStrings.PEER_LOST]) to its pinned plain-language string, or
     * the raw [reason] verbatim for anything outside the four pinned keys --
     * CONTRACT.md section 1.2's "the `reason` vocabulary ... is free-text, not
     * a closed enum ... not an exhaustive product vocabulary."
     */
    fun mapReason(reason: String): String =
        when (reason) {
            ChatReasonStrings.PEER_SILENCE_TIMEOUT -> "Peer stopped responding. Move the devices closer and reconnect."
            ChatReasonStrings.USER_INITIATED -> "Disconnected."
            ChatReasonStrings.STOPPED -> "Session ended."
            ChatReasonStrings.PEER_LOST -> "Peer lost."
            // The live link's reasons (Apps/Chat/LIVE.md).
            "timeout" -> "Connection timed out."
            "remoteClose" -> "The other device ended the chat."
            ChatReasonStrings.TRANSPORT_FAULT -> "Audio link failed."
            "microphoneDenied" -> "Microphone access denied."
            "audioUnavailable" -> "Audio unavailable."
            else -> reason
        }
}
