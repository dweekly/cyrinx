// Prints the Unicode Emoji property as hex ranges (keycap bases # * 0-9 excluded) from this
// toolchain's Unicode tables: `swift emoji_ranges.swift > ../emoji-ranges.txt`. Both
// ChatDisplayText implementations embed the same table, and their tests check it against that file.
var ranges: [(UInt32, UInt32)] = []
var start: UInt32? = nil
var previous: UInt32 = 0
for v in UInt32(0)...0x10FFFF {
    let keycap = v == 0x23 || v == 0x2A || (0x30...0x39).contains(v)
    let emoji = Unicode.Scalar(v).map { $0.properties.isEmoji && !keycap } ?? false
    if emoji {
        if start == nil { start = v }
        previous = v
    } else if let s = start {
        ranges.append((s, previous))
        start = nil
    }
}
for (a, b) in ranges {
    print(String(a, radix: 16, uppercase: true) + " " + String(b, radix: 16, uppercase: true))
}
