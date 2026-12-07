import Foundation
import NIOCore

/// Wire-level constants and helpers for Wired 1.1 (Zanka Software RFC 2).
public enum Wired {
    public static let EOT: UInt8 = 0x04
    public static let FS: UInt8 = 0x1C
    public static let GS: UInt8 = 0x1D
    public static let RS: UInt8 = 0x1E
    public static let SP: UInt8 = 0x20

    public static let fs = "\u{1C}"
    public static let gs = "\u{1D}"
    public static let rs = "\u{1E}"

    public static let protocolVersion = "1.1"
    public static let publicChat: UInt32 = 1
    /// RFC 2 §4.2: the "Wired checksum" covers the first megabyte of a file.
    public static let checksumLength = 1_048_576
    /// The longest command accepted, in bytes. This is the original server's
    /// limit; a client's icon image is the largest field in normal use.
    public static let maximumCommandLength = 262_144
    /// Suffix the original wired server used for partially uploaded files.
    public static let partialSuffix = ".WiredTransfer"
}

/// A command sent from a client: `name [SP argument] EOT`, where the argument is
/// a list of fields separated by FS.
struct Command {
    let name: String
    let fields: [String]

    subscript(index: Int) -> String {
        index < fields.count ? fields[index] : ""
    }

    func id(_ index: Int) -> UInt32? {
        UInt32(self[index].trimmingCharacters(in: .whitespaces))
    }

    func int64(_ index: Int) -> Int64? {
        Int64(self[index].trimmingCharacters(in: .whitespaces))
    }

    /// Parses one EOT-delimited frame (the EOT itself already removed).
    init?(frame: ByteBuffer) {
        guard var bytes = frame.getBytes(at: frame.readerIndex, length: frame.readableBytes) else { return nil }
        // Be tolerant of clients that add CR/LF before the terminator.
        while let last = bytes.last, last == 0x0A || last == 0x0D { bytes.removeLast() }
        guard !bytes.isEmpty else { return nil }

        if let space = bytes.firstIndex(of: Wired.SP) {
            name = String(decoding: bytes[..<space], as: UTF8.self).uppercased()
            let argument = bytes[(space + 1)...]
            fields = argument.split(separator: Wired.FS, omittingEmptySubsequences: false)
                .map { String(decoding: $0, as: UTF8.self) }
        } else {
            name = String(decoding: bytes, as: UTF8.self).uppercased()
            fields = []
        }
    }
}

/// Server → client message identifiers (RFC 2 §7).
enum Msg: Int {
    case serverInfo = 200, loginSucceeded = 201, pingReply = 202, serverBanner = 203
    case chat = 300, actionChat = 301, clientJoin = 302, clientLeave = 303, statusChange = 304
    case privateMessage = 305, clientKicked = 306, clientBanned = 307, clientInfo = 308
    case broadcast = 309, userList = 310, userListDone = 311
    case news = 320, newsDone = 321, newsPosted = 322
    case privateChatCreated = 330, privateChatInvitation = 331, privateChatDeclined = 332
    case clientImageChange = 340, chatTopic = 341
    case transferReady = 400, transferQueued = 401, fileInfo = 402
    case fileListing = 410, fileListingDone = 411, searchListing = 420, searchListingDone = 421
    case commandFailed = 500, commandNotRecognized = 501, commandNotImplemented = 502, syntaxError = 503
    case loginFailed = 510, banned = 511, clientNotFound = 512, accountNotFound = 513
    case accountExists = 514, cannotBeDisconnected = 515, permissionDenied = 516
    case fileNotFound = 520, fileExists = 521, checksumMismatch = 522, queueLimitExceeded = 523
    case userSpecification = 600, groupSpecification = 601, privilegesSpecification = 602
    case userListing = 610, userListingDone = 611, groupListing = 620, groupListingDone = 621

    /// Fixed text for the error messages, which carry a human readable string.
    var errorText: String? {
        switch self {
        case .commandFailed: return "Command Failed"
        case .commandNotRecognized: return "Command Not Recognized"
        case .commandNotImplemented: return "Command Not Implemented"
        case .syntaxError: return "Syntax Error"
        case .loginFailed: return "Login Failed"
        case .banned: return "Banned"
        case .clientNotFound: return "Client Not Found"
        case .accountNotFound: return "Account Not Found"
        case .accountExists: return "Account Exists"
        case .cannotBeDisconnected: return "Cannot Be Disconnected"
        case .permissionDenied: return "Permission Denied"
        case .fileNotFound: return "File or Directory Not Found"
        case .fileExists: return "File or Directory Exists"
        case .checksumMismatch: return "Checksum Mismatch"
        case .queueLimitExceeded: return "Queue Limit Exceeded"
        default: return nil
        }
    }
}

/// Thrown by command handlers to short-circuit with a 5xx error message.
struct WiredError: Error {
    let message: Msg
    init(_ message: Msg) { self.message = message }
}

enum Encode {
    static func message(_ msg: Msg, _ fields: [String], allocator: ByteBufferAllocator) -> ByteBuffer {
        var buffer = allocator.buffer(capacity: 64 + fields.reduce(0) { $0 + $1.utf8.count + 1 })
        buffer.writeString(String(msg.rawValue))
        if !fields.isEmpty {
            buffer.writeInteger(Wired.SP)
            for (i, field) in fields.enumerated() {
                if i > 0 { buffer.writeInteger(Wired.FS) }
                buffer.writeString(field)
            }
        }
        buffer.writeInteger(Wired.EOT)
        return buffer
    }

    static func bool(_ value: Bool) -> String { value ? "1" : "0" }
}

/// RFC 3339 / ISO 8601 date-time strings with a numeric offset (RFC 2 §2.8).
enum WiredDate {
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let lock = NSLock()

    /// The offset is always written as "+hh:mm", the way the original server
    /// writes it. The formatter would write "Z" for UTC, which RFC 2 allows
    /// but no client has seen from a server, and an offset with seconds for
    /// dates from before a place had a time zone, which it doesn't allow.
    static func string(_ date: Date, timeZone: TimeZone = .current) -> String {
        lock.lock(); defer { lock.unlock() }
        formatter.timeZone = timeZone
        let dateAndTime = formatter.string(from: date).prefix("yyyy-MM-ddTHH:mm:ss".count)
        let offset = timeZone.secondsFromGMT(for: date)
        return dateAndTime + String(format: "%@%02d:%02d", offset < 0 ? "-" : "+", abs(offset) / 3600, abs(offset) % 3600 / 60)
    }

    static func date(_ string: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return formatter.date(from: string)
    }
}

/// Splits an incoming byte stream into EOT-terminated frames.
final class EOTFrameDecoder: ByteToMessageDecoder {
    typealias InboundOut = ByteBuffer
    let maximumFrameLength: Int

    init(maximumFrameLength: Int) {
        self.maximumFrameLength = maximumFrameLength
    }

    func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        let view = buffer.readableBytesView
        guard let index = view.firstIndex(of: Wired.EOT) else {
            if buffer.readableBytes > maximumFrameLength { throw FrameTooLong() }
            return .needMoreData
        }
        let length = index - view.startIndex
        if length > maximumFrameLength { throw FrameTooLong() }
        let frame = buffer.readSlice(length: length)!
        buffer.moveReaderIndex(forwardBy: 1)
        context.fireChannelRead(wrapInboundOut(frame))
        return .continue
    }

    struct FrameTooLong: Error {}
}
