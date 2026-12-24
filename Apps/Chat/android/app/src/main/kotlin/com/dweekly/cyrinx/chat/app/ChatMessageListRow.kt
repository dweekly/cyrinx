package com.dweekly.cyrinx.chat.app

import com.dweekly.cyrinx.chat.ChatMessage
import com.dweekly.cyrinx.chat.ChatPictureExchange

/** One row the message list can render, in display order: either a real
 * [ChatMessage] or a [ChatMessageGapNotice]'s system caption -- pin 3: "the
 * caption is a message-list row with the new accessibility tag," not a
 * banner -- or a picture. Built by [interleave]. */
internal sealed class ChatMessageListRow {
    data class MessageRow(val message: ChatMessage) : ChatMessageListRow()

    data class GapNoticeRow(val notice: ChatMessageGapNotice) : ChatMessageListRow()

    data class Picture(val row: ChatPictureExchange.Row) : ChatMessageListRow()
}

/** Puts [gapNotices] and [pictures] between [messages], each after as many messages as there were when
 * it appeared, and at one position in the order they appeared. */
internal fun interleave(
    messages: List<ChatMessage>,
    gapNotices: List<ChatMessageGapNotice>,
    pictures: List<ChatPictureExchange.Row>,
): List<ChatMessageListRow> {
    val noticesByPosition = gapNotices.groupBy { it.afterMessageCount }
    val picturesByPosition = pictures.groupBy { it.place.messages }
    val rows = mutableListOf<ChatMessageListRow>()
    var noticesShown = 0
    for (position in 0..messages.size) {
        if (position > 0) rows.add(ChatMessageListRow.MessageRow(messages[position - 1]))
        val notices = ArrayDeque(noticesByPosition[position].orEmpty())
        fun showNotice() {
            rows.add(ChatMessageListRow.GapNoticeRow(notices.removeFirst()))
            noticesShown += 1
        }
        for (picture in picturesByPosition[position].orEmpty()) {
            while (noticesShown < picture.place.gapNotices && notices.isNotEmpty()) showNotice()
            rows.add(ChatMessageListRow.Picture(picture))
        }
        while (notices.isNotEmpty()) showNotice()
    }
    return rows
}
