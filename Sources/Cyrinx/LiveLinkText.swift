/// Showing peer-supplied text safely. A message that arrives over the air is unauthenticated: a
/// peer can put terminal control sequences in it. Experimental.
public enum LiveLinkText {
    /// `bytes` decoded as UTF-8 (invalid sequences become U+FFFD) with every character that could
    /// steer a terminal or reorder what is shown replaced by a visible escape: C0 controls and
    /// DEL (`\u{1B}` becomes `\x1b`), C1 controls U+0080 to U+009F (including the one-byte CSI
    /// U+009B), and the bidirectional marks and overrides U+061C, U+200E, U+200F, U+202A to
    /// U+202E and U+2066 to U+2069. A backslash is doubled so an escape cannot be forged.
    public static func terminalSafe(bytes: [UInt8]) -> String {
        // Lossy on purpose: invalid UTF-8 from a peer must still be shown, as U+FFFD.
        // swiftlint:disable:next optional_data_string_conversion
        return terminalSafe(String(decoding: bytes, as: UTF8.self))
    }

    /// `text` with the same characters escaped as in ``terminalSafe(bytes:)``, for text that is already
    /// a string.
    public static func terminalSafe(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let bidi =
                v == 0x061C || v == 0x200E || v == 0x200F || (0x202A...0x202E).contains(v)
                || (0x2066...0x2069).contains(v)
            if v == 0x5C {
                out += "\\\\"
            } else if v < 0x20 || v == 0x7F {
                out += "\\x" + hex(v, width: 2)
            } else if (0x80...0x9F).contains(v) || bidi {
                out += "\\u{" + hex(v, width: 4) + "}"
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static func hex(_ value: UInt32, width: Int) -> String {
        let digits = String(value, radix: 16)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }
}
