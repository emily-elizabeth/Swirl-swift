#if canImport(SwiftUI)
import AppKit
import SwiftUI
import SwirlKit

enum SidebarItem: Hashable {
    case chat(UInt32)
    case messages
    case news
    case files
    case transfers
    case accounts
}

struct AlertMessage: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

struct UserInfoItem: Identifiable {
    let id = UUID()
    let info: UserInfo
}

/// Settings shared by every window, stored in UserDefaults.
enum Preferences {
    static let nickKey = "nick"
    static let statusKey = "status"
    static let iconKey = "iconImage"
    static let downloadsKey = "downloadsPath"

    static var defaultNick: String {
        let full = NSFullUserName()
        return full.isEmpty ? "Swirl User" : full
    }

    static var nick: String {
        let v = UserDefaults.standard.string(forKey: nickKey) ?? ""
        return v.isEmpty ? defaultNick : v
    }

    static var status: String { UserDefaults.standard.string(forKey: statusKey) ?? "" }

    static var image: Data? {
        let d = UserDefaults.standard.data(forKey: iconKey)
        return (d?.isEmpty ?? true) ? nil : d
    }

    static var defaultDownloads: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
    }

    static var downloadsFolder: URL {
        let path = UserDefaults.standard.string(forKey: downloadsKey) ?? ""
        return path.isEmpty ? defaultDownloads : URL(fileURLWithPath: path)
    }
}

/// Wraps a WiredSession for SwiftUI. Everything happens on the main queue.
final class SessionModel: ObservableObject {
    let session: WiredSession

    @Published var selection: SidebarItem? = .chat(1)
    @Published var selectedConversation: UInt32?
    @Published var alert: AlertMessage?
    @Published var invitation: Invitation?
    @Published var userInfo: UserInfoItem?
    /// Set by the Bookmarks menu (or the toolbar) to ask the window for a bookmark name.
    @Published var addBookmarkRequested = false
    /// The bookmark the connect screen has selected, if any.
    @Published var selectedBookmark: UUID?

    /// What the last connection used, for "Add Bookmark".
    private(set) var lastAddress = ""
    private(set) var lastLogin = ""
    private(set) var lastPassword = ""

    private var defaultsObserver: NSObjectProtocol?
    /// A transfer has finished and the sound for that hasn't played yet.
    private var transferSoundDue = false

    init() {
        session = WiredSession(
            identity: .init(nick: Preferences.nick, status: Preferences.status, icon: 0, image: Preferences.image),
            downloadsFolder: Preferences.downloadsFolder
        )
        session.onChange = { [weak self] in
            self?.objectWillChange.send()
            self?.playTransferSoundIfDue()
        }
        session.onEvent = { [weak self] event in self?.handle(event) }
        // Settings edits apply to open connections straight away.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.applyPreferences() }
    }

    deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
    }

    private func applyPreferences() {
        session.downloadsFolder = Preferences.downloadsFolder
        let nick = Preferences.nick, status = Preferences.status, image = Preferences.image
        if nick != session.identity.nick { session.setNick(nick) }
        if status != session.identity.status { session.setStatus(status) }
        if image != session.identity.image { session.setImage(image) }
    }

    var canConnectHere: Bool {
        session.status != .connected && session.status != .connecting
    }

    func connect(to bookmark: Bookmark) {
        selectedBookmark = bookmark.id
        UserDefaults.standard.set(bookmark.address, forKey: "lastAddress")
        UserDefaults.standard.set(bookmark.login, forKey: "lastLogin")
        connect(address: bookmark.address, login: bookmark.login,
                password: BookmarkStore.shared.password(for: bookmark.id)) { _ in }
    }

    func connect(address: String, login: String, password: String, completion: @escaping (Bool) -> Void) {
        lastAddress = address
        lastLogin = login
        lastPassword = password
        session.identity = .init(nick: Preferences.nick, status: Preferences.status, icon: 0, image: Preferences.image)
        session.downloadsFolder = Preferences.downloadsFolder
        forgetConnection()
        session.connect(address: address, login: login, password: password) { [weak self] result in
            if case .success = result { self?.selection = .chat(1) }
            completion((try? result.get()) != nil)
        }
    }

    private func handle(_ event: SessionEvent) {
        switch event {
        case .connected:
            SoundEvent.connected.play()
        case .userJoined:
            SoundEvent.userJoined.play()
        case .userLeft:
            SoundEvent.userLeft.play()
        case .chat:
            SoundEvent.chat.play()
        case .privateMessage(let from, _, _):
            if !(selection == .messages && selectedConversation == from) {
                SoundEvent.privateMessage.play()
            }
        case .newsPosted:
            SoundEvent.newsPosted.play()
        case .transferFinished:
            // Played from `onChange`, which follows every change to a transfer.
            transferSoundDue = true
        case .broadcast(let nick, let text):
            alert = AlertMessage(title: "Broadcast from \(nick)", message: text)
        case .invitation(let invitation):
            self.invitation = invitation
        case .error(let text):
            alert = AlertMessage(title: "Server Error", message: text)
        case .kicked(let by, let reason, let banned):
            alert = AlertMessage(title: banned ? "You were banned" : "You were kicked",
                                 message: "By \(by)" + (reason.isEmpty ? "." : ": \(reason)"))
        case .disconnected(let reason):
            forgetConnection()
            if alert == nil {
                alert = AlertMessage(title: "Disconnected", message: reason ?? "The server closed the connection.")
            }
        }
    }

    /// One sound for a folder or a batch of files: it waits until none of them
    /// is under way any more, however the last one ends.
    private func playTransferSoundIfDue() {
        guard transferSoundDue, !session.transfers.contains(where: { $0.state.isActive }) else { return }
        transferSoundDue = false
        SoundEvent.transferFinished.play()
    }

    /// Drops what refers to users and chats of a connection that is over.
    private func forgetConnection() {
        selectedConversation = nil
        invitation = nil
        userInfo = nil
    }

    // MARK: Actions used by several views

    func openConversation(with userID: UInt32) {
        session.openConversation(with: userID)
        selectedConversation = userID
        selection = .messages
    }

    func showInfo(_ userID: UInt32) {
        session.getInfo(userID) { [weak self] info in
            self?.userInfo = UserInfoItem(info: info)
        }
    }

    func accept(_ invitation: Invitation) {
        session.accept(invitation)
        self.invitation = nil
        selection = .chat(invitation.chat)
    }

    func decline(_ invitation: Invitation) {
        session.decline(invitation)
        self.invitation = nil
    }
}

// MARK: - Shared helpers

enum Format {
    static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    static let dateTime: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    static func date(_ date: Date?) -> String {
        date.map { dateTime.string(from: $0) } ?? "—"
    }

    static func duration(since date: Date?) -> String {
        guard let date else { return "—" }
        let f = DateComponentsFormatter()
        f.unitsStyle = .abbreviated
        f.maximumUnitCount = 2
        return f.string(from: date, to: Date()) ?? "—"
    }

    /// Turns URLs in chat text into clickable links.
    static func linkified(_ text: String) -> AttributedString {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return AttributedString(text)
        }
        let ns = text as NSString
        var result = AttributedString()
        var cursor = 0
        for match in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard let url = match.url, match.range.location >= cursor else { continue }
            if match.range.location > cursor {
                result += AttributedString(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            }
            var link = AttributedString(ns.substring(with: match.range))
            link.link = url
            result += link
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            result += AttributedString(ns.substring(from: cursor))
        }
        return result
    }
}

/// A user's custom image, or a generic person symbol.
struct UserIcon: View {
    let data: Data?
    var size: CGFloat = 24

    var body: some View {
        if let data, let image = NSImage(data: data) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size / 5))
        } else {
            Image(systemName: "person.crop.circle.fill")
                .resizable()
                .foregroundColor(.secondary)
                .frame(width: size, height: size)
        }
    }
}

enum IconImage {
    /// Scales an image file down to the 32×32 PNG Wired clients expect.
    static func png(from url: URL, side: Int = 32) -> Data? {
        guard let image = NSImage(contentsOf: url),
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        // Fit, centred, preserving aspect ratio.
        let s = image.size
        let scale = CGFloat(side) / max(s.width, s.height, 1)
        let w = s.width * scale, h = s.height * scale
        image.draw(in: NSRect(x: (CGFloat(side) - w) / 2, y: (CGFloat(side) - h) / 2, width: w, height: h),
                   from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}

// MARK: - Chat text font

enum ChatTextFont {
    static let nameKey = "chatFontName"
    static let sizeKey = "chatFontSize"
    static let defaultSize = 13.0
    static let sizes = 9.0...36.0

    /// "" means the system font.
    static func font(name: String, size: Double) -> Font {
        let clamped = min(max(size, sizes.lowerBound), sizes.upperBound)
        return name.isEmpty ? .system(size: clamped) : .custom(name, size: clamped)
    }

    static var families: [String] { NSFontManager.shared.availableFontFamilies }
}

/// Applies the chat font from Settings (used for chat, private messages and news).
struct ChatFontModifier: ViewModifier {
    @AppStorage(ChatTextFont.nameKey) private var name = ""
    @AppStorage(ChatTextFont.sizeKey) private var size = ChatTextFont.defaultSize
    var scale: Double = 1

    func body(content: Content) -> some View {
        content.font(ChatTextFont.font(name: name, size: size * scale))
    }
}

extension View {
    func chatFont(scale: Double = 1) -> some View {
        modifier(ChatFontModifier(scale: scale))
    }
}

/// View > Bigger Text / Smaller Text / Actual Size.
struct TextSizeCommands: View {
    @AppStorage(ChatTextFont.sizeKey) private var size = ChatTextFont.defaultSize

    var body: some View {
        Button("Bigger Text") { size = min(ChatTextFont.sizes.upperBound, size.rounded() + 1) }
            .keyboardShortcut("=", modifiers: .command)
        Button("Smaller Text") { size = max(ChatTextFont.sizes.lowerBound, size.rounded() - 1) }
            .keyboardShortcut("-", modifiers: .command)
        Button("Actual Size") { size = ChatTextFont.defaultSize }
            .keyboardShortcut("0", modifiers: .command)
        Divider()
    }
}

extension FileItem {
    var modifiedSort: Date { modified ?? .distantPast }

    var symbolName: String {
        switch kind {
        case .file: return "doc"
        case .directory: return "folder"
        case .uploads: return "folder.badge.plus"
        case .dropBox: return "tray.and.arrow.down"
        }
    }

    var sizeText: String {
        kind.isFolder ? "\(size) item\(size == 1 ? "" : "s")" : Format.bytes(size)
    }
}
#endif
