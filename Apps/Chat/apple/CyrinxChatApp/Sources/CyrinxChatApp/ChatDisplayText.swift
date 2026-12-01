/// Peer-supplied text prepared for display. A message body arrives unauthenticated; the UI shows it
/// as plain text (never Markdown or links) and, through this, with every character that could
/// hide or reorder what is shown made visible: C0 controls other than line feed and tab, DEL, C1
/// controls (U+0080 to U+009F), and the bidirectional marks, embeddings, overrides and isolates
/// (U+061C, U+200E, U+200F, U+202A to U+202E, U+2066 to U+2069). Each becomes `\u{XXXX}`.
public enum ChatDisplayText {
    public static func visible(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let control = (v < 0x20 && v != 0x0A && v != 0x09) || v == 0x7F || (0x80...0x9F).contains(v)
            let bidi =
                v == 0x061C || v == 0x200E || v == 0x200F || (0x202A...0x202E).contains(v)
                || (0x2066...0x2069).contains(v)
            if control || bidi {
                let digits = String(v, radix: 16, uppercase: true)
                out += "\\u{" + String(repeating: "0", count: max(0, 4 - digits.count)) + digits + "}"
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}
