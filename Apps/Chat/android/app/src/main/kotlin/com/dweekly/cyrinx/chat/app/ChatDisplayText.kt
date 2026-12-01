package com.dweekly.cyrinx.chat.app

/**
 * Peer-supplied text prepared for display, accessibility descriptions and logs (the twin of the
 * Swift `ChatDisplayText`; both are pinned by `Apps/Chat/fixtures/display-text.jsonl`). Compose
 * shows it as plain text, and this replaces every code point that could hide, reorder or spoof
 * what is shown with a visible `\u{XXXX}`: general category format (Cf), line separator,
 * paragraph separator, control (except line feed and tab), private use, surrogate (a lone half)
 * or unassigned, and the Default_Ignorable_Code_Point set ([isDefaultIgnorable], a fixed copy of
 * Unicode's list: the tag block, every variation selector, the blank Hangul fillers U+115F, U+1160,
 * U+3164 and U+FFA0, and more). A zero-width joiner stays only between two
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
        if (isDefaultIgnorable(cp)) return true
        return when (Character.getType(cp).toByte()) {
            Character.FORMAT, Character.LINE_SEPARATOR, Character.PARAGRAPH_SEPARATOR, Character.PRIVATE_USE,
            Character.SURROGATE, Character.UNASSIGNED,
            -> true
            Character.CONTROL -> cp != 0x0A && cp != 0x09
            else -> false
        }
    }

    /** Default_Ignorable_Code_Point (DerivedCoreProperties.txt), fixed here so both platforms agree. */
    private fun isDefaultIgnorable(cp: Int) =
        cp == 0x00AD || cp == 0x034F || cp == 0x061C || cp in 0x115F..0x1160 || cp in 0x17B4..0x17B5 ||
            cp in 0x180B..0x180F || cp in 0x200B..0x200F || cp in 0x202A..0x202E || cp in 0x2060..0x206F ||
            cp == 0x3164 || cp in 0xFE00..0xFE0F || cp == 0xFEFF || cp == 0xFFA0 || cp in 0xFFF0..0xFFF8 ||
            cp in 0x1BCA0..0x1BCA3 || cp in 0x1D173..0x1D17A || cp in 0xE0000..0xE0FFF

    private fun isKeycapBase(cp: Int) = cp in 0x30..0x39 || cp == 0x23 || cp == 0x2A

    /** Pictographic ranges plus the few older symbols that take VS16. */
    private fun isEmoji(cp: Int) =
        cp in 0x1F000..0x1FAFF || cp in 0x2600..0x27BF || cp in 0x2300..0x23FF || cp in 0x2B00..0x2BFF ||
            cp in 0x2194..0x21AA ||
            cp in intArrayOf(0x00A9, 0x00AE, 0x203C, 0x2049, 0x2122, 0x2139, 0x3030, 0x303D, 0x3297, 0x3299)
}
