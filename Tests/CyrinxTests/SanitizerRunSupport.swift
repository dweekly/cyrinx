import Foundation
import Testing

extension Tag {
    /// Runs over hundreds or thousands of seeds. `CYRINX_TEST_SEED_LIMIT`
    /// caps their seed count (scripts/test-sanitizers.sh sets it).
    @Tag static var manySeeds: Self
}

private let testSeedLimit: UInt64? =
    ProcessInfo.processInfo.environment["CYRINX_TEST_SEED_LIMIT"].flatMap(UInt64.init)

/// The seeds a many-seed test runs: 1...full, or fewer when the environment
/// caps them (the sanitizer script does, and says so).
func testSeeds(_ full: UInt64) -> ClosedRange<UInt64> {
    1...max(1, min(full, testSeedLimit ?? full))
}

/// The cases of a test that repeats one long computation, such as a whole simulated exchange, for
/// inputs that take the same path through the code. A sanitizer looks at that path, not at the
/// results, so while seeds are capped such a test runs only the `reduced` cases. `swift test`
/// runs them all, and so does a cap of 1,000 or more.
func testCases<Case>(_ all: [Case], reduced: (Case) -> Bool) -> [Case] {
    guard let testSeedLimit, testSeedLimit < 1_000 else { return all }
    return all.filter(reduced)
}
