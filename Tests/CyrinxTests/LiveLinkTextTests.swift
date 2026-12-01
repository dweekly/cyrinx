import Cyrinx
import Testing

@Suite("Live link: peer text shown on a terminal")
struct LiveLinkTextTests {
    @Test("Escape sequences, C1 controls and bidirectional overrides become visible text")
    func escapesControls() {
        // ESC [ 2 J (clear screen), an OSC title set ended by BEL, the one-byte CSI U+009B,
        // a right-to-left override and a backslash.
        let hostile = Array("ok\u{1B}[2J\u{1B}]0;pwned\u{07}\u{9B}31m\u{202E}txt\\x1b".utf8)
        let shown = LiveLinkText.terminalSafe(bytes: hostile)
        #expect(shown == "ok\\x1b[2J\\x1b]0;pwned\\x07\\u{009b}31m\\u{202e}txt\\\\x1b")
        for scalar in shown.unicodeScalars {
            #expect(scalar.value >= 0x20 && scalar.value != 0x7F, "a control survived: \(scalar.value)")
            #expect(!(0x80...0x9F).contains(scalar.value))
            #expect(!(0x202A...0x202E).contains(scalar.value) && !(0x2066...0x2069).contains(scalar.value))
        }
    }

    @Test("Ordinary text, including non-ASCII, is unchanged")
    func plainUnchanged() {
        #expect(
            LiveLinkText.terminalSafe(bytes: Array("hello from the Mac, café 日本".utf8))
                == "hello from the Mac, café 日本")
        #expect(LiveLinkText.terminalSafe(bytes: [0xFF, 0x41]) == "\u{FFFD}A")
    }
}
