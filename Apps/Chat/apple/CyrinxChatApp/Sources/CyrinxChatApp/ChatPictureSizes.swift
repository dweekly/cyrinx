/// The platform side of pictures: makes one small enough to send as sound, and decodes a received one.
/// Slow; not for the main actor.
public enum ChatPictureImages {
    /// How much sound a picture may cost, by the bytes of it that fit (ENVELOPE.md §12).
    public enum Size: Sendable {
        case small, medium, large

        #if os(macOS)
            /// One, two or three sound frames of a Mac's sending format.
            public var maxLength: Int {
                switch self {
                case .small: 10_321
                case .medium: 20_737
                case .large: 31_153
                }
            }
        #else
            /// Two, four or twelve sound frames of a phone's sending format.
            public var maxLength: Int {
                switch self {
                case .small: 5_361
                case .medium: 10_817
                case .large: 32_451
                }
            }
        #endif
    }

    /// The most picture data to send in one message: three sound frames from a Mac, four from a phone
    /// (ENVELOPE.md §12).
    #if os(macOS)
        static let partLength = 31_153
    #else
        static let partLength = 10_817
    #endif
}
