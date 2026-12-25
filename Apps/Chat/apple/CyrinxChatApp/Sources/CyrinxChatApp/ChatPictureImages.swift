import CoreGraphics
import CryptoKit
import CyrinxChatKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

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

    /// Longest side in pixels, then JPEG quality; the first that fits is sent.
    private static let sides = [640, 512, 384, 288, 192, 128]
    private static let qualities = [0.6, 0.4, 0.25]

    /// The picture in `original`, redrawn: upright, sRGB, on white where it is see-through, and with
    /// nothing of the original file but its pixels. Nil when it cannot be read or not be made small enough.
    public static func encode(_ original: Data, size: Size) -> ChatPicture? {
        guard let source = CGImageSourceCreateWithData(original as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: sides[0],
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let longest = max(image.width, image.height)
        var tried = 0
        for side in sides.map({ min($0, longest) }) where side != tried {
            tried = side
            guard let drawn = onWhite(image, scale: Double(side) / Double(longest)) else { return nil }
            for quality in qualities {
                guard let data = jpeg(drawn, quality: quality).flatMap(ChatJPEG.stripped) else { return nil }
                guard data.count <= size.maxLength else { continue }
                var generator = SystemRandomNumberGenerator()
                let id = Data((0..<ChatPicture.idLength).map { _ in UInt8.random(in: 0...255, using: &generator) })
                return ChatPicture(id: id, digest: sha256(data), width: drawn.width, height: drawn.height, data: data)
            }
        }
        return nil
    }

    /// The picture's pixels, or nil when the system's decoder refuses it or finds another size. Only for
    /// data that `ChatJPEG.check` accepted.
    public static func decode(_ picture: ChatPicture) -> CGImage? {
        let hint = [kCGImageSourceTypeIdentifierHint: UTType.jpeg.identifier] as CFDictionary
        let now = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithData(picture.data as CFData, hint),
            CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
            let image = CGImageSourceCreateImageAtIndex(source, 0, now),
            CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
            image.width == picture.width, image.height == picture.height
        else { return nil }
        return image
    }

    static let sha256: @Sendable (Data) -> Data = { Data(SHA256.hash(data: $0)) }

    private static func onWhite(_ image: CGImage, scale: Double) -> CGImage? {
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(area)
        context.interpolationQuality = .high
        context.draw(image, in: area)
        return context.makeImage()
    }

    private static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
