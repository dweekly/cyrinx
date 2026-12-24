package com.dweekly.cyrinx.chat.app

import com.dweekly.cyrinx.chat.ChatContact
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The twin of Swift's `ChatContactDraftTests`. */
class ChatContactDraftTest {
    @Test
    fun emptyFieldsAreLeftOutAndPastedLineBreaksBecomeSpaces() {
        assertNull(ChatContactDraft().contact)
        assertFalse(ChatContactDraft().isTooLong)
        assertEquals(
            ChatContact("Ada Lovelace", emails = listOf("ada@example.com")),
            ChatContactDraft(name = " Ada\nLovelace ", email = "ada@example.com", note = "  ").contact,
        )
    }

    @Test
    fun spacesOfEveryKindAreTrimmedAndAZeroWidthSpaceIsNotASpace() {
        assertEquals("Ada", ChatContactDraft(name = "\u00A0Ada\u3000").contact?.name)
        assertEquals("\u200B", ChatContactDraft(name = "\u200B").contact?.name)
        assertEquals("Ada\u00A0Lovelace", ChatContactDraft(name = "Ada\u00A0Lovelace").contact?.name)
    }

    @Test
    fun eachLineSaysWhatItIs() {
        val contact = ChatContact("Ada", phones = listOf("1"), organization = "2", note = "3")
        assertEquals(listOf("Organization" to "2", "Phone" to "1", "Note" to "3"), contact.labeledLines())
    }

    @Test
    fun aValueOverTheLimitIsReportedNotCut() {
        val draft = ChatContactDraft(name = "Ada", note = "é".repeat(128))
        assertNull(draft.contact)
        assertTrue(draft.isTooLong)
    }

    @Test
    fun aHiddenReorderingControlIsShownSoTheSavedCardMatchesTheOneOnScreen() {
        assertEquals(
            ChatContact("a\\u{202E}b", phones = listOf("1\\u{200B}2")),
            ChatContact("a\u202Eb", phones = listOf("1\u200B2")).visible(),
        )
    }
}
