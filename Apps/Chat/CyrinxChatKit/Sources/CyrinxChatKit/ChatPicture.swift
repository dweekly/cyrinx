import Foundation

/// A small picture, ready to send or fully received: a baseline JPEG that passes `ChatJPEG.check`.
public struct ChatPicture: Equatable, Sendable {
    /// Random, chosen by the sender. It stays the same when parts are sent again.
    public let id: Data
    /// SHA-256 of `data`.
    public let digest: Data
    public let width: Int
    public let height: Int
    public let data: Data

    public static let idLength = 16
    public static let digestLength = 32
    /// The largest picture, in bytes.
    public static let maxLength = 65_536
    /// The largest width and height, in pixels.
    public static let maxSide = 1024

    public init(id: Data, digest: Data, width: Int, height: Int, data: Data) {
        self.id = id
        self.digest = digest
        self.width = width
        self.height = height
        self.data = data
    }
}

/// One piece of a picture: the body of an envelope of kind `0x03` (Apps/Chat/ENVELOPE.md §12).
public struct ChatPicturePart: Equatable, Sendable {
    public var pictureId: Data
    public var digest: Data
    public var totalLength: Int
    public var offset: Int
    public var width: Int
    public var height: Int
    public var data: Data

    /// Picture id 16, digest 32, total 4, offset 4, format 1, width 2, height 2.
    public static let headerLength = 61
    public static let maxDataLength = 32_000
    /// Every part but the last carries at least this much, so a picture has at most 64 parts.
    public static let minDataLength = 1024
    /// The only `format` value: a baseline JPEG.
    static let formatJPEG: UInt8 = 1

    public init(
        pictureId: Data, digest: Data, totalLength: Int, offset: Int, width: Int, height: Int, data: Data
    ) {
        self.pictureId = pictureId
        self.digest = digest
        self.totalLength = totalLength
        self.offset = offset
        self.width = width
        self.height = height
        self.data = data
    }

    private var isValid: Bool {
        pictureId.count == ChatPicture.idLength && digest.count == ChatPicture.digestLength
            && (1...ChatPicture.maxLength).contains(totalLength) && (0..<totalLength).contains(offset)
            && (1...ChatPicture.maxSide).contains(width) && (1...ChatPicture.maxSide).contains(height)
            && (1...Self.maxDataLength).contains(data.count) && data.count <= totalLength - offset
            && (data.count >= Self.minDataLength || data.count == totalLength - offset)
    }

    func encoded() throws -> [UInt8] {
        guard isValid else { throw ChatEnvelopeError.malformed }
        var out = [UInt8](pictureId) + [UInt8](digest)
        out += bigEndian(totalLength, 4) + bigEndian(offset, 4) + [Self.formatJPEG]
        out += bigEndian(width, 2) + bigEndian(height, 2) + [UInt8](data)
        return out
    }

    static func decode(_ bytes: [UInt8]) throws -> ChatPicturePart {
        guard bytes.count >= headerLength else { throw ChatEnvelopeError.truncated }
        guard bytes[56] == formatJPEG else { throw ChatEnvelopeError.malformed }
        let part = ChatPicturePart(
            pictureId: Data(bytes[0..<16]), digest: Data(bytes[16..<48]),
            totalLength: integer(bytes[48..<52]), offset: integer(bytes[52..<56]),
            width: integer(bytes[57..<59]), height: integer(bytes[59..<61]), data: Data(bytes[61...]))
        guard part.isValid else { throw ChatEnvelopeError.malformed }
        return part
    }
}

/// What the receiving app has kept of a picture: the body of an envelope of kind `0x04`
/// (ENVELOPE.md §13). The link's receipt says only that bytes arrived; this says what became of them.
public struct ChatPictureStatus: Equatable, Sendable {
    public enum State: UInt8, Sendable {
        /// Bytes `0..<held` are kept; send from there.
        case holding = 1
        /// The whole picture arrived, matched its digest and could be shown.
        case complete = 2
        /// The picture was thrown away; do not send it again.
        case refused = 3
    }

    public var pictureId: Data
    public var state: State
    public var held: Int

    public static let encodedLength = 21

    public init(pictureId: Data, state: State, held: Int) {
        self.pictureId = pictureId
        self.state = state
        self.held = held
    }

    /// A picture that is complete has bytes, and one that was refused has none left.
    private var isValid: Bool {
        guard pictureId.count == ChatPicture.idLength, (0...ChatPicture.maxLength).contains(held) else { return false }
        switch state {
        case .holding: return true
        case .complete: return held > 0
        case .refused: return held == 0
        }
    }

    func encoded() throws -> [UInt8] {
        guard isValid else { throw ChatEnvelopeError.malformed }
        return [UInt8](pictureId) + [state.rawValue] + bigEndian(held, 4)
    }

    static func decode(_ bytes: [UInt8]) throws -> ChatPictureStatus {
        guard bytes.count >= encodedLength else { throw ChatEnvelopeError.truncated }
        let held = integer(bytes[17..<21])
        guard bytes.count == encodedLength, let state = State(rawValue: bytes[16])
        else { throw ChatEnvelopeError.malformed }
        let status = ChatPictureStatus(pictureId: Data(bytes[0..<16]), state: state, held: held)
        guard status.isValid else { throw ChatEnvelopeError.malformed }
        return status
    }
}

private func bigEndian(_ value: Int, _ count: Int) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * (count - 1 - $0))) }
}

private func integer(_ bytes: ArraySlice<UInt8>) -> Int {
    bytes.reduce(0) { $0 << 8 | Int($1) }
}

/// The app's own check of a received JPEG, before any system decoder sees it (ENVELOPE.md §12). It
/// accepts only the plain form this app sends: one baseline frame, one scan, no metadata.
public enum ChatJPEG {
    /// The picture's size in pixels, or nil when the bytes are anything but that plain form.
    public static func check(_ data: Data) -> (width: Int, height: Int)? {
        let bytes = [UInt8](data)
        guard bytes.count >= 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
        var position = 2
        var size: (width: Int, height: Int)?
        var components: [UInt8] = []
        while true {
            guard bytes.count - position >= 4, bytes[position] == 0xFF else { return nil }
            let marker = bytes[position + 1]
            let length = Int(bytes[position + 2]) << 8 | Int(bytes[position + 3])
            guard length >= 2, bytes.count - position - 2 >= length else { return nil }
            let segment = Array(bytes[(position + 4)..<(position + 2 + length)])
            position += 2 + length
            switch marker {
            case 0xDB:
                guard areQuantizationTables(segment) else { return nil }
            case 0xC4:
                guard areHuffmanTables(segment) else { return nil }
            case 0xDD:  // DRI, one number
                guard segment.count == 2 else { return nil }
            case 0xC0:  // SOF0
                guard size == nil, let frame = frame(segment) else { return nil }
                size = (frame.width, frame.height)
                components = frame.components
            case 0xDA:  // SOS
                guard let size, isWholeScan(segment, of: components), entropyEndsFile(bytes, from: position)
                else { return nil }
                return size
            default:
                return nil
            }
        }
    }

    /// `data` without its application segments and comments, which can hold a place, a time or a name.
    /// Nil when what is left is not the plain form `check` accepts.
    public static func stripped(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return nil }
        var out = Array(bytes[..<2])
        var position = 2
        while bytes.count - position >= 4, bytes[position] == 0xFF {
            let marker = bytes[position + 1]
            let end = position + 2 + (Int(bytes[position + 2]) << 8 | Int(bytes[position + 3]))
            if marker == 0xDA || end > bytes.count { break }
            if !(0xE0...0xEF).contains(marker) && marker != 0xFE { out += bytes[position..<end] }
            position = end
        }
        let plain = Data(out + bytes[position...])
        return check(plain) == nil ? nil : plain
    }

    private static func frame(_ s: [UInt8]) -> (width: Int, height: Int, components: [UInt8])? {
        guard s.count >= 6, s[0] == 8, s[5] == 1 || s[5] == 3, s.count == 6 + 3 * Int(s[5]) else { return nil }
        let height = Int(s[1]) << 8 | Int(s[2])
        let width = Int(s[3]) << 8 | Int(s[4])
        guard (1...ChatPicture.maxSide).contains(width), (1...ChatPicture.maxSide).contains(height) else { return nil }
        let ids = (0..<Int(s[5])).map { s[6 + 3 * $0] }
        let samplingIsPlain = (0..<Int(s[5])).allSatisfy { index in
            let sampling = s[7 + 3 * index]
            return (1...2).contains(sampling >> 4) && (1...2).contains(sampling & 0x0F) && s[8 + 3 * index] <= 3
        }
        guard samplingIsPlain, Set(ids).count == ids.count else { return nil }
        return (width, height, ids)
    }

    /// One or more 8-bit tables of 64 values, each after its number.
    private static func areQuantizationTables(_ s: [UInt8]) -> Bool {
        !s.isEmpty && s.count % 65 == 0 && stride(from: 0, to: s.count, by: 65).allSatisfy {
                s[$0] <= 3 && !s[($0 + 1)...($0 + 64)].contains(0)
            }
    }

    /// One or more baseline tables: class and number, how many codes there are of each length, and a
    /// value for each code. The codes must leave room, because the one of all ones is reserved.
    private static func areHuffmanTables(_ s: [UInt8]) -> Bool {
        var position = 0
        repeat {
            guard s.count - position >= 17, s[position] >> 4 <= 1, s[position] & 0x0F <= 1 else { return false }
            let counts = s[(position + 1)...(position + 16)].map(Int.init)
            let codes = counts.reduce(0, +)
            var room = 1
            for count in counts {
                room = 2 * room - count
                if room <= 0 { return false }
            }
            position += 17 + codes
            guard (1...256).contains(codes), position <= s.count else { return false }
        } while position < s.count
        return true
    }

    /// One scan with every component of the frame, in order, over the full baseline spectrum.
    private static func isWholeScan(_ s: [UInt8], of components: [UInt8]) -> Bool {
        let count = components.count
        guard count > 0, s.count == 4 + 2 * count, Int(s[0]) == count else { return false }
        return (0..<count).allSatisfy { s[1 + 2 * $0] == components[$0] && s[2 + 2 * $0] & 0xEE == 0 }
            && s[1 + 2 * count] == 0 && s[2 + 2 * count] == 63 && s[3 + 2 * count] == 0
    }

    /// Entropy-coded data with only stuffed bytes and restart markers, then the end marker as the
    /// last two bytes of the file.
    private static func entropyEndsFile(_ bytes: [UInt8], from start: Int) -> Bool {
        var position = start
        while position < bytes.count {
            guard bytes[position] == 0xFF else {
                position += 1
                continue
            }
            guard position + 1 < bytes.count else { return false }
            let next = bytes[position + 1]
            if next == 0xD9 { return position > start && position + 2 == bytes.count }
            guard next == 0 || (0xD0...0xD7).contains(next) else { return false }
            position += 2
        }
        return false
    }
}
