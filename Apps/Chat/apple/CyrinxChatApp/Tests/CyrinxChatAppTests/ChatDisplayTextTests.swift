import Foundation
import Testing

@testable import CyrinxChatApp

/// Reads the fixture the Kotlin `ChatDisplayTextTest` also reads, so the two cannot drift.
@Suite("ChatDisplayText: peer text shown, never interpreted")
struct ChatDisplayTextTests {
    struct Case {
        let name: String
        let input: String
        let expected: String
    }

    static func cases() throws -> [Case] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/display-text.jsonl")
        let text = try String(contentsOf: url, encoding: .utf8)
        return try text.split(separator: "\n").map { line in
            let object = try #require(
                try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String])
            func decode(_ key: String) throws -> String {
                let hex = try #require(object[key])
                var bytes: [UInt8] = []
                var index = hex.startIndex
                while index < hex.endIndex {
                    let next = hex.index(index, offsetBy: 2)
                    bytes.append(try #require(UInt8(hex[index..<next], radix: 16)))
                    index = next
                }
                // Not String(bytes:encoding:), which drops a leading byte order mark.
                return String(decoding: bytes, as: UTF8.self)
            }
            return Case(
                name: object["name"] ?? "?", input: try decode("input_utf8_hex"),
                expected: try decode("expected_utf8_hex"))
        }
    }

    @Test("the embedded emoji table equals fixtures/emoji-ranges.txt")
    func emojiTable() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/emoji-ranges.txt")
        let pinned = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
            .flatMap { $0.split(separator: " ").compactMap { UInt32($0, radix: 16) } }
        #expect(pinned.count > 200)
        #expect(ChatDisplayText.emojiRanges == pinned)
    }

    @Test("every shared fixture case")
    func sharedFixture() throws {
        let all = try Self.cases()
        #expect(all.count >= 39)
        for c in all {
            #expect(ChatDisplayText.visible(c.input) == c.expected, "\(c.name)")
        }
    }
}
