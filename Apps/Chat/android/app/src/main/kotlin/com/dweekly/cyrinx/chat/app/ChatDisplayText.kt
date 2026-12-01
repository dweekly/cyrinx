package com.dweekly.cyrinx.chat.app

/**
 * Peer-supplied text prepared for display (the twin of the Swift `ChatDisplayText`). A message
 * body arrives unauthenticated; Compose shows it as plain text, and this makes every character
 * that could hide or reorder what is shown visible: C0 controls other than line feed and tab,
 * DEL, C1 controls (U+0080 to U+009F), and the bidirectional marks, embeddings, overrides and
 * isolates (U+061C, U+200E, U+200F, U+202A to U+202E, U+2066 to U+2069). Each becomes `\u{XXXX}`.
 */
object ChatDisplayText {
    fun visible(text: String): String {
        val out = StringBuilder(text.length)
        var i = 0
        while (i < text.length) {
            val cp = text.codePointAt(i)
            i += Character.charCount(cp)
            val control = (cp < 0x20 && cp != 0x0A && cp != 0x09) || cp == 0x7F || cp in 0x80..0x9F
            val bidi = cp == 0x061C || cp == 0x200E || cp == 0x200F || cp in 0x202A..0x202E || cp in 0x2066..0x2069
            if (control || bidi) {
                out.append("\\u{").append(String.format(java.util.Locale.ROOT, "%04X", cp)).append('}')
            } else {
                out.appendCodePoint(cp)
            }
        }
        return out.toString()
    }
}
