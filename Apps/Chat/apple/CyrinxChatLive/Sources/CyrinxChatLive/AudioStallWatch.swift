/// Says when something has been true for a while without a break, so that a passing moment changes nothing.
public struct SteadyWatch: Sendable {
    private let patience: Duration
    private let polls: Int
    private var since: ContinuousClock.Instant?
    private var seen = 0

    /// `polls` calls must find it so as well: an app that the system had suspended has only just begun to ask.
    public init(patience: Duration, polls: Int) {
        self.patience = patience
        self.polls = polls
    }

    /// True once `condition` has held at every call for the whole of the patience.
    public mutating func isSteady(_ condition: Bool, at time: ContinuousClock.Instant) -> Bool {
        guard condition else {
            since = nil
            seen = 0
            return false
        }
        let start = since ?? time
        since = start
        seen += 1
        return seen > polls && time - start >= patience
    }
}

/// Notices that a device's microphone has gone quiet for good: the count of captured samples, which grows
/// all the time while sound runs, has stood still. What the system announces about the sound comes late or
/// twice, or says that something is over which concerned an earlier session; the count does not.
public struct AudioStallWatch: Sendable {
    private var steady: SteadyWatch
    private var captured: UInt64?

    public init(patience: Duration = .seconds(2), polls: Int = 50) {
        steady = SteadyWatch(patience: patience, polls: polls)
    }

    /// True once `captured` has not changed for the whole of the patience.
    public mutating func hasStalled(captured now: UInt64, at time: ContinuousClock.Instant) -> Bool {
        defer { captured = now }
        return steady.isSteady(now == captured, at: time)
    }
}
