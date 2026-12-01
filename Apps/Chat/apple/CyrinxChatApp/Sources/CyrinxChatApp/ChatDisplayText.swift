/// Peer-supplied text prepared for display, accessibility labels and logs. A message body arrives
/// unauthenticated; the UI shows it as plain text (never Markdown or links), and this replaces
/// every code point that could hide, reorder or spoof what is shown with a visible `\u{XXXX}`.
///
/// The rule, identical to the Kotlin `ChatDisplayText` and pinned by the shared fixture
/// `Apps/Chat/fixtures/display-text.jsonl`, escapes a code point when its general category is
/// format (Cf), line separator, paragraph separator, control (except line feed and tab), private
/// use, surrogate or unassigned; when it is in the Default_Ignorable_Code_Point set (a fixed copy
/// of Unicode's list, `isDefaultIgnorable`, which covers the tag block, every variation selector
/// and the blank-rendering Hangul fillers U+115F, U+1160, U+3164 and U+FFA0). Two exceptions
/// keep ordinary emoji working: a zero-width joiner (U+200D) stays when the code point before it
/// (skipping U+FE0F) and the one after it are both emoji, and U+FE0F (VS16) stays only after an
/// emoji or a keycap base (0-9, #, *); elsewhere both are escaped. "Emoji" here is a fixed list of
/// ranges (`isEmoji`), not a platform property, so both platforms agree. General categories come
/// from each platform's Unicode tables, which can differ in version for newly assigned code points.
public enum ChatDisplayText {
    public static func visible(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var out = ""
        out.reserveCapacity(scalars.count)
        for (i, scalar) in scalars.enumerated() {
            let v = scalar.value
            var escape: Bool
            if v == 0x200D {
                var j = i - 1
                while j >= 0 && scalars[j].value == 0xFE0F { j -= 1 }
                escape =
                    !(j >= 0 && isEmoji(scalars[j].value) && i + 1 < scalars.count
                    && isEmoji(scalars[i + 1].value))
            } else if v == 0xFE0F {
                escape = !(i > 0 && (isEmoji(scalars[i - 1].value) || isKeycapBase(scalars[i - 1].value)))
            } else {
                escape = escapedByCategory(scalar)
            }
            if escape {
                let digits = String(v, radix: 16, uppercase: true)
                out += "\\u{" + String(repeating: "0", count: max(0, 4 - digits.count)) + digits + "}"
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    static func escapedByCategory(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if isDefaultIgnorable(v) { return true }
        switch scalar.properties.generalCategory {
        case .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned:
            return true
        case .control:
            return v != 0x0A && v != 0x09
        default:
            return false
        }
    }

    /// Default_Ignorable_Code_Point (DerivedCoreProperties.txt), fixed here so both platforms agree.
    static func isDefaultIgnorable(_ v: UInt32) -> Bool {
        switch v {
        case 0x00AD, 0x034F, 0x061C, 0x115F...0x1160, 0x17B4...0x17B5, 0x180B...0x180F, 0x200B...0x200F,
            0x202A...0x202E, 0x2060...0x206F, 0x3164, 0xFE00...0xFE0F, 0xFEFF, 0xFFA0, 0xFFF0...0xFFF8,
            0x1BCA0...0x1BCA3, 0x1D173...0x1D17A, 0xE0000...0xE0FFF:
            return true
        default:
            return false
        }
    }

    static func isKeycapBase(_ v: UInt32) -> Bool {
        (0x30...0x39).contains(v) || v == 0x23 || v == 0x2A
    }

    /// Pictographic ranges plus the few older symbols that take VS16.
    static func isEmoji(_ v: UInt32) -> Bool {
        (0x1F000...0x1FAFF).contains(v) || (0x2600...0x27BF).contains(v) || (0x2300...0x23FF).contains(v)
            || (0x2B00...0x2BFF).contains(v) || (0x2194...0x21AA).contains(v)
            || [0x00A9, 0x00AE, 0x203C, 0x2049, 0x2122, 0x2139, 0x3030, 0x303D, 0x3297, 0x3299].contains(v)
    }
}
