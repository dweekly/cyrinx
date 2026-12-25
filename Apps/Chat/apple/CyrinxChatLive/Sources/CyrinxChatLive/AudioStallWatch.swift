/// Notices that a device's microphone has gone quiet for good: the count of captured samples, which grows
/// all the time while sound runs, has stood still. What the system announces about the sound comes late or
/// twice, or says that something is over which concerned an earlier session; the count does not.
public struct AudioStallWatch: Sendable {
    private let patience: Duration
    private let polls: Int
    private var captured: UInt64?
    private var since: ContinuousClock.Instant?
    private var unchanged = 0

    /// `polls` calls must find it so as well: an app that the system had suspended has only just begun to ask.
    public init(patience: Duration = .seconds(2), polls: Int = 50) {
        self.patience = patience
        self.polls = polls
    }

    /// True once `captured` has not changed for the whole of the patience.
    public mutating func hasStalled(captured now: UInt64, at time: ContinuousClock.Instant) -> Bool {
        guard now == captured, let since else {
            captured = now
            since = time
            unchanged = 0
            return false
        }
        unchanged += 1
        return unchanged >= polls && time - since >= patience
    }
}
