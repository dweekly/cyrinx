import Foundation

/// The events not read yet. Apart from the messenger, so that a reader waiting for the next event does not
/// keep the messenger alive.
final class EventQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [SoundMessenger.Event] = []
    private var unreadMessages = 0
    private var finished = false
    private var reader: CheckedContinuation<SoundMessenger.Event?, Never>?

    var count: Int { lock.withLock { waiting.count } }
    /// Received messages among them.
    var messages: Int { lock.withLock { unreadMessages } }

    func add(_ event: SoundMessenger.Event) {
        let reader: CheckedContinuation<SoundMessenger.Event?, Never>? = lock.withLock {
            guard !finished else { return nil }
            if let reader = self.reader {
                self.reader = nil
                return reader
            }
            waiting.append(event)
            if case .received = event { unreadMessages += 1 }
            return nil
        }
        reader?.resume(returning: event)
    }

    /// Ends the stream once what is waiting has been read.
    func finish() {
        let reader: CheckedContinuation<SoundMessenger.Event?, Never>? = lock.withLock {
            finished = true
            defer { self.reader = nil }
            return self.reader
        }
        reader?.resume(returning: nil)
    }

    func next() async -> SoundMessenger.Event? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if !waiting.isEmpty {
                    let event = waiting.removeFirst()
                    if case .received = event { unreadMessages -= 1 }
                    lock.unlock()
                    continuation.resume(returning: event)
                } else if finished || Task.isCancelled || reader != nil {
                    lock.unlock()  // the end, or a second reader, which is not supported
                    continuation.resume(returning: nil)
                } else {
                    reader = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            let reader: CheckedContinuation<SoundMessenger.Event?, Never>? = lock.withLock {
                defer { self.reader = nil }
                return self.reader
            }
            reader?.resume(returning: nil)
        }
    }
}
