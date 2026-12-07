import Foundation
import NIOCore

/// One connected control connection. All state is only touched on the
/// server's event loop.
final class Client {
    let id: UInt32
    let channel: Channel
    let ip: String
    var host: String

    var nick = ""
    var login = ""
    var icon = 0
    var status = ""
    var image = ""
    var clientVersion = ""
    var cipherName = ""
    var cipherBits = 0

    var account: UserAccount?
    var privileges = Privileges.none
    var saidHello = false
    var loggedIn = false
    var idle = false
    let connectTime = Date()
    var loginTime = Date()
    var lastActive = Date()

    init(id: UInt32, channel: Channel, ip: String) {
        self.id = id
        self.channel = channel
        self.ip = ip
        self.host = ip
    }

    var admin: Bool { privileges.has(.kickUsers) || privileges.has(.banUsers) }

    // MARK: Sending

    /// An estimate of the memory held by what is waiting to go out to this
    /// client: the bytes of each message, plus `costOfOneFlush` for each
    /// flush. Replies sent with `reply(_:)` aren't counted.
    private var backlog = 0
    /// Set once the backlog was too large and the connection is being closed.
    private var overrun = false
    private var flushScheduled = false
    /// Inside `reply(_:)`: the bytes written since the last flush, else nil.
    private var unflushed: Int?

    /// With a larger backlog than this, the client isn't keeping up with what
    /// is sent to it, and is disconnected.
    static let maximumBacklog = 32 * 1024 * 1024
    /// The TLS handler puts what is flushed together into one output buffer
    /// of at least this size, which stays until the connection has taken it.
    private static let costOfOneFlush = 16 * 1024
    /// A long reply is flushed in pieces of about this size. The TLS handler
    /// never gives back the room its output buffer once grew to, so one
    /// flush for a whole listing would leave it that large for good.
    private static let replyFlushSize = 64 * 1024

    func send(_ msg: Msg, _ fields: [String] = []) {
        guard channel.isActive, !overrun else { return }
        let buffer = Encode.message(msg, fields, allocator: channel.allocator)
        let size = buffer.readableBytes
        if let written = unflushed {
            channel.write(buffer, promise: nil)
            unflushed = written + size
            if written + size >= Self.replyFlushSize {
                channel.flush()
                unflushed = 0
            }
            return
        }
        backlog += size
        channel.write(buffer).whenComplete { _ in self.backlog -= size }
        // One flush for everything sent to this client in the same turn of
        // the event loop, such as a burst of messages from another client.
        if !flushScheduled {
            flushScheduled = true
            channel.eventLoop.execute { self.flush() }
        }
        closeIfOverrun()
    }

    private func flush() {
        flushScheduled = false
        guard channel.isActive, !overrun else { return }
        backlog += Self.costOfOneFlush
        // An empty write completes when everything before it has gone out.
        channel.writeAndFlush(channel.allocator.buffer(capacity: 0)).whenComplete { _ in self.backlog -= Self.costOfOneFlush }
        closeIfOverrun()
    }

    private func closeIfOverrun() {
        guard backlog > Self.maximumBacklog, !overrun else { return }
        overrun = true
        Log.info("Disconnecting \(nick.isEmpty ? ip : nick): too much is waiting to be sent to it")
        channel.close(promise: nil)
    }

    /// Sends the messages of one reply to a command of this client together,
    /// with few flushes. They don't count towards the backlog: the client
    /// asked for them, and its next command isn't handled while the
    /// connection is behind with taking them (see `ControlHandler`).
    func reply(_ messages: () -> Void) {
        guard unflushed == nil else { return messages() }
        unflushed = 0
        messages()
        unflushed = nil
        channel.flush()
    }

    // MARK: Work off the event loop

    /// How many commands of this client are being worked on off the event
    /// loop. Until they are done its next commands wait, so that replies
    /// come in the order of the commands and work can't pile up.
    private var workInProgress = 0
    var isBusy: Bool { workInProgress > 0 }
    /// Called when `isBusy` may have changed.
    var onWorkChange: (() -> Void)?

    func beginWork() {
        workInProgress += 1
        onWorkChange?()
    }

    func endWork() {
        workInProgress -= 1
        onWorkChange?()
    }

    func sendError(_ msg: Msg) {
        send(msg, msg.errorText.map { [$0] } ?? [])
    }

    /// Fields shared by 302 Client Join and 310 User List.
    func userListFields(chat: UInt32) -> [String] {
        [String(chat), String(id), Encode.bool(idle), Encode.bool(admin), String(icon),
         nick, login, ip, host, status, image]
    }

    var statusFields: [String] {
        [String(id), Encode.bool(idle), Encode.bool(admin), String(icon), nick, status]
    }
}

struct ChatTopic {
    var nick: String
    var login: String
    var ip: String
    var time: Date
    var topic: String

    func fields(chat: UInt32) -> [String] {
        [String(chat), nick, login, ip, WiredDate.string(time), topic]
    }
}

final class Chat {
    let id: UInt32
    /// Members in join order.
    var members: [Client] = []
    var invited: Set<UInt32> = []
    var topic: ChatTopic?

    init(id: UInt32) { self.id = id }

    func contains(_ client: Client) -> Bool { members.contains { $0 === client } }

    func remove(_ client: Client) { members.removeAll { $0 === client } }

    func broadcast(_ msg: Msg, _ fields: [String], except: Client? = nil) {
        for member in members where member !== except { member.send(msg, fields) }
    }
}

struct NewsPost: Codable {
    var nick: String
    var date: Date
    var post: String

    var fields: [String] { [nick, WiredDate.string(date), post] }
}

final class NewsStore {
    let url: URL
    let limit: Int
    private(set) var posts: [NewsPost] = []

    init(url: URL, limit: Int) {
        self.url = url
        self.limit = limit
    }

    func load() {
        guard let data = try? Data(contentsOf: url) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        posts = (try? decoder.decode([NewsPost].self, from: data)) ?? []
    }

    func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .prettyPrinted
        if let data = try? encoder.encode(posts) { try? data.write(to: url, options: .atomic) }
    }

    func add(_ post: NewsPost) {
        posts.append(post)
        if limit > 0 && posts.count > limit { posts.removeFirst(posts.count - limit) }
        save()
    }

    func clear() {
        posts.removeAll()
        save()
    }
}
