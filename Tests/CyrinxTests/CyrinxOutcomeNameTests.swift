import Foundation
import Testing

/// The outcome name tables in the host tools name every outcome the link
/// header defines, in the header's order (#220). They are read as source:
/// an example executable and a Kotlin library cannot be linked here.
@Suite struct CyrinxOutcomeNameTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func source(_ path: String) throws -> String {
        try String(contentsOf: Self.root.appendingPathComponent(path), encoding: .utf8)
    }

    private static let airLink = ("Examples/AirLink/AirLink.swift", "let outcomeNames = [")
    private static let androidHIL = (
        "Apps/HIL/android/cyrinx-audio/src/main/java/com/dweekly/cyrinx/audio/LiveLink.kt",
        "val OUTCOMES = listOf("
    )

    @Test(arguments: [airLink, androidHIL])
    func everyLinkOutcomeHasAName(path: String, opening: String) throws {
        let header = try source("Sources/CCyrinx/include/cyrinx/cyrinx_link.h")
        var expected: [String] = []
        for match in header.matches(of: /#define CYRINX_LINK_OUTCOME_(\w+)[\s\\]+(\d+)u/) {
            #expect(Int(match.2) == expected.count, "outcome codes are listed in order from 0")
            expected.append(match.1.lowercased().replacingOccurrences(of: "_", with: "-"))
        }
        #expect(expected.last == "unconfirmed")
        let text = try source(path)
        let start = try #require(text.range(of: opening)).upperBound
        let end = try #require(text[start...].firstIndex { $0 == "]" || $0 == ")" })
        let names = text[start..<end].matches(of: /"([^"]+)"/).map { String($0.1) }
        #expect(names == expected)
    }
}
