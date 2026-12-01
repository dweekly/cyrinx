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
                // Look past at most one VS16, and only one that was itself kept.
                var j = i - 1
                if j >= 1 && scalars[j].value == 0xFE0F && keepsVS16(after: scalars[j - 1].value) { j -= 1 }
                escape =
                    !(j >= 0 && isEmoji(scalars[j].value) && i + 1 < scalars.count
                    && isEmoji(scalars[i + 1].value))
            } else if v == 0xFE0F {
                escape = !(i > 0 && keepsVS16(after: scalars[i - 1].value))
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

    static func keepsVS16(after v: UInt32) -> Bool { isEmoji(v) || isKeycapBase(v) }

    /// The Unicode Emoji property (keycap bases excluded), pinned as `fixtures/emoji-ranges.txt`.
    static func isEmoji(_ v: UInt32) -> Bool {
        var low = 0
        var high = emojiRanges.count / 2 - 1
        while low <= high {
            let mid = (low + high) / 2
            if v < emojiRanges[2 * mid] {
                high = mid - 1
            } else if v > emojiRanges[2 * mid + 1] {
                low = mid + 1
            } else {
                return true
            }
        }
        return false
    }

    /// Inclusive (first, last) pairs, ascending; identical to the Kotlin table and the fixture.
    static let emojiRanges: [UInt32] = [
        0xA9, 0xA9, 0xAE, 0xAE, 0x203C, 0x203C, 0x2049, 0x2049, 0x2122, 0x2122, 0x2139, 0x2139,
        0x2194, 0x2199, 0x21A9, 0x21AA, 0x231A, 0x231B, 0x2328, 0x2328, 0x23CF, 0x23CF, 0x23E9, 0x23F3,
        0x23F8, 0x23FA, 0x24C2, 0x24C2, 0x25AA, 0x25AB, 0x25B6, 0x25B6, 0x25C0, 0x25C0, 0x25FB, 0x25FE,
        0x2600, 0x2604, 0x260E, 0x260E, 0x2611, 0x2611, 0x2614, 0x2615, 0x2618, 0x2618, 0x261D, 0x261D,
        0x2620, 0x2620, 0x2622, 0x2623, 0x2626, 0x2626, 0x262A, 0x262A, 0x262E, 0x262F, 0x2638, 0x263A,
        0x2640, 0x2640, 0x2642, 0x2642, 0x2648, 0x2653, 0x265F, 0x2660, 0x2663, 0x2663, 0x2665, 0x2666,
        0x2668, 0x2668, 0x267B, 0x267B, 0x267E, 0x267F, 0x2692, 0x2697, 0x2699, 0x2699, 0x269B, 0x269C,
        0x26A0, 0x26A1, 0x26A7, 0x26A7, 0x26AA, 0x26AB, 0x26B0, 0x26B1, 0x26BD, 0x26BE, 0x26C4, 0x26C5,
        0x26C8, 0x26C8, 0x26CE, 0x26CF, 0x26D1, 0x26D1, 0x26D3, 0x26D4, 0x26E9, 0x26EA, 0x26F0, 0x26F5,
        0x26F7, 0x26FA, 0x26FD, 0x26FD, 0x2702, 0x2702, 0x2705, 0x2705, 0x2708, 0x270D, 0x270F, 0x270F,
        0x2712, 0x2712, 0x2714, 0x2714, 0x2716, 0x2716, 0x271D, 0x271D, 0x2721, 0x2721, 0x2728, 0x2728,
        0x2733, 0x2734, 0x2744, 0x2744, 0x2747, 0x2747, 0x274C, 0x274C, 0x274E, 0x274E, 0x2753, 0x2755,
        0x2757, 0x2757, 0x2763, 0x2764, 0x2795, 0x2797, 0x27A1, 0x27A1, 0x27B0, 0x27B0, 0x27BF, 0x27BF,
        0x2934, 0x2935, 0x2B05, 0x2B07, 0x2B1B, 0x2B1C, 0x2B50, 0x2B50, 0x2B55, 0x2B55, 0x3030, 0x3030,
        0x303D, 0x303D, 0x3297, 0x3297, 0x3299, 0x3299, 0x1F004, 0x1F004, 0x1F0CF, 0x1F0CF, 0x1F170, 0x1F171,
        0x1F17E, 0x1F17F, 0x1F18E, 0x1F18E, 0x1F191, 0x1F19A, 0x1F1E6, 0x1F1FF, 0x1F201, 0x1F202, 0x1F21A,
        0x1F21A,
        0x1F22F, 0x1F22F, 0x1F232, 0x1F23A, 0x1F250, 0x1F251, 0x1F300, 0x1F321, 0x1F324, 0x1F393, 0x1F396,
        0x1F397,
        0x1F399, 0x1F39B, 0x1F39E, 0x1F3F0, 0x1F3F3, 0x1F3F5, 0x1F3F7, 0x1F4FD, 0x1F4FF, 0x1F53D, 0x1F549,
        0x1F54E,
        0x1F550, 0x1F567, 0x1F56F, 0x1F570, 0x1F573, 0x1F57A, 0x1F587, 0x1F587, 0x1F58A, 0x1F58D, 0x1F590,
        0x1F590,
        0x1F595, 0x1F596, 0x1F5A4, 0x1F5A5, 0x1F5A8, 0x1F5A8, 0x1F5B1, 0x1F5B2, 0x1F5BC, 0x1F5BC, 0x1F5C2,
        0x1F5C4,
        0x1F5D1, 0x1F5D3, 0x1F5DC, 0x1F5DE, 0x1F5E1, 0x1F5E1, 0x1F5E3, 0x1F5E3, 0x1F5E8, 0x1F5E8, 0x1F5EF,
        0x1F5EF,
        0x1F5F3, 0x1F5F3, 0x1F5FA, 0x1F64F, 0x1F680, 0x1F6C5, 0x1F6CB, 0x1F6D2, 0x1F6D5, 0x1F6D8, 0x1F6DC,
        0x1F6E5,
        0x1F6E9, 0x1F6E9, 0x1F6EB, 0x1F6EC, 0x1F6F0, 0x1F6F0, 0x1F6F3, 0x1F6FC, 0x1F7E0, 0x1F7EB, 0x1F7F0,
        0x1F7F0,
        0x1F90C, 0x1F93A, 0x1F93C, 0x1F945, 0x1F947, 0x1F9FF, 0x1FA70, 0x1FA7C, 0x1FA80, 0x1FA8A, 0x1FA8E,
        0x1FAC6,
        0x1FAC8, 0x1FAC8, 0x1FACD, 0x1FADC, 0x1FADF, 0x1FAEA, 0x1FAEF, 0x1FAF8,
    ]
}
