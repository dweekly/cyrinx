package com.dweekly.cyrinx.chat.app

/**
 * Peer-supplied text prepared for display, accessibility descriptions and logs (the twin of the
 * Swift `ChatDisplayText`; both are pinned by `Apps/Chat/fixtures/display-text.jsonl`). Compose
 * shows it as plain text, and this replaces every code point that could hide, reorder or spoof
 * what is shown with a visible `\u{XXXX}`: general category format (Cf), line separator,
 * paragraph separator, control (except line feed and tab), private use, surrogate (a lone half)
 * or unassigned, and the tag block U+E0000 to U+E007F. A zero-width joiner stays only between two
 * emoji (skipping U+FE0F before it), and U+FE0F only after an emoji or a keycap base (0-9, #, *).
 * "Emoji" is the fixed range list in [isEmoji], not a platform property, so both platforms agree.
 */
object ChatDisplayText {
    fun visible(text: String): String {
        val cps = text.codePoints().toArray()
        val out = StringBuilder(text.length)
        for (i in cps.indices) {
            val cp = cps[i]
            val escape =
                when (cp) {
                    0x200D -> {
                        var j = i - 1
                        while (j >= 0 && cps[j] == 0xFE0F) j -= 1
                        !(j >= 0 && isEmoji(cps[j]) && i + 1 < cps.size && isEmoji(cps[i + 1]))
                    }
                    0xFE0F -> !(i > 0 && (isEmoji(cps[i - 1]) || isKeycapBase(cps[i - 1])))
                    else -> escapedByCategory(cp)
                }
            if (escape) {
                out.append("\\u{").append(String.format(java.util.Locale.ROOT, "%04X", cp)).append('}')
            } else {
                out.appendCodePoint(cp)
            }
        }
        return out.toString()
    }

    private fun escapedByCategory(cp: Int): Boolean {
        if (cp in 0xE0000..0xE007F) return true
        return when (Character.getType(cp).toByte()) {
            Character.FORMAT, Character.LINE_SEPARATOR, Character.PARAGRAPH_SEPARATOR, Character.PRIVATE_USE,
            Character.SURROGATE, Character.UNASSIGNED,
            -> true
            Character.CONTROL -> cp != 0x0A && cp != 0x09
            else -> false
        }
    }

    private fun isKeycapBase(cp: Int) = cp in 0x30..0x39 || cp == 0x23 || cp == 0x2A

    /** Pictographic ranges plus the few older symbols that take VS16. */
    private fun isEmoji(cp: Int) =
        cp in 0x1F000..0x1FAFF || cp in 0x2600..0x27BF || cp in 0x2300..0x23FF || cp in 0x2B00..0x2BFF ||
            cp in 0x2194..0x21AA ||
            cp in intArrayOf(0x00A9, 0x00AE, 0x203C, 0x2049, 0x2122, 0x2139, 0x3030, 0x303D, 0x3297, 0x3299)
}
