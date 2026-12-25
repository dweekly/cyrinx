import CryptoKit
import CyrinxChatKit
import Foundation

/// Linux has no ImageIO. There, for the tests alone, no picture can be made and every received one counts as
/// readable. Package.swift leaves this file out for Apple's systems.
extension ChatPictureImages {
    public static func encode(_ original: Data, size: Size) -> ChatPicture? { nil }

    public static func decode(_ picture: ChatPicture) -> ChatPicture? { picture }

    static let sha256: @Sendable (Data) -> Data = { Data(SHA256.hash(data: $0)) }
}
