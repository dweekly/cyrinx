import Foundation

/// The simple tone codecs of the 2.x sessions.
public enum RawAcousticCodec: String, Sendable {
    /// `.ook` when the band's start and end are the same frequency; otherwise `.reverseBurst` for a
    /// slave and `.basic` for a master.
    case auto
    case basic
    case reverseBurst = "reverse-burst"
    case ook
    case morse
    case dtmf
    case nibble

    static func resolved(_ requested: RawAcousticCodec, config: Config) -> RawAcousticCodec {
        if requested != .auto {
            return requested
        }
        if config.bandStartHz == config.bandEndHz {
            return .ook
        }
        if config.role == .slave {
            return .reverseBurst
        }
        return .basic
    }
}
