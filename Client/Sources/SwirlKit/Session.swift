import Foundation

/// A connection to one Wired 1.1 server and everything known about it.
///
/// All state is read and changed on `queue` (the main queue by default), and
/// `onChange` / `onEvent` are called there too, so a UI can observe it directly.
public final class WiredSession {
    public let queue: DispatchQueue

    /// Called (coalesced) whenever any published state changes.
    public var onChange: (() -> Void)?
    /// Called for what a UI may tell the user about; see `SessionEvent`.
    public var onEvent: ((SessionEvent) -> Void)?

    public struct Identity: Equatable {
        public var nick: String
        public var status: String
        public var icon: Int
        public var image: Data?

        public init(nick: String, status: String = "", icon: Int = 0, image: Data? = nil) {
            self.nick = nick
            self.status = status
            self.icon = icon
            self.image = image
        }
    }

    public var identity: Identity
    public var downloadsFolder: URL
    /// The room the user is looking at; other rooms count unread lines.
    public var activeRoom: UInt32?
    public var activeConversation: UInt32?

    // MARK: Published state

    public private(set) var status: ConnectionStatus = .disconnected
    public private(set) var host = ""
    public private(set) var port = Wired.defaultPort
    public private(set) var login = ""
    public private(set) var serverInfo: ServerInfo?
    public private(set) var banner: Data?
    public private(set) var myID: UInt32 = 0
    public private(set) var privileges = Privileges()
    public private(set) var rooms: [UInt32: ChatRoom] = [:]
    /// Newest first.
    public private(set) var news: [NewsPost] = []
    public private(set) var conversations: [Conversation] = []
    public private(set) var invitations: [Invitation] = []
    public private(set) var listings: [String: DirectoryListing] = [:]
    public private(set) var searchResults: [FileItem]?
    public private(set) var searching = false
    public private(set) var transfers: [TransferItem] = []
    public private(set) var userAccounts: [String] = []
    public private(set) var groupAccounts: [String] = []

    public var publicRoom: ChatRoom? { rooms[Wired.publicChat] }
    public var users: [User] { publicRoom?.users ?? [] }
    public var me: User? { publicRoom?.user(myID) }
    public var privateRooms: [ChatRoom] { rooms.values.filter { !$0.isPublic }.sorted { $0.id < $1.id } }
    public func user(_ id: UInt32) -> User? { publicRoom?.user(id) }

    // MARK: Private state

    private var connection: ControlConnection?
    private var loginCompletion: ((Result<Void, Error>) -> Void)?
    private var password = ""
    private var pendingUserLists: [UInt32: [User]] = [:]
    private var pendingNews: [NewsPost]?
    private var pendingListings: [String: [FileItem]] = [:]
    private var listCallbacks: [String: [(DirectoryListing) -> Void]] = [:]
    private var pendingSearch: [FileItem] = []
    /// SEARCH commands that haven't been answered, by a 421 or an error.
    /// Only the last one's results are shown.
    private var searchesUnderWay = 0
    /// NEWS commands whose list hasn't ended (321).
    private var newsListsUnderWay = 0
    /// News posted (322) in that time. A list replaces `news`, and may or
    /// may not have them.
    private var newsPostedMeanwhile: [NewsPost] = []
    private var statCallbacks: [String: [(Result<FileInfo, Error>) -> Void]] = [:]
    private var infoCallbacks: [UInt32: [(UserInfo) -> Void]] = [:]
    private var accountCallbacks: [String: [(Result<AccountSpec, Error>) -> Void]] = [:]
    private var pendingUserAccounts: [String] = []
    private var pendingGroupAccounts: [String] = []
    private var privateChatInvites: [UInt32?] = []
    private var quietFolders: Set<String> = []
    /// A command that was sent and whose outcome isn't known yet.
    private struct SentCommand {
        let name: String
        var key: String
        let sent = Date()
    }
    /// Wired errors don't say which command they answer, so the commands still
    /// open are kept here, oldest first, and an error goes to the first one
    /// that can produce it (see `takeCommand(failingWith:)`).
    private var unanswered: [SentCommand] = []

    private struct TransferRuntime {
        var partialURL: URL?
        /// Keeps a download's local files to itself for as long as this is around.
        var names: DownloadNames.Claim?
        /// The transfer's place among the GETs and PUTs sent, once its own
        /// is out. Until then no answer from the server can be meant for it.
        var asked: Int?
        var connection: DataConnection?
        var startDate = Date()
        var progress: ProgressAccumulator?
    }
    private var runtime: [UUID: TransferRuntime] = [:]
    private var transfersAsked = 0
    private var changeScheduled = false

    // MARK: Keepalive and reconnecting

    /// Reconnect by itself when the connection drops (not after a kick, ban or bad password).
    public var autoReconnect = true
    /// Seconds to wait after a PONG before sending the next PING. Routers forget
    /// idle connections, so a connected session pings now and then.
    var keepaliveInterval: TimeInterval = 60
    /// No PONG this long after a PING means the connection is dead.
    var pongTimeout: TimeInterval { keepaliveInterval }
    /// Waits between reconnect attempts; the last one repeats.
    var reconnectDelays: [TimeInterval] = [2, 5, 10, 30, 60, 120]
    /// A login that hasn't finished by then is given up on (the network can
    /// accept a connection and then never answer, e.g. just after waking).
    var loginTimeout: TimeInterval = 20
    public private(set) var reconnectAttempt = 0
    public var isReconnecting: Bool {
        if case .reconnecting = status { return true }
        return false
    }
    /// True while there's a server to show: connected, or briefly reconnecting.
    public var isOnline: Bool { status == .connected || isReconnecting }

    /// The pending keepalive step: the next PING, or the deadline for its PONG.
    private var keepaliveWork: DispatchWorkItem?
    private var awaitingPong = false
    private var reconnectWork: DispatchWorkItem?
    /// Set when we were kicked or banned, so the drop that follows isn't retried.
    private var removedByServer = false

    public init(identity: Identity, downloadsFolder: URL, queue: DispatchQueue = .main) {
        self.identity = identity
        self.downloadsFolder = downloadsFolder
        self.queue = queue
    }

    // MARK: Change notification

    private func changed() {
        guard !changeScheduled else { return }
        changeScheduled = true
        queue.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self else { return }
            self.changeScheduled = false
            self.onChange?()
        }
    }

    private func event(_ event: SessionEvent) {
        onEvent?(event)
    }

    // MARK: Connecting

    /// Connects and logs in. `address` may be "host" or "host:port".
    /// `completion` isn't called if `disconnect()` or another `connect` ends
    /// the attempt first.
    public func connect(address: String, login: String, password: String,
                        completion: @escaping (Result<Void, Error>) -> Void) {
        disconnect()
        // Also when there was nothing to disconnect: threads can be opened
        // and listings asked for while disconnected.
        resetState()
        let (host, port) = Self.parse(address: address)
        self.host = host
        self.port = port
        self.login = login.isEmpty ? "guest" : login
        self.password = password
        removedByServer = false
        status = .connecting
        open(completion: completion)
    }

    /// Opens the control connection and logs in with the stored address and login.
    private func open(completion: ((Result<Void, Error>) -> Void)?) {
        // A non-nil loginCompletion marks "logging in" for the handlers below.
        loginCompletion = completion ?? { _ in }
        passedOverDuringLogin = nil
        changed()

        let connection = ControlConnection(queue: queue)
        self.connection = connection
        // A connection that was given up may still deliver what it had read.
        connection.onMessage = { [weak self, weak connection] message in
            guard let self, let connection, connection === self.connection else { return }
            self.handle(message)
        }
        connection.onClose = { [weak self, weak connection] error in
            guard let self, let connection, connection === self.connection else { return }
            self.connectionClosed(error)
        }
        let host = self.host, port = self.port
        queue.asyncAfter(deadline: .now() + loginTimeout) { [weak self, weak connection] in
            guard let self, let connection, connection === self.connection, self.loginCompletion != nil else { return }
            if let answer = self.passedOverDuringLogin {
                // Something answered, but not the way a Wired server does. Trying again won't change that.
                self.failLogin("\(host):\(port) didn't complete the login. It answered: \(answer).", permanent: true)
            } else {
                self.failLogin("\(host):\(port) didn't answer.")
            }
        }
        connection.connect(host: host, port: port) { [weak self, weak connection] result in
            guard let self, let connection, connection === self.connection else { return }
            switch result {
            case .success:
                connection.send("HELLO")
            case .failure(let error):
                self.failLogin("Could not connect to \(host):\(port): \(Self.describe(error))")
            }
        }
    }

    /// Disconnects, and stops any reconnecting.
    public func disconnect() {
        guard connection != nil || isReconnecting else { return }
        stopKeepalive()
        reconnectWork?.cancel()
        reconnectWork = nil
        reconnectAttempt = 0
        if let connection {
            self.connection = nil
            connection.onClose = nil
            connection.close()
        }
        loginCompletion = nil
        resetState()
        status = .disconnected
        changed()
    }

    /// Skips the wait and tries to reconnect straight away.
    public func reconnectNow() {
        guard isReconnecting, connection == nil else { return }
        reconnectWork?.cancel()
        attemptReconnect()
    }

    static func parse(address: String) -> (String, Int) {
        var text = address.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("wired://") { text.removeFirst("wired://".count) }
        if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
        // [v6]:port, host:port, or a bare v6 address.
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            let host = String(text[text.index(after: text.startIndex)..<close])
            let rest = text[text.index(after: close)...]
            if rest.hasPrefix(":"), let port = Int(rest.dropFirst()) { return (host, port) }
            return (host, Wired.defaultPort)
        }
        // More than one colon is a bare v6 address, as in "fe80::1".
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2, let port = Int(parts[1]) { return (String(parts[0]), port) }
        return (text, Wired.defaultPort)
    }

    static func describe(_ error: Error) -> String {
        if let e = error as? ConnectionError { return e.description }
        return String(describing: error)
    }

    /// A login that didn't work. While reconnecting, network trouble just means
    /// "try again later"; a refused login (`permanent`) stops for good.
    private func failLogin(_ message: String, permanent: Bool = false) {
        let completion = loginCompletion
        loginCompletion = nil
        connection?.onClose = nil
        connection?.close()
        connection = nil
        if isReconnecting && !permanent {
            scheduleReconnect()
            return
        }
        reconnectAttempt = 0
        resetState()
        status = .failed(message)
        changed()
        completion?(.failure(ConnectionError(message)))
    }

    private func connectionClosed(_ error: Error?) {
        if loginCompletion != nil {
            failLogin("The server closed the connection" + (error.map { " (\(Self.describe($0)))" } ?? "") + ".")
            return
        }
        stopKeepalive()
        connection = nil
        let reason = error.map(Self.describe)
        if autoReconnect && !removedByServer && status == .connected {
            connectionLost(reason)
            return
        }
        resetState()
        status = .disconnected
        changed()
        event(.disconnected(reason))
    }

    /// Keeps the chat transcript and messages, drops what the server forgot, and retries.
    private func connectionLost(_ reason: String?) {
        let hadPrivateChats = rooms.keys.contains { $0 != Wired.publicChat }
        resetState(keepingPublicChat: true)
        addLine(.event, "Connection lost" + (reason.map { " (\($0))" } ?? "") + ". Reconnecting…", to: Wired.publicChat)
        if hadPrivateChats {
            addLine(.event, "Private chats ended when the connection dropped.", to: Wired.publicChat)
        }
        reconnectAttempt = 0
        status = .reconnecting(at: Date())
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        reconnectAttempt += 1
        let delay = reconnectDelays[min(reconnectAttempt, reconnectDelays.count) - 1]
        status = .reconnecting(at: Date().addingTimeInterval(delay))
        changed()
        let work = DispatchWorkItem { [weak self] in self?.attemptReconnect() }
        reconnectWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func attemptReconnect() {
        reconnectWork = nil
        guard isReconnecting, connection == nil else { return }
        status = .reconnecting(at: Date())
        open(completion: nil)
    }

    // Keepalive: PING, wait for the PONG, wait keepaliveInterval, PING again.

    private func startKeepalive() {
        stopKeepalive()
        scheduleKeepalive(after: keepaliveInterval) { $0.sendPing() }
    }

    private func stopKeepalive() {
        keepaliveWork?.cancel()
        keepaliveWork = nil
        awaitingPong = false
    }

    private func scheduleKeepalive(after delay: TimeInterval, _ step: @escaping (WiredSession) -> Void) {
        keepaliveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.keepaliveWork = nil
            step(self)
        }
        keepaliveWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func sendPing() {
        guard status == .connected, connection != nil else { return }
        awaitingPong = true
        send("PING")
        scheduleKeepalive(after: pongTimeout) { $0.pongMissed() }
    }

    private func pongReceived() {
        guard awaitingPong else { return }
        awaitingPong = false
        scheduleKeepalive(after: keepaliveInterval) { $0.sendPing() }
    }

    private func pongMissed() {
        guard awaitingPong, status == .connected, let connection else { return }
        // No answer to our PING: give up on this connection now rather than
        // waiting minutes for the operating system to notice.
        awaitingPong = false
        self.connection = nil
        connection.onClose = nil
        connection.close()
        connectionClosed(ConnectionError("the server stopped responding"))
    }

    private func resetState(keepingPublicChat: Bool = false) {
        for (id, rt) in runtime {
            rt.connection?.cancel()
            if let i = transfers.firstIndex(where: { $0.id == id }), transfers[i].state.isActive {
                transfers[i].state = .failed("Disconnected")
            }
        }
        for i in transfers.indices where transfers[i].state.isActive { transfers[i].state = .failed("Disconnected") }
        runtime.removeAll()
        if keepingPublicChat, var room = rooms[Wired.publicChat] {
            room.users.removeAll()
            rooms = [Wired.publicChat: room]
        } else {
            rooms.removeAll()
            listings.removeAll()
        }
        invitations.removeAll()
        if keepingPublicChat {
            // The messages stay to be read, but the ids they were kept under
            // will belong to other users. Counting down from the top gives
            // ids no server hands out, so nothing can be sent to them.
            for i in conversations.indices { conversations[i].id = UInt32.max - UInt32(i) }
        } else {
            conversations.removeAll()
            news.removeAll()
            userAccounts.removeAll()
            groupAccounts.removeAll()
            serverInfo = nil
            banner = nil
            privileges = Privileges()
        }
        pendingUserLists.removeAll()
        pendingNews = nil
        pendingListings.removeAll()
        pendingSearch.removeAll()
        pendingUserAccounts.removeAll()
        pendingGroupAccounts.removeAll()
        quietFolders.removeAll()
        listCallbacks.removeAll()
        infoCallbacks.removeAll()
        let stats = statCallbacks, accounts = accountCallbacks
        statCallbacks.removeAll()
        accountCallbacks.removeAll()
        privateChatInvites.removeAll()
        searchResults = nil
        searching = false
        unanswered.removeAll()
        pendingSearch = []
        searchesUnderWay = 0
        newsListsUnderWay = 0
        newsPostedMeanwhile = []
        myID = 0
        // Whoever waits for an answer is told that none will come. Last, so
        // that what they do in turn finds the state reset.
        let disconnected = ConnectionError("Disconnected")
        stats.values.joined().forEach { $0(.failure(disconnected)) }
        accounts.values.joined().forEach { $0(.failure(disconnected)) }
    }

    private func send(_ name: String, _ fields: [String] = [], key: String = "") {
        dropUnansweredCommands()
        unanswered.append(SentCommand(name: name, key: key))
        connection?.send(name, fields)
        // A command that succeeds without a reply is followed by a PING. The
        // 202 for it comes after any error the command caused, so it tells
        // when the command is settled.
        if name != "PING" && !Self.answeredCommands.contains(name) { send("PING") }
    }

    // MARK: Matching replies to commands

    /// Commands a server answers with a message of their own when they
    /// succeed. The others succeed silently; `send` puts a PING behind them.
    private static let answeredCommands: Set<String> = [
        "GET", "PUT", "STAT", "LIST", "SEARCH", "INFO", "WHO", "NEWS", "PRIVCHAT",
        "READUSER", "READGROUP", "USERS", "GROUPS", "PING",
    ]

    /// The errors each command can come back with, from RFC 2 §6.2 and from
    /// what servers do in practice. 500 to 503 can follow any command.
    private static let possibleErrors: [String: Set<Int>] = [
        "SAY": [516], "ME": [516], "TOPIC": [516], "BROADCAST": [516], "MSG": [512],
        "WHO": [516], "INVITE": [512, 516], "JOIN": [516],
        "INFO": [512, 516], "KICK": [512, 515, 516], "BAN": [512, 515, 516],
        "POST": [516], "CLEARNEWS": [516],
        "LIST": [520], "STAT": [520], "SEARCH": [520], "GET": [516, 520, 523], "PUT": [516, 520, 521, 522, 523],
        "FOLDER": [516, 520, 521], "DELETE": [516, 520], "MOVE": [516, 520, 521],
        "COMMENT": [516, 520, 521], "TYPE": [516, 520],
        "USERS": [516], "GROUPS": [516], "READUSER": [513, 516], "READGROUP": [513, 516],
        "CREATEUSER": [513, 514, 516], "CREATEGROUP": [514, 516], "EDITUSER": [513, 516], "EDITGROUP": [513, 516],
        "DELETEUSER": [513, 516], "DELETEGROUP": [513, 516],
    ]

    private static func canFail(_ name: String, with code: Int) -> Bool {
        name != "PING" && ((500...503).contains(code) || possibleErrors[name]?.contains(code) == true)
    }

    /// How long a command stays open without an answer. One that a server
    /// never answers would otherwise collect every later error it could
    /// have caused.
    private static let answerLifetime: TimeInterval = 30

    private func dropUnansweredCommands() {
        let cutoff = Date().addingTimeInterval(-Self.answerLifetime)
        guard let first = unanswered.first, first.sent < cutoff else { return }
        for command in unanswered where command.sent < cutoff && command.name == "FOLDER" { quietFolders.remove(command.key) }
        unanswered.removeAll { $0.sent < cutoff }
    }

    /// Notes that the answer to a command arrived: to the oldest open one with
    /// one of these names and, if given, this key.
    private func noteAnswer(to names: String..., key: String? = nil) {
        if let i = unanswered.firstIndex(where: { names.contains($0.name) && (key == nil || $0.key == key) }) {
            settle(through: i)
        }
    }

    /// The command an error with this code belongs to: the oldest open one that can produce it.
    private func takeCommand(failingWith code: Int) -> SentCommand? {
        dropUnansweredCommands()
        guard let i = unanswered.firstIndex(where: { Self.canFail($0.name, with: code) }) else { return nil }
        let command = unanswered[i]
        settle(through: i)
        return command
    }

    /// Closes the command at `index`, and with it the commands before it that
    /// succeed silently: a server that answers in order, as the original
    /// does, would have sent an error for one of those first. Commands with
    /// a reply of their own stay open until it comes.
    private func settle(through index: Int) {
        let earlier = unanswered[..<index]
        for command in earlier where command.name == "FOLDER" { quietFolders.remove(command.key) }
        unanswered.replaceSubrange(...index, with: earlier.filter { Self.answeredCommands.contains($0.name) })
    }

    static let clientVersion: String = {
        var u = utsname()
        uname(&u)
        func field<T>(_ value: T) -> String {
            withUnsafeBytes(of: value) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        return "Swirl/1.0 (\(field(u.sysname)); \(field(u.release)); \(field(u.machine)))"
    }()

    // MARK: Incoming messages

    /// Not private, so that tests can feed in messages without a server. Like
    /// everything else here, it has to be called on `queue`.
    func handle(_ m: WiredMessage) {
        switch m.code {
        case 202: noteAnswer(to: "PING")
        case 308: noteAnswer(to: "INFO")
        case 311: noteAnswer(to: "WHO", key: m[0])
        case 321: noteAnswer(to: "NEWS")
        case 330: noteAnswer(to: "PRIVCHAT")
        case 400, 401: noteAnswer(to: "GET", "PUT", key: m[0])
        case 402: noteAnswer(to: "STAT", key: m[0])
        case 411: noteAnswer(to: "LIST", key: m[0])
        case 421: noteAnswer(to: "SEARCH")
        case 600: noteAnswer(to: "READUSER", key: m[0])
        case 601: noteAnswer(to: "READGROUP", key: m[0])
        case 611: noteAnswer(to: "USERS")
        case 621: noteAnswer(to: "GROUPS")
        default: break
        }
        switch m.code {
        case 200: serverInformation(m)
        case 201: loginSucceeded(m)
        case 202: pongReceived()
        case 203: banner = Data(base64Encoded: m[0], options: .ignoreUnknownCharacters)
        case 300, 301: chat(m, action: m.code == 301)
        case 302: clientJoined(m)
        case 303: clientLeft(m)
        case 304: statusChanged(m)
        case 305: privateMessageReceived(m)
        case 306, 307: clientRemoved(m, banned: m.code == 307)
        case 308: infoCallbacks.removeValue(forKey: m.id(0))?.forEach { $0(UserInfo(message: m)) }
        case 309: broadcastReceived(m)
        case 310: pendingUserLists[m.id(0), default: []].append(User(message: m))
        case 311: userListDone(m)
        case 320: pendingNews = (pendingNews ?? []) + [NewsPost(nick: m[0], date: m.date(1), text: m[2])]
        case 321: newsDone()
        case 322: newsPosted(NewsPost(nick: m[0], date: m.date(1), text: m[2]))
        case 330: privateChatCreated(m)
        case 331: invited(m)
        case 332: addLine(.event, "\(nick(m.id(1))) declined the invitation.", to: m.id(0))
        case 340: updateUser(m.id(0)) { $0.image = m[1].isEmpty ? nil : Data(base64Encoded: m[1], options: .ignoreUnknownCharacters) }
        case 341: topicReceived(m)
        case 400: transferReady(m)
        case 401: transferQueued(m)
        case 402: fileInfoReceived(m)
        case 410: if let item = FileItem(message: m) { pendingListings[WiredPath.parent(item.path), default: []].append(item) }
        case 411: listingDone(m)
        case 420: if let item = FileItem(message: m) { pendingSearch.append(item) }
        case 421: searchDone()
        case 500...599: errorReceived(m)
        case 600: accountReceived(m, group: false)
        case 601: accountReceived(m, group: true)
        case 602: privileges = Privileges(fields: m.fields)
        case 610: pendingUserAccounts.append(m[0])
        case 611: userAccounts = pendingUserAccounts.sorted(); pendingUserAccounts = []
        case 620: pendingGroupAccounts.append(m[0])
        case 621: groupAccounts = pendingGroupAccounts.sorted(); pendingGroupAccounts = []
        default: break
        }
        changed()
    }

    private func serverInformation(_ m: WiredMessage) {
        serverInfo = ServerInfo(appVersion: m[0], protocolVersion: m[1], name: m[2], description: m[3],
                                startTime: m.date(4), filesCount: m.int(5), filesSize: m.int64(6))
        guard loginCompletion != nil, let connection else { return }
        for (name, fields) in loginCommands() { connection.send(name, fields) }
    }

    /// The text of the last error that was passed over during this login
    /// (see `errorReceived`), for the message if the login never completes.
    private var passedOverDuringLogin: String?

    /// Whether the server speaks Wired 1.1. STATUS and BANNER came with it
    /// (RFC 2 §1.4), and a 1.0 server answers them with 501. So did the image
    /// in ICON (§6.2.19); the original 1.0 server reads a command in one
    /// piece of at most 8 KB, which an image would run over.
    /// A server that names no version is taken to be current.
    var serverSupportsWired11: Bool {
        guard let version = serverInfo?.protocolVersion, !version.isEmpty else { return true }
        return version.compare("1.1", options: .numeric) != .orderedAscending
    }

    /// The commands of the login sequence after HELLO (RFC 2 §3.1), for the
    /// protocol version the server gave in its 200.
    func loginCommands() -> [(name: String, fields: [String])] {
        var commands: [(name: String, fields: [String])] = [("NICK", [identity.nick.isEmpty ? login : identity.nick])]
        if serverSupportsWired11 {
            commands.append(("ICON", [String(identity.icon), identity.image?.base64EncodedString() ?? ""]))
            commands.append(("STATUS", [identity.status]))
        } else {
            commands.append(("ICON", [String(identity.icon)]))
        }
        commands.append(("CLIENT", [Self.clientVersion]))
        commands.append(("USER", [login]))
        commands.append(("PASS", [password.isEmpty ? "" : Wired.sha1Hex(password)]))
        return commands
    }

    private func loginSucceeded(_ m: WiredMessage) {
        myID = m.id(0)
        // Nothing asked for before this login can still be answered.
        unanswered.removeAll()
        let wasReconnecting = isReconnecting
        status = .connected
        reconnectAttempt = 0
        rooms[Wired.publicChat] = rooms[Wired.publicChat] ?? ChatRoom(id: Wired.publicChat)
        if wasReconnecting { addLine(.event, "Reconnected.", to: Wired.publicChat) }
        startKeepalive()
        let completion = loginCompletion
        loginCompletion = nil
        connection?.send("WHO", ["1"])
        connection?.send("PRIVILEGES")
        // Nothing asked for before this login is still to be answered,
        // whether it went out on the old connection or on none.
        searchesUnderWay = 0
        searching = false
        pendingSearch = []
        pendingNews = nil
        newsPostedMeanwhile = []
        newsListsUnderWay = 1
        connection?.send("NEWS")
        if serverSupportsWired11 {
            connection?.send("BANNER")
        } else {
            banner = nil    // not the one of the server this window showed before
        }
        completion?(.success(()))
        event(.connected)
    }

    /// Puts the posts of a news reply in the order `news` keeps them: oldest
    /// first. RFC 2 §7.3.13 says servers send them that way, but the original
    /// server sends the newest first. A reply whose first date is earlier
    /// than its last is taken as it is; any other is taken to be newest
    /// first and reversed.
    static func chronological(_ posts: [NewsPost]) -> [NewsPost] {
        if let first = posts.first?.date, let last = posts.last?.date, first < last { return posts }
        return posts.reversed()
    }

    private func nick(_ id: UInt32) -> String {
        for room in rooms.values { if let u = room.user(id) { return u.nick } }
        return conversations.first { $0.id == id }?.nick ?? "User \(id)"
    }

    private func addLine(_ kind: ChatLine.Kind, _ text: String, to roomID: UInt32) {
        guard rooms[roomID] != nil else { return }
        rooms[roomID]!.lines.append(ChatLine(date: Date(), kind: kind, text: text))
        if rooms[roomID]!.lines.count > 5000 { rooms[roomID]!.lines.removeFirst(1000) }
        if activeRoom != roomID, kind != .event { rooms[roomID]!.unread += 1 }
    }

    private func chat(_ m: WiredMessage, action: Bool) {
        let roomID = m.id(0), userID = m.id(1)
        let name = nick(userID)
        addLine(action ? .action(nick: name, userID: userID) : .say(nick: name, userID: userID), m[2], to: roomID)
        if rooms[roomID] != nil, userID != myID { event(.chat(room: roomID, from: userID, nick: name, text: m[2])) }
    }

    private func clientJoined(_ m: WiredMessage) {
        let roomID = m.id(0)
        let user = User(message: m)
        guard rooms[roomID] != nil else { return }
        if let i = rooms[roomID]!.users.firstIndex(where: { $0.id == user.id }) {
            rooms[roomID]!.users[i] = user
        } else {
            rooms[roomID]!.users.append(user)
        }
        addLine(.event, "\(user.nick) joined.", to: roomID)
        if user.id != myID { event(.userJoined(room: roomID, nick: user.nick)) }
    }

    private func clientLeft(_ m: WiredMessage) {
        let roomID = m.id(0), userID = m.id(1)
        guard let user = rooms[roomID]?.user(userID) else { return }
        rooms[roomID]!.users.removeAll { $0.id == userID }
        addLine(.event, "\(user.nick) left.", to: roomID)
        if roomID == Wired.publicChat { removeEverywhere(userID) }
        if userID != myID { event(.userLeft(room: roomID, nick: user.nick)) }
    }

    private func removeEverywhere(_ userID: UInt32) {
        for id in Array(rooms.keys) where id != Wired.publicChat {
            if let user = rooms[id]?.user(userID) {
                rooms[id]!.users.removeAll { $0.id == userID }
                addLine(.event, "\(user.nick) left.", to: id)
            }
        }
        invitations.removeAll { $0.fromUser == userID }
    }

    private func updateUser(_ id: UInt32, _ change: (inout User) -> Void) {
        for roomID in Array(rooms.keys) {
            if let i = rooms[roomID]!.users.firstIndex(where: { $0.id == id }) { change(&rooms[roomID]!.users[i]) }
        }
    }

    private func statusChanged(_ m: WiredMessage) {
        let id = m.id(0)
        let oldNick = user(id)?.nick
        updateUser(id) { u in
            u.idle = m.bool(1); u.admin = m.bool(2); u.icon = m.int(3); u.nick = m[4]
            if m.fields.count > 5 { u.status = m[5] }
        }
        if let oldNick, oldNick != m[4] {
            for roomID in rooms.keys where rooms[roomID]!.user(id) != nil {
                addLine(.event, "\(oldNick) is now known as \(m[4]).", to: roomID)
            }
        }
        if let i = conversations.firstIndex(where: { $0.id == id }) { conversations[i].nick = m[4] }
    }

    private func privateMessageReceived(_ m: WiredMessage) {
        let id = m.id(0)
        let name = nick(id)
        let message = PrivateMessage(date: Date(), incoming: true, text: m[1])
        if let i = conversations.firstIndex(where: { $0.id == id }) {
            conversations[i].messages.append(message)
            conversations[i].nick = name
            if activeConversation != id { conversations[i].unread += 1 }
        } else {
            conversations.append(Conversation(id: id, nick: name, messages: [message],
                                              unread: activeConversation == id ? 0 : 1))
        }
        event(.privateMessage(from: id, nick: name, text: m[1]))
    }

    private func clientRemoved(_ m: WiredMessage, banned: Bool) {
        let victim = m.id(0), killer = m.id(1)
        let victimNick = nick(victim), killerNick = nick(killer)
        let reason = m[2]
        let verb = banned ? "banned" : "kicked"
        addLine(.event, "\(victimNick) was \(verb) by \(killerNick)\(reason.isEmpty ? "" : ": \(reason)").", to: Wired.publicChat)
        rooms[Wired.publicChat]?.users.removeAll { $0.id == victim }
        removeEverywhere(victim)
        if victim == myID {
            removedByServer = true
            event(.kicked(by: killerNick, reason: reason, banned: banned))
        } else {
            event(.userLeft(room: Wired.publicChat, nick: victimNick))
        }
    }

    private func broadcastReceived(_ m: WiredMessage) {
        let name = nick(m.id(0))
        addLine(.broadcast(nick: name), m[1], to: Wired.publicChat)
        event(.broadcast(nick: name, text: m[1]))
    }

    private func userListDone(_ m: WiredMessage) {
        let roomID = m.id(0)
        let users = pendingUserLists.removeValue(forKey: roomID) ?? []
        if rooms[roomID] == nil { rooms[roomID] = ChatRoom(id: roomID) }
        rooms[roomID]!.users = users
    }

    private func topicReceived(_ m: WiredMessage) {
        let roomID = m.id(0)
        guard rooms[roomID] != nil else { return }
        let topic = Topic(nick: m[1], login: m[2], date: m.date(4), text: m[5])
        // The first topic after login or joining is just shown in the header;
        // later ones are changes worth a line in the transcript.
        // (After a reconnect the server re-sends the same topic, which isn't a change.)
        let isChange = rooms[roomID]!.topic.map { $0.text != topic.text } ?? !rooms[roomID]!.lines.isEmpty
        rooms[roomID]!.topic = topic
        if isChange {
            addLine(.event, "\(topic.nick) changed the topic to \"\(topic.text)\".", to: roomID)
        }
    }

    private func privateChatCreated(_ m: WiredMessage) {
        let roomID = m.id(0)
        var room = ChatRoom(id: roomID)
        if let me { room.users = [me] }
        rooms[roomID] = room
        let invite = privateChatInvites.isEmpty ? nil : privateChatInvites.removeFirst()
        if let invite { send("INVITE", [String(invite), String(roomID)], key: nick(invite)) }
    }

    private func invited(_ m: WiredMessage) {
        let invitation = Invitation(chat: m.id(0), fromUser: m.id(1), fromNick: nick(m.id(1)))
        invitations.removeAll { $0.chat == invitation.chat }
        invitations.append(invitation)
        event(.invitation(invitation))
    }

    private func listingDone(_ m: WiredMessage) {
        let path = m[0]
        let listing = DirectoryListing(items: (pendingListings.removeValue(forKey: path) ?? [])
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
                                       freeSpace: m.int64(1), loading: false)
        listings[path] = listing
        listCallbacks.removeValue(forKey: path)?.forEach { $0(listing) }
    }

    private func newsPosted(_ post: NewsPost) {
        news.append(post)
        if newsListsUnderWay > 0 { newsPostedMeanwhile.append(post) }
        event(.newsPosted(post))
    }

    private func newsDone() {
        var list = Self.chronological(pendingNews ?? [])
        for post in newsPostedMeanwhile
        where !list.contains(where: { $0.nick == post.nick && $0.date == post.date && $0.text == post.text }) {
            list.append(post)
        }
        news = list
        pendingNews = nil
        newsListsUnderWay = max(0, newsListsUnderWay - 1)
        if newsListsUnderWay == 0 { newsPostedMeanwhile = [] }
    }

    /// A 421, or an error, ends one search. Results are shown for the last
    /// one sent only, and only if the search wasn't cleared since.
    private func searchDone(failed: Bool = false) {
        searchesUnderWay = max(0, searchesUnderWay - 1)
        if searchesUnderWay == 0, searching {
            if !failed { searchResults = pendingSearch }
            searching = false
        }
        pendingSearch = []
    }

    private func fileInfoReceived(_ m: WiredMessage) {
        let info = FileInfo(path: m[0], kind: FileKind(rawValue: m.int(1)) ?? .file, size: m.int64(2),
                            created: m.date(3), modified: m.date(4), checksum: m[5], comment: m[6])
        statCallbacks.removeValue(forKey: info.path)?.forEach { $0(.success(info)) }
    }

    private func accountReceived(_ m: WiredMessage, group: Bool) {
        let spec = group
            ? AccountSpec(name: m[0], privileges: Privileges(fields: m.fields.dropFirst(1)), isGroup: true)
            : AccountSpec(name: m[0], password: m[1], group: m[2], privileges: Privileges(fields: m.fields.dropFirst(3)), isGroup: false)
        accountCallbacks.removeValue(forKey: (group ? "g:" : "u:") + spec.name)?.forEach { $0(.success(spec)) }
    }

    private func errorReceived(_ m: WiredMessage) {
        let text = m[0].isEmpty ? "Error \(m.code)" : m[0]
        if loginCompletion != nil {
            switch m.code {
            case 510: failLogin("Login failed. Check the login and password.", permanent: true)
            case 511: failLogin("You are banned from this server.", permanent: true)
            // "Not recognized", "not implemented", "syntax error": the server
            // didn't take one of the commands of the login sequence. That
            // doesn't decide the login; a 201 or 510 for PASS does. If
            // neither comes, the login times out with this text.
            case 501, 502, 503: passedOverDuringLogin = text
            default: failLogin("The server refused the login: \(text).", permanent: true)
            }
            return
        }
        var command = takeCommand(failingWith: m.code)
        let error = ConnectionError(text)
        switch command?.name {
        case "GET", "PUT":
            // Only a transfer that is still waiting for its answer: one that
            // has its 400 can't be the one refused, and the same file may be
            // on its way a second time.
            if let key = command?.key,
               let i = waitingTransferIndex(key, kind: command?.name == "GET" ? .download : .upload, queued: false) {
                transfers[i].state = .failed(text)
                runtime[transfers[i].id] = nil
                return
            }
        case "STAT":
            if let key = command?.key, let callbacks = statCallbacks.removeValue(forKey: key) {
                callbacks.forEach { $0(.failure(error)) }
                return
            }
        case "READUSER", "READGROUP":
            let key = (command?.name == "READGROUP" ? "g:" : "u:") + (command?.key ?? "")
            if let callbacks = accountCallbacks.removeValue(forKey: key) {
                callbacks.forEach { $0(.failure(error)) }
                return
            }
        case "LIST":
            if let key = command?.key {
                listings[key, default: DirectoryListing()].loading = false
                listCallbacks.removeValue(forKey: key)
            }
        case "INFO":
            // The key is the user's id. The message names the user.
            if let id = UInt32(command?.key ?? "") {
                infoCallbacks[id] = nil
                command?.key = nick(id)
            }
        case "SEARCH":
            searchDone(failed: true)
        case "NEWS":
            // No list will come for this one.
            newsListsUnderWay = max(0, newsListsUnderWay - 1)
            if newsListsUnderWay == 0 { newsPostedMeanwhile = [] }
        case "CLEARNEWS":
            // The list was emptied here when the command went out.
            reloadNews()
        case "FOLDER":
            if let key = command?.key, quietFolders.remove(key) != nil { return }
        default:
            break
        }
        let what = command.map { Self.describeCommand($0.name, $0.key) } ?? ""
        event(.error(what.isEmpty ? text : "\(what): \(text)"))
    }

    static func describeCommand(_ name: String, _ key: String) -> String {
        let labels = [
            "GET": "Download", "PUT": "Upload", "LIST": "List", "STAT": "Get info", "FOLDER": "New folder",
            "DELETE": "Delete", "MOVE": "Move", "COMMENT": "Comment", "TYPE": "Folder type",
            "MSG": "Private message", "INFO": "Get info", "KICK": "Kick", "BAN": "Ban", "TOPIC": "Topic",
            "BROADCAST": "Broadcast", "POST": "Post news", "CLEARNEWS": "Clear news",
            "CREATEUSER": "Create account", "CREATEGROUP": "Create group", "EDITUSER": "Edit account",
            "EDITGROUP": "Edit group", "DELETEUSER": "Delete account", "DELETEGROUP": "Delete group",
            "READUSER": "Read account", "READGROUP": "Read group", "USERS": "List accounts", "GROUPS": "List groups",
            "SEARCH": "Search", "INVITE": "Invite", "JOIN": "Join", "DECLINE": "Decline", "LEAVE": "Leave",
            "SAY": "Chat", "ME": "Chat", "WHO": "User list", "NEWS": "News", "PRIVCHAT": "Private chat",
            "NICK": "Nick", "STATUS": "Status", "ICON": "Icon",
        ]
        let label = labels[name] ?? name
        return key.isEmpty ? label : "\(label) \(key)"
    }

    // MARK: Chat

    public func say(_ text: String, in room: UInt32 = Wired.publicChat) {
        for line in text.split(whereSeparator: \.isNewline) where !line.isEmpty {
            send("SAY", [String(room), String(line)])
        }
    }

    public func action(_ text: String, in room: UInt32 = Wired.publicChat) {
        guard !text.isEmpty else { return }
        send("ME", [String(room), text])
    }

    public func setTopic(_ text: String, in room: UInt32 = Wired.publicChat) {
        send("TOPIC", [String(room), text])
    }

    public func broadcast(_ text: String) {
        guard !text.isEmpty else { return }
        send("BROADCAST", [text])
    }

    public func sendPrivateMessage(_ text: String, to userID: UInt32) {
        guard !text.isEmpty else { return }
        send("MSG", [String(userID), text], key: nick(userID))
        let message = PrivateMessage(date: Date(), incoming: false, text: text)
        if let i = conversations.firstIndex(where: { $0.id == userID }) {
            conversations[i].messages.append(message)
        } else {
            conversations.append(Conversation(id: userID, nick: nick(userID), messages: [message]))
        }
        changed()
    }

    /// Makes sure a conversation exists (for opening an empty thread).
    public func openConversation(with userID: UInt32) {
        if !conversations.contains(where: { $0.id == userID }) {
            conversations.append(Conversation(id: userID, nick: nick(userID)))
            changed()
        }
    }

    public func closeConversation(_ userID: UInt32) {
        conversations.removeAll { $0.id == userID }
        changed()
    }

    public func markRoomRead(_ id: UInt32) {
        guard rooms[id]?.unread ?? 0 > 0 else { return }
        rooms[id]!.unread = 0
        changed()
    }

    public func markConversationRead(_ id: UInt32) {
        guard let i = conversations.firstIndex(where: { $0.id == id }), conversations[i].unread > 0 else { return }
        conversations[i].unread = 0
        changed()
    }

    public func clearChat(_ room: UInt32) {
        rooms[room]?.lines.removeAll()
        changed()
    }

    /// Creates a private chat, optionally inviting someone straight away.
    public func startPrivateChat(inviting userID: UInt32? = nil) {
        privateChatInvites.append(userID)
        send("PRIVCHAT")
    }

    public func invite(_ userID: UInt32, to room: UInt32) {
        send("INVITE", [String(userID), String(room)])
    }

    public func accept(_ invitation: Invitation) {
        invitations.removeAll { $0.chat == invitation.chat }
        rooms[invitation.chat] = ChatRoom(id: invitation.chat)
        send("JOIN", [String(invitation.chat)])
        send("WHO", [String(invitation.chat)], key: String(invitation.chat))
        changed()
    }

    public func decline(_ invitation: Invitation) {
        invitations.removeAll { $0.chat == invitation.chat }
        send("DECLINE", [String(invitation.chat)])
        changed()
    }

    public func leave(_ room: UInt32) {
        guard room != Wired.publicChat else { return }
        send("LEAVE", [String(room)])
        rooms[room] = nil
        changed()
    }

    // MARK: Identity

    public func setNick(_ nick: String) {
        identity.nick = nick
        if status == .connected { send("NICK", [nick]) }
    }

    public func setStatus(_ text: String) {
        identity.status = text
        if status == .connected && serverSupportsWired11 { send("STATUS", [text]) }
    }

    public func setImage(_ png: Data?) {
        identity.image = png
        if status == .connected && serverSupportsWired11 { send("ICON", [String(identity.icon), png?.base64EncodedString() ?? ""]) }
    }

    // MARK: Users

    public func getInfo(_ userID: UInt32, completion: @escaping (UserInfo) -> Void) {
        infoCallbacks[userID, default: []].append(completion)
        send("INFO", [String(userID)], key: String(userID))
    }

    public func kick(_ userID: UInt32, reason: String) {
        send("KICK", [String(userID), reason], key: nick(userID))
    }

    public func ban(_ userID: UInt32, reason: String) {
        send("BAN", [String(userID), reason], key: nick(userID))
    }

    // MARK: News

    /// Servers differ in the order they send news (the spec says oldest first,
    /// classic servers send newest first), so order by each post's date.
    /// Posts from the same second keep the server's own order; without dates,
    /// the server's order is taken as oldest first, per the spec.
    static func newestFirst(_ posts: [NewsPost]) -> [NewsPost] {
        let dates = posts.compactMap(\.date)
        guard dates.count == posts.count, let first = dates.first, let last = dates.last else {
            return posts.reversed()
        }
        let serverSentNewestFirst = first > last
        return posts.enumerated().sorted { a, b in
            let da = a.element.date!, db = b.element.date!
            if da != db { return da > db }
            return serverSentNewestFirst ? a.offset < b.offset : a.offset > b.offset
        }.map(\.element)
    }

    public func reloadNews() {
        // A list that is arriving is left to arrive.
        if newsListsUnderWay == 0 { pendingNews = nil }
        newsListsUnderWay += 1
        send("NEWS")
    }

    public func postNews(_ text: String) {
        guard !text.isEmpty else { return }
        send("POST", [text])
    }

    public func clearNews() {
        send("CLEARNEWS")
        news.removeAll()
        changed()
    }

    // MARK: Files

    public func list(_ path: String, completion: ((DirectoryListing) -> Void)? = nil) {
        if let completion { listCallbacks[path, default: []].append(completion) }
        // What has arrived for an earlier LIST of this path stays: its 411
        // is still to come, and answers everyone who is waiting.
        if listings[path] == nil { listings[path] = DirectoryListing() } else { listings[path]!.loading = true }
        send("LIST", [path], key: path)
        changed()
    }

    public func stat(_ path: String, completion: @escaping (Result<FileInfo, Error>) -> Void) {
        statCallbacks[path, default: []].append(completion)
        send("STAT", [path], key: path)
    }

    public func search(_ query: String) {
        guard !query.isEmpty else {
            clearSearch()
            return
        }
        searchResults = nil
        pendingSearch = []
        searching = true
        searchesUnderWay += 1
        send("SEARCH", [query])
        changed()
    }

    public func clearSearch() {
        searchResults = nil
        searching = false
        changed()
    }

    public func createFolder(_ path: String) {
        send("FOLDER", [path], key: path)
        list(WiredPath.parent(path))
    }

    public func delete(_ path: String) {
        send("DELETE", [path], key: path)
        list(WiredPath.parent(path))
    }

    public func move(_ from: String, to: String) {
        send("MOVE", [from, to], key: from)
        list(WiredPath.parent(from))
        if WiredPath.parent(to) != WiredPath.parent(from) { list(WiredPath.parent(to)) }
    }

    public func setComment(_ comment: String, for path: String) {
        send("COMMENT", [path, comment], key: path)
    }

    public func setFolderType(_ kind: FileKind, for path: String) {
        guard kind.isFolder else { return }
        send("TYPE", [path, String(kind.rawValue)], key: path)
        list(WiredPath.parent(path))
    }

    // MARK: Accounts

    public func reloadAccounts() {
        pendingUserAccounts = []
        pendingGroupAccounts = []
        send("USERS")
        send("GROUPS")
    }

    public func readAccount(_ name: String, group: Bool, completion: @escaping (Result<AccountSpec, Error>) -> Void) {
        accountCallbacks[(group ? "g:" : "u:") + name, default: []].append(completion)
        send(group ? "READGROUP" : "READUSER", [name], key: name)
    }

    /// Creates or edits an account. For users, `newPassword` replaces the password
    /// when non-nil (pass "" for no password); nil keeps the current one.
    public func saveAccount(_ spec: AccountSpec, isNew: Bool, newPassword: String? = nil) {
        if spec.isGroup {
            send(isNew ? "CREATEGROUP" : "EDITGROUP", [spec.name] + spec.privileges.fields, key: spec.name)
        } else {
            let password = newPassword.map { $0.isEmpty ? "" : Wired.sha1Hex($0) } ?? spec.password
            send(isNew ? "CREATEUSER" : "EDITUSER", [spec.name, password, spec.group] + spec.privileges.fields, key: spec.name)
        }
        if isNew { reloadAccounts() }
    }

    public func deleteAccount(_ name: String, group: Bool) {
        send(group ? "DELETEGROUP" : "DELETEUSER", [name], key: name)
        reloadAccounts()
    }

    // MARK: Transfers

    /// Downloads a file, or a folder with everything in it, into `folder`
    /// (the downloads folder by default).
    public func download(_ item: FileItem, into folder: URL? = nil) {
        let destination = folder ?? downloadsFolder
        if item.kind.isFolder {
            downloadFolder(item.path, into: destination.appendingPathComponent(item.name))
        } else {
            downloadFile(item.path, size: item.size, into: destination)
        }
    }

    private func downloadFolder(_ path: String, into local: URL) {
        do {
            try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        } catch {
            // A chain of folders nested without end stops here too, once the
            // local path is too long.
            event(.error("\(Self.describeCommand("GET", path)): \(error.localizedDescription)"))
            return
        }
        list(path) { [weak self] listing in
            for item in listing.items { self?.download(item, into: local) }
        }
    }

    private func downloadFile(_ path: String, size: Int64, into folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = WiredPath.name(path)
        let base = folder.appendingPathComponent(name)
        var destination = base
        var partial = base.appendingPathExtensionRaw(Wired.partialSuffix)
        // A partial file that is lying there is picked up to be resumed,
        // unless a download under way is writing it. Otherwise the download
        // gets a name that neither exists nor is spoken for.
        var hold = FileManager.default.fileExists(atPath: partial.path)
            ? DownloadNames.shared.claim([destination, partial]) : nil
        var n = 1
        while hold == nil {
            destination = n == 1 ? base : Self.numbered(base, n)
            partial = destination.appendingPathExtensionRaw(Wired.partialSuffix)
            if !FileManager.default.fileExists(atPath: destination.path) {
                hold = DownloadNames.shared.claim([destination, partial])
            }
            n += 1
        }

        let item = TransferItem(id: UUID(), kind: .download, remotePath: path, localURL: destination, size: size)
        transfers.append(item)
        runtime[item.id] = TransferRuntime(partialURL: partial, names: hold)
        changed()

        let partialSize = Wired.fileSize(partial)
        guard FileManager.default.fileExists(atPath: partial.path),
              partialSize >= Int64(Wired.checksumLength), partialSize <= size else {
            requestDownload(item.id, offset: 0)
            return
        }
        // Resume if the partial file matches the start of the remote one.
        let partialURL = partial
        stat(path) { [weak self] result in
            guard let self else { return }
            guard case .success(let info) = result else {
                self.requestDownload(item.id, offset: 0)
                return
            }
            DispatchQueue.global().async {
                let local = Wired.checksum(of: partialURL)
                self.queue.async {
                    self.requestDownload(item.id, offset: local == info.checksum ? partialSize : 0)
                }
            }
        }
    }

    private func requestDownload(_ id: UUID, offset: Int64) {
        guard let i = transfers.firstIndex(where: { $0.id == id }), transfers[i].state == .preparing else { return }
        transfers[i].offset = offset
        transfers[i].transferred = offset
        markAsked(id)
        send("GET", [transfers[i].remotePath, String(offset)], key: transfers[i].remotePath)
        changed()
    }

    private func markAsked(_ id: UUID) {
        transfersAsked += 1
        runtime[id]?.asked = transfersAsked
    }

    /// Uploads a file or a whole folder into the remote folder `directory`.
    public func upload(_ local: URL, to directory: String) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: local.path, isDirectory: &isDir) else { return }
        let remote = WiredPath.join(directory, local.lastPathComponent)
        if isDir.boolValue {
            quietFolders.insert(remote)
            send("FOLDER", [remote], key: remote)
            let children = (try? FileManager.default.contentsOfDirectory(at: local, includingPropertiesForKeys: nil,
                                                                         options: [.skipsHiddenFiles])) ?? []
            for child in children { upload(child, to: remote) }
            return
        }

        let item = TransferItem(id: UUID(), kind: .upload, remotePath: remote, localURL: local, size: Wired.fileSize(local))
        transfers.append(item)
        runtime[item.id] = TransferRuntime()
        changed()
        DispatchQueue.global().async {
            let checksum = Wired.checksum(of: local)
            self.queue.async {
                guard let i = self.transfers.firstIndex(where: { $0.id == item.id }), self.transfers[i].state == .preparing else { return }
                self.markAsked(item.id)
                self.send("PUT", [remote, String(item.size), checksum], key: remote)
            }
        }
    }

    public func cancel(_ id: UUID) {
        guard let i = transfers.firstIndex(where: { $0.id == id }), transfers[i].state.isActive else { return }
        transfers[i].state = .cancelled
        // The file is the connection's: it closes it when it has stopped using it.
        runtime.removeValue(forKey: id)?.connection?.cancel()
        changed()
    }

    public func removeTransfer(_ id: UUID) {
        cancel(id)
        transfers.removeAll { $0.id == id }
        changed()
    }

    public func clearFinishedTransfers() {
        transfers.removeAll { !$0.state.isActive }
        changed()
    }

    /// The transfer of `path` an answer from the server is for: of those
    /// whose GET or PUT is out and has no 400 yet, the one that asked first.
    /// The server names only the path, and answers in the order it was asked.
    private func waitingTransferIndex(_ path: String, kind: TransferItem.Kind? = nil, queued: Bool = true) -> Int? {
        func asked(_ i: Int) -> Int? { runtime[transfers[i].id]?.asked }
        return transfers.indices.filter { i in
            guard transfers[i].remotePath == path, asked(i) != nil else { return false }
            if let kind, transfers[i].kind != kind { return false }
            switch transfers[i].state {
            case .preparing: return true
            case .queued: return queued
            default: return false
            }
        }.min { (asked($0) ?? 0) < (asked($1) ?? 0) }
    }

    private func transferQueued(_ m: WiredMessage) {
        guard let i = waitingTransferIndex(m[0]) else { return }
        transfers[i].state = .queued(position: m.int(1))
    }

    private func transferReady(_ m: WiredMessage) {
        guard let i = waitingTransferIndex(m[0]) else { return }
        let item = transfers[i]
        let offset = m.int64(1)
        let key = m[2]
        var rt = runtime[item.id] ?? TransferRuntime()
        // The server picks the offset, but only within what is known to be
        // good: for a download, the part of the partial file that was asked
        // to be kept; for an upload, the file itself.
        let limit: Int64
        switch item.kind {
        case .download: limit = min(item.offset, rt.partialURL.map(Wired.fileSize) ?? 0)
        case .upload: limit = item.size
        }
        guard (0...limit).contains(offset) else {
            transfers[i].state = .failed("The server wants to continue at byte \(offset), which can't be right.")
            runtime[item.id] = nil
            return
        }
        transfers[i].state = .connecting
        transfers[i].offset = offset
        transfers[i].transferred = offset

        let mode: DataConnection.Mode
        do {
            switch item.kind {
            case .download:
                guard let partial = rt.partialURL else { return }
                if !FileManager.default.fileExists(atPath: partial.path) {
                    _ = FileManager.default.createFile(atPath: partial.path, contents: nil)
                }
                let handle = try FileHandle(forWritingTo: partial)
                try handle.truncate(atOffset: UInt64(offset))
                try handle.seek(toOffset: UInt64(offset))
                // Not as a subtraction first: the size comes from the server's listing.
                mode = .download(handle: handle, expected: item.size > offset ? item.size - offset : 0)
            case .upload:
                let handle = try FileHandle(forReadingFrom: item.localURL)
                try handle.seek(toOffset: UInt64(offset))
                mode = .upload(handle: handle, remaining: max(0, item.size - offset))
            }
        } catch {
            transfers[i].state = .failed(error.localizedDescription)
            runtime[item.id] = nil
            return
        }

        let id = item.id
        let accumulator = ProgressAccumulator(queue: queue) { [weak self] bytes in
            guard let self, let j = self.transfers.firstIndex(where: { $0.id == id }) else { return }
            self.transfers[j].transferred += bytes
            if self.transfers[j].state == .connecting { self.transfers[j].state = .running }
            if let start = self.runtime[id]?.startDate {
                let elapsed = Date().timeIntervalSince(start)
                if elapsed > 0.3 {
                    self.transfers[j].speed = Double(self.transfers[j].transferred - self.transfers[j].offset) / elapsed
                }
            }
            self.changed()
        }
        let connection = DataConnection()
        rt.connection = connection
        rt.progress = accumulator
        rt.startDate = Date()
        runtime[id] = rt

        // The server's transfer port, at the address the control connection
        // reached the server by.
        guard port < Int(UInt16.max), var address = self.connection?.remoteAddress else {
            queue.async { [weak self] in
                self?.transferFinished(id, error: ConnectionError("There is no transfer port to connect to."))
            }
            return
        }
        address.port = port + 1
        connection.start(address: address, key: key, mode: mode,
                         progress: { accumulator.add($0) },
                         completion: { [weak self] error in
                             accumulator.flush()
                             guard let session = self else { return }
                             session.queue.async { session.transferFinished(id, error: error) }
                         })
    }

    private func transferFinished(_ id: UUID, error: Error?) {
        let rt = runtime.removeValue(forKey: id)
        guard let i = transfers.firstIndex(where: { $0.id == id }), transfers[i].state.isActive else { return }
        if let error {
            transfers[i].state = .failed(Self.describe(error))
        } else {
            if transfers[i].kind == .download, let partial = rt?.partialURL {
                let destination = Self.uniqueURL(transfers[i].localURL)
                do {
                    try FileManager.default.moveItem(at: partial, to: destination)
                    transfers[i].localURL = destination
                } catch {
                    transfers[i].state = .failed("Couldn't save the file: \(error.localizedDescription)")
                    changed()
                    return
                }
            }
            transfers[i].transferred = transfers[i].size
            transfers[i].state = .finished
            if transfers[i].kind == .upload { list(WiredPath.parent(transfers[i].remotePath)) }
            event(.transferFinished(transfers[i]))
        }
        changed()
    }

    /// "name 2.ext", "name 3.ext" … next to `url`.
    static func numbered(_ url: URL, _ n: Int) -> URL {
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        return url.deletingLastPathComponent().appendingPathComponent(ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
    }

    static func uniqueURL(_ url: URL) -> URL {
        guard FileManager.default.fileExists(atPath: url.path) else { return url }
        var n = 2
        while true {
            let candidate = numbered(url, n)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }
}

/// The local files that downloads under way are going to write, for every
/// session in the process: each window has its own session, and they share
/// the downloads folder. A download that hasn't started has written nothing
/// yet, so these names can't be found by looking at the disk.
final class DownloadNames {
    static let shared = DownloadNames()
    private init() {}

    /// Gives its names back when the last reference to it goes.
    final class Claim {
        fileprivate let keys: [String]
        fileprivate init(keys: [String]) { self.keys = keys }
        deinit { DownloadNames.shared.release(keys) }
    }

    private let lock = NSLock()
    private var taken: Set<String> = []

    /// Two spellings that can name one file on a volume that ignores case and
    /// Unicode normalization (the macOS default) share a key.
    private static func key(_ url: URL) -> String {
        url.standardizedFileURL.path.folding(options: .caseInsensitive, locale: nil).precomposedStringWithCanonicalMapping
    }

    /// Takes all of `urls`, or none and returns nil if one of them is taken.
    func claim(_ urls: [URL]) -> Claim? {
        let keys = urls.map(Self.key)
        lock.lock(); defer { lock.unlock() }
        guard taken.isDisjoint(with: keys) else { return nil }
        taken.formUnion(keys)
        return Claim(keys: keys)
    }

    private func release(_ keys: [String]) {
        lock.lock(); defer { lock.unlock() }
        taken.subtract(keys)
    }
}

/// Collects byte counts from the network thread and reports them a few times a second.
final class ProgressAccumulator {
    private let queue: DispatchQueue
    private let report: (Int64) -> Void
    private let lock = NSLock()
    private var pending: Int64 = 0
    private var scheduled = false

    init(queue: DispatchQueue, report: @escaping (Int64) -> Void) {
        self.queue = queue
        self.report = report
    }

    func add(_ bytes: Int64) {
        lock.lock()
        pending += bytes
        let schedule = !scheduled
        scheduled = true
        lock.unlock()
        if schedule { queue.asyncAfter(deadline: .now() + 0.2) { self.flushNow() } }
    }

    /// Delivers whatever is left before the completion that follows it.
    func flush() {
        queue.async { self.flushNow() }
    }

    private func flushNow() {
        lock.lock()
        let bytes = pending
        pending = 0
        scheduled = false
        lock.unlock()
        if bytes > 0 { report(bytes) }
    }
}

extension URL {
    /// Appends a suffix to the last path component as-is ("a.zip" → "a.zip.WiredTransfer").
    func appendingPathExtensionRaw(_ suffix: String) -> URL {
        deletingLastPathComponent().appendingPathComponent(lastPathComponent + suffix)
    }
}
