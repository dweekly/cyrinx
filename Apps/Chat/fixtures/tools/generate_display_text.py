# Writes Apps/Chat/fixtures/display-text.jsonl (python3 generate_display_text.py ../display-text.jsonl). Expected outputs are written by hand here, from the
# rule in Apps/Chat/LIVE.md, not computed by either implementation.
import json
import sys

E = lambda cp: "\\u{%04X}" % cp  # noqa: E731
cases = [
    ("plain", "hello", "hello"),
    ("newline and tab kept", "line\nand\ttab", "line\nand\ttab"),
    ("carriage return", "a\rb", "a" + E(0x0D) + "b"),
    ("terminal escape", "\x1b[2J", E(0x1B) + "[2J"),
    ("delete", "\x7f", E(0x7F)),
    ("C1 CSI", "\x9b31m", E(0x9B) + "31m"),
    ("right-to-left override", "x‮gnp.exe", "x" + E(0x202E) + "gnp.exe"),
    ("bidi isolates and marks", "⁦⁩‎‏؜",
     E(0x2066) + E(0x2069) + E(0x200E) + E(0x200F) + E(0x061C)),
    ("zero width space", "a​b", "a" + E(0x200B) + "b"),
    ("soft hyphen", "a­b", "a" + E(0xAD) + "b"),
    ("byte order mark", "﻿hi", E(0xFEFF) + "hi"),
    ("line and paragraph separators", "a b c", "a" + E(0x2028) + "b" + E(0x2029) + "c"),
    ("private use", "\U000f0000", E(0xE000) + E(0xF0000)),
    ("tag characters", "a\U000e0001\U000e0041\U000e007f", "a" + E(0xE0001) + E(0xE0041) + E(0xE007F)),
    ("unassigned", "͸\U0010ffff", E(0x378) + E(0x10FFFF)),
    ("non-Latin scripts", "привет 你好 مرحبا", "привет 你好 مرحبا"),
    ("markdown is text", "**bold** [x](http://y)", "**bold** [x](http://y)"),
    ("family emoji with ZWJ", "\U0001f468‍\U0001f469‍\U0001f467",
     "\U0001f468‍\U0001f469‍\U0001f467"),
    ("heart with VS16", "❤️", "❤️"),
    ("keycap", "1️⃣", "1️⃣"),
    ("rainbow flag", "\U0001f3f3️‍\U0001f308", "\U0001f3f3️‍\U0001f308"),
    ("skin tone modifier", "\U0001f44d\U0001f3fd", "\U0001f44d\U0001f3fd"),
    ("ZWJ between letters", "a‍b", "a" + E(0x200D) + "b"),
    ("ZWJ after emoji at end", "\U0001f468‍", "\U0001f468" + E(0x200D)),
    ("ZWJ before emoji only", "a‍\U0001f468", "a" + E(0x200D) + "\U0001f468"),
    ("VS16 after a letter", "a️", "a" + E(0xFE0F)),
    ("variation selectors 1 to 15 after a letter", "a\ufe00b\ufe0e", "a" + E(0xFE00) + "b" + E(0xFE0E)),
    ("variation selectors 1 and 15 after an emoji", "\u2764\ufe00\u2764\ufe0e", "\u2764" + E(0xFE00) + "\u2764" + E(0xFE0E)),
    ("supplementary variation selectors", "\u8fbb\U000e0100x\U000e01ef", "\u8fbb" + E(0xE0100) + "x" + E(0xE01EF)),
    ("VS16 at the start", "\ufe0fa", E(0xFE0F) + "a"),
    ("VS16 after VS16 after an emoji", "\u2764\ufe0f\ufe0f", "\u2764\ufe0f" + E(0xFE0F)),
    ("combining grapheme joiner", "a\u034fb", "a" + E(0x34F) + "b"),
    ("Khmer inherent vowels", "\u17b4\u17b5", E(0x17B4) + E(0x17B5)),
    ("Mongolian free variation selector", "\u1820\u180b", "\u1820" + E(0x180B)),
    ("word joiner and invisible operators", "a\u2060b\u2064c", "a" + E(0x2060) + "b" + E(0x2064) + "c"),
    ("blank Hangul fillers", "\u115f\u1160\u3164\uffa0", E(0x115F) + E(0x1160) + E(0x3164) + E(0xFFA0)),
    ("shorthand format controls", "\U0001bca0\U0001bca3", E(0x1BCA0) + E(0x1BCA3)),
    ("musical format controls", "\U0001d173\U0001d17a", E(0x1D173) + E(0x1D17A)),
    ("emoji outside the old blocks keeps VS16", "\u25c0\ufe0f", "\u25c0\ufe0f"),
    ("non-emoji symbol escapes VS16", "\u2318\ufe0f", "\u2318" + E(0xFE0F)),
    ("ZWJ after an escaped second VS16", "\u2764\ufe0f\ufe0f\u200d\U0001f525",
     "\u2764\ufe0f" + E(0xFE0F) + E(0x200D) + "\U0001f525"),
    ("heart on fire", "\u2764\ufe0f\u200d\U0001f525", "\u2764\ufe0f\u200d\U0001f525"),
    ("subdivision flag tags escaped", "\U0001f3f4\U000e0067\U000e0062\U000e007f",
     "\U0001f3f4" + E(0xE0067) + E(0xE0062) + E(0xE007F)),
]
with open(sys.argv[1], "w", encoding="utf-8") as out:
    for name, given, expected in cases:
        out.write(json.dumps({"name": name, "input_utf8_hex": given.encode("utf-8").hex(),
                              "expected_utf8_hex": expected.encode("utf-8").hex()}) + "\n")
