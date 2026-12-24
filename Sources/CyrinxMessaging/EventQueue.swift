import Foundation

/// The events not read yet. Apart from the messenger, so that a reader waiting for the next event does not
/// keep the messenger alive.
final class EventQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [SoundMessenger.Event] = []
    private var unreadMessages = 0
    private var finished = false
    /// The one waiting for the next event, by its number, so that a cancelled read ends only itself.
    private var reader: (read: Int, continuation: CheckedContinuation<SoundMessenger.Event?, Never>)?
    private var reads = 0

    var count: Int { lock.withLock { waiting.count } }
    /// Received messages among them.
    var messages: Int { lock.withLock { unreadMessages } }

    var hasReader: Bool { lock.withLock { reader != nil } }

    func add(_ event: SoundMessenger.Event) {
        let reader: CheckedContinuation<SoundMessenger.Event?, Never>? = lock.withLock {
            guard !finished else { return nil }
            if let reader = self.reader {
                self.reader = nil
                return reader.continuation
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
            return self.reader?.continuation
        }
        reader?.resume(returning: nil)
    }

    func next() async -> SoundMessenger.Event? {
        let read = lock.withLock {
            reads += 1
            return reads
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()  // what is waiting is for the next reader
                    continuation.resume(returning: nil)
                } else if !waiting.isEmpty {
                    let event = waiting.removeFirst()
                    if case .received = event { unreadMessages -= 1 }
                    lock.unlock()
                    continuation.resume(returning: event)
                } else if finished || reader != nil {
                    lock.unlock()  // the end, or a second reader, which is not supported
                    continuation.resume(returning: nil)
                } else {
                    reader = (read, continuation)
                    lock.unlock()
                }
            }
        } onCancel: {
            let reader: CheckedContinuation<SoundMessenger.Event?, Never>? = lock.withLock {
                guard let reader = self.reader, reader.read == read else { return nil }
                self.reader = nil
                return reader.continuation
            }
            reader?.resume(returning: nil)
        }
    }
}
