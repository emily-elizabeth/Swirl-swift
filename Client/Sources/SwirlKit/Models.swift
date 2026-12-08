import Foundation

public struct ServerInfo: Equatable {
    public var appVersion: String
    public var protocolVersion: String
    public var name: String
    public var description: String
    public var startTime: Date?
    public var filesCount: Int
    public var filesSize: Int64
}

public struct User: Identifiable, Equatable {
    public let id: UInt32
    public var idle: Bool
    public var admin: Bool
    public var icon: Int
    public var nick: String
    public var login: String
    public var ip: String
    public var host: String
    public var status: String
    public var image: Data?

    init(message m: WiredMessage) {
        // 302 / 310: chat, user, idle, admin, icon, nick, login, ip, host, status, image
        id = m.id(1)
        idle = m.bool(2)
        admin = m.bool(3)
        icon = m.int(4)
        nick = m[5]
        login = m[6]
        ip = m[7]
        host = m[8]
        status = m[9]
        image = m[10].isEmpty ? nil : Data(base64Encoded: m[10], options: .ignoreUnknownCharacters)
    }
}

public struct ChatLine: Identifiable, Equatable {
    public enum Kind: Equatable {
        case say(nick: String, userID: UInt32)
        case action(nick: String, userID: UInt32)
        case event
        case broadcast(nick: String)
    }
    public let id = UUID()
    public let date: Date
    public let kind: Kind
    public let text: String
}

public struct Topic: Equatable {
    public var nick: String
    public var login: String
    public var date: Date?
    public var text: String
}

public struct ChatRoom: Identifiable, Equatable {
    public let id: UInt32
    public var users: [User] = []
    public var lines: [ChatLine] = []
    public var topic: Topic?
    public var unread = 0

    public var isPublic: Bool { id == Wired.publicChat }

    public func user(_ id: UInt32) -> User? { users.first { $0.id == id } }
}

public struct NewsPost: Identifiable, Equatable {
    public let id = UUID()
    public var nick: String
    public var date: Date?
    public var text: String
}

public struct PrivateMessage: Identifiable, Equatable {
    public let id = UUID()
    public let date: Date
    public let incoming: Bool
    public let text: String
}

/// A private-message thread with one user.
public struct Conversation: Identifiable, Equatable {
    /// The other user's id. Ids only hold for one connection, so after a
    /// reconnect a thread that was kept gets an id no user has.
    public internal(set) var id: UInt32
    public var nick: String
    public var messages: [PrivateMessage] = []
    public var unread = 0
}

public struct Invitation: Identifiable, Equatable {
    public var id: UInt32 { chat }
    public let chat: UInt32
    public let fromUser: UInt32
    public let fromNick: String
}

public enum FileKind: Int, Equatable {
    case file = 0, directory, uploads, dropBox

    public var isFolder: Bool { self != .file }

    public var label: String {
        switch self {
        case .file: return "File"
        case .directory: return "Folder"
        case .uploads: return "Uploads Folder"
        case .dropBox: return "Drop Box"
        }
    }
}

public struct FileItem: Identifiable, Equatable, Hashable {
    public var id: String { path }
    public let path: String
    public let kind: FileKind
    /// Bytes for files, number of items for folders.
    public let size: Int64
    public let created: Date?
    public let modified: Date?

    public var name: String { WiredPath.name(path) }

    /// Nil when the path isn't one a file or folder can have (see `WiredPath.isItemPath`).
    init?(message m: WiredMessage) {
        guard WiredPath.isItemPath(m[0]) else { return nil }
        path = m[0]
        kind = FileKind(rawValue: m.int(1)) ?? .file
        size = m.int64(2)
        created = m.date(3)
        modified = m.date(4)
    }
}

public struct DirectoryListing: Equatable {
    public var items: [FileItem] = []
    public var freeSpace: Int64 = 0
    public var loading = true
}

public struct FileInfo: Equatable {
    public let path: String
    public let kind: FileKind
    public let size: Int64
    public let created: Date?
    public let modified: Date?
    public let checksum: String
    public let comment: String
}

public struct TransferStatus: Equatable {
    public let path: String
    public let transferred: Int64
    public let size: Int64
    public let speed: Int
}

public struct UserInfo: Equatable {
    public let id: UInt32
    public let idle: Bool
    public let admin: Bool
    public let icon: Int
    public let nick: String
    public let login: String
    public let ip: String
    public let host: String
    public let clientVersion: String
    public let cipherName: String
    public let cipherBits: Int
    public let loginTime: Date?
    public let idleTime: Date?
    public let downloads: [TransferStatus]
    public let uploads: [TransferStatus]
    public let status: String
    public let image: Data?

    init(message m: WiredMessage) {
        func transfers(_ field: String) -> [TransferStatus] {
            field.split(separator: Character(Wired.gs)).compactMap { record in
                let p = record.split(separator: Character(Wired.rs), omittingEmptySubsequences: false).map(String.init)
                guard p.count >= 4 else { return nil }
                return TransferStatus(path: p[0], transferred: Int64(p[1]) ?? 0, size: Int64(p[2]) ?? 0, speed: Int(p[3]) ?? 0)
            }
        }
        id = m.id(0); idle = m.bool(1); admin = m.bool(2); icon = m.int(3)
        nick = m[4]; login = m[5]; ip = m[6]; host = m[7]
        clientVersion = m[8]; cipherName = m[9]; cipherBits = m.int(10)
        loginTime = m.date(11); idleTime = m.date(12)
        downloads = transfers(m[13]); uploads = transfers(m[14])
        status = m[15]
        image = m[16].isEmpty ? nil : Data(base64Encoded: m[16], options: .ignoreUnknownCharacters)
    }
}

/// The privilege mask, RFC 2 §2.9, in wire order.
public struct Privileges: Equatable {
    public enum Key: Int, CaseIterable, Identifiable {
        case getUserInfo, broadcast, postNews, clearNews, download, upload, uploadAnywhere,
             createFolders, alterFiles, deleteFiles, viewDropboxes, createAccounts, editAccounts,
             deleteAccounts, elevatePrivileges, kickUsers, banUsers, cannotBeKicked,
             downloadSpeed, uploadSpeed, downloadLimit, uploadLimit, changeTopic

        public var id: Int { rawValue }

        public var isNumeric: Bool {
            switch self {
            case .downloadSpeed, .uploadSpeed, .downloadLimit, .uploadLimit: return true
            default: return false
            }
        }

        public var label: String {
            switch self {
            case .getUserInfo: return "Get user info"
            case .broadcast: return "Broadcast"
            case .postNews: return "Post news"
            case .clearNews: return "Clear news"
            case .download: return "Download"
            case .upload: return "Upload"
            case .uploadAnywhere: return "Upload anywhere"
            case .createFolders: return "Create folders"
            case .alterFiles: return "Move & change files"
            case .deleteFiles: return "Delete files"
            case .viewDropboxes: return "View drop boxes"
            case .createAccounts: return "Create accounts"
            case .editAccounts: return "Edit accounts"
            case .deleteAccounts: return "Delete accounts"
            case .elevatePrivileges: return "Elevate privileges"
            case .kickUsers: return "Kick users"
            case .banUsers: return "Ban users"
            case .cannotBeKicked: return "Cannot be kicked"
            case .downloadSpeed: return "Download speed (bytes/s, 0 = no limit)"
            case .uploadSpeed: return "Upload speed (bytes/s, 0 = no limit)"
            case .downloadLimit: return "Downloads at once (0 = no limit)"
            case .uploadLimit: return "Uploads at once (0 = no limit)"
            case .changeTopic: return "Change topic"
            }
        }
    }

    public var values: [Int]

    public init(values: [Int] = []) {
        var v = Array(values.prefix(Key.allCases.count))
        while v.count < Key.allCases.count { v.append(0) }
        self.values = v
    }

    init<S: Sequence>(fields: S) where S.Element == String {
        self.init(values: fields.map { Int($0) ?? 0 })
    }

    public subscript(key: Key) -> Int {
        get { values[key.rawValue] }
        set { values[key.rawValue] = newValue }
    }

    public func has(_ key: Key) -> Bool { values[key.rawValue] != 0 }

    var fields: [String] { values.map(String.init) }
}

/// A user or group account as read from / sent to the server.
public struct AccountSpec: Equatable {
    public var name: String
    /// SHA-1 hex as stored on the server. Groups have none.
    public var password: String
    public var group: String
    public var privileges: Privileges
    public let isGroup: Bool

    public init(name: String, password: String = "", group: String = "", privileges: Privileges = Privileges(), isGroup: Bool) {
        self.name = name
        self.password = password
        self.group = group
        self.privileges = privileges
        self.isGroup = isGroup
    }
}

public struct TransferItem: Identifiable, Equatable {
    public enum Kind: Equatable { case download, upload }
    public enum State: Equatable {
        case preparing
        case queued(position: Int)
        case connecting
        case running
        case finished
        case failed(String)
        case cancelled

        public var isActive: Bool {
            switch self {
            case .preparing, .queued, .connecting, .running: return true
            default: return false
            }
        }
    }

    public let id: UUID
    public let kind: Kind
    public let remotePath: String
    /// Downloads: where the finished file goes. Uploads: the source file.
    public var localURL: URL
    public var size: Int64
    public var offset: Int64 = 0
    public var transferred: Int64 = 0
    public var speed: Double = 0
    public var state: State = .preparing

    public var name: String { WiredPath.name(remotePath) }

    public var progress: Double {
        size > 0 ? min(1, Double(transferred) / Double(size)) : (state == .finished ? 1 : 0)
    }
}

/// What happened, for a UI that tells the user about it (with a dialog, a
/// sound, …). The state these belong to is already up to date when they
/// are sent.
public enum SessionEvent {
    /// Logged in, the first time and after each reconnect.
    case connected
    /// Someone else came into a chat; `room` is 1 when they logged in to the server.
    case userJoined(room: UInt32, nick: String)
    /// Someone else left a chat, or the server when `room` is 1 (also when kicked or banned).
    case userLeft(room: UInt32, nick: String)
    /// A line someone else wrote in a chat.
    case chat(room: UInt32, from: UInt32, nick: String, text: String)
    case privateMessage(from: UInt32, nick: String, text: String)
    case broadcast(nick: String, text: String)
    case invitation(Invitation)
    /// A post that was added to the news while connected.
    case newsPosted(NewsPost)
    case transferFinished(TransferItem)
    case error(String)
    case kicked(by: String, reason: String, banned: Bool)
    case disconnected(String?)
}

public enum ConnectionStatus: Equatable {
    case disconnected
    case connecting
    case connected
    /// The connection dropped; the next attempt is at the given time (or now, if it's past).
    case reconnecting(at: Date)
    case failed(String)
}
