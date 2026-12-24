import Foundation
import Testing

/// Fails the test run if a test keeps a simulated engine or link alive after it ends, as a closure
/// that holds the object it is stored in does.
///
/// The address sanitizer reports such an object only if no copy of its address happens to be left in
/// a register or on a stack when the process ends, so it noticed the same mistake in one run and
/// missed it in the next. Counting them finds it every time, without a sanitizer too.
///
/// An object to be watched stores a `ReleaseCheck`, which leaves the count when that object goes.
/// `SessionEngine` and `LinkEndpoint` do. Memory that the C code itself loses is left to the
/// sanitizer and to the tests that count allocations. An object made outside a test's own task, or in
/// an XCTest, is found but not traced to its test.
final class ReleaseCheck: Sendable {
    private let id: UInt64

    init(_ kind: String) {
        let test = Test.current.map { "\($0.displayName ?? $0.name) (\($0.id))" } ?? "outside any test"
        id = Self.live.add("\(kind) made in: \(test)")
    }

    deinit { Self.live.remove(id) }

    private final class Live: @unchecked Sendable {  // `lock` guards the two variables
        private let lock = NSLock()
        private var made: UInt64 = 0
        private var owners: [UInt64: String] = [:]

        func add(_ owner: String) -> UInt64 {
            lock.withLock {
                made += 1
                owners[made] = owner
                return made
            }
        }

        func remove(_ id: UInt64) { lock.withLock { owners[id] = nil } }

        var remaining: [String] { lock.withLock { owners.values.sorted() } }
    }

    private static let live: Live = {
        precondition(atexit { ReleaseCheck.report() } == 0)
        return Live()
    }()

    private static func report() {
        // A task that has just finished may still be letting go of its objects on another thread.
        for _ in 0..<100 where !live.remaining.isEmpty { usleep(20_000) }
        let remaining = live.remaining
        guard !remaining.isEmpty else { return }
        for owner in remaining { print("error: never released: \(owner)") }
        fflush(nil)
        // `_exit` skips the leak check that the address sanitizer makes on Linux when a process ends, so
        // make it now. It ends the process itself if it finds a leak.
        if let leakCheck = dlsym(dlopen(nil, RTLD_NOW), "__lsan_do_leak_check") {
            unsafeBitCast(leakCheck, to: (@convention(c) () -> Void).self)()
        }
        _exit(1)
    }
}
