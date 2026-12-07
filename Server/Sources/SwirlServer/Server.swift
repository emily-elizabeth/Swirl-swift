import Foundation
import NIOCore
import NIOPosix
import NIOSSL

/// A Wired 1.1 server.
///
/// Every piece of shared state lives on a single event loop (`loop`), so no
/// locking is needed. Disk work that might block (listings, searches,
/// checksums, transfers) runs on `threadPool` and hops back to the loop.
public final class WiredServer {
    public let rootURL: URL
    public let config: ServerConfig

    let accounts: AccountStore
    let files: FileStore
    let news: NewsStore

    let group: MultiThreadedEventLoopGroup
    let loop: EventLoop
    let threadPool: NIOThreadPool
    let sslContext: NIOSSLContext

    var clients: [UInt32: Client] = [:]
    var nextClientID: UInt32 = 1
    var chats: [UInt32: Chat] = [Wired.publicChat: Chat(id: Wired.publicChat)]
    var bans: [String: Date] = [:]
    var transfers: [Transfer] = []

    let startTime = Date()
    var filesCount = 0
    var filesSize: Int64 = 0
    var bannerBase64 = ""
    let appVersion: String

    private var listeners: [Channel] = []
    private var timers: [RepeatedTask] = []
    #if canImport(Darwin)
    private var bonjour: BonjourAdvertiser?
    #endif

    public init(root: URL) throws {
        rootURL = root
        let paths = ServerPaths(root: root)
        config = try ServerConfig.load(from: paths.config)

        accounts = AccountStore(usersURL: paths.users, groupsURL: paths.groups)
        try accounts.load()
        accounts.confinementNotes.forEach(Log.info)

        files = FileStore(root: paths.resolve(config.filesDirectory), showDotFiles: config.showDotFiles)
        news = NewsStore(url: paths.news, limit: config.newsLimit)
        news.load()

        if let data = try? Data(contentsOf: paths.resolve(config.bannerFile)) {
            bannerBase64 = data.base64EncodedString()
        }

        sslContext = try TLSSetup.makeContext(config: config,
                                              certificate: paths.resolve(config.certificateFile),
                                              privateKey: paths.resolve(config.privateKeyFile))

        group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        loop = group.next()
        threadPool = NIOThreadPool(numberOfThreads: 4)
        appVersion = WiredServer.makeAppVersion()
    }

    static func makeAppVersion() -> String {
        var u = utsname()
        uname(&u)
        func field<T>(_ value: T) -> String {
            withUnsafeBytes(of: value) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
        }
        return "Swirl/\(SwirlVersion.string) (\(field(u.sysname)); \(field(u.release)); \(field(u.machine))) (SwiftNIO; BoringSSL)"
    }

    // MARK: Lifecycle

    public func start() throws {
        threadPool.start()

        let control = try bind(port: config.port) { [unowned self] channel in
            try channel.pipeline.syncOperations.addHandlers([
                NIOSSLServerHandler(context: self.sslContext),
                ByteToMessageHandler(EOTFrameDecoder(maximumFrameLength: Wired.maximumCommandLength)),
                ControlHandler(server: self),
            ])
        }
        let transfer = try bind(port: config.port + 1) { [unowned self] channel in
            try channel.pipeline.syncOperations.addHandlers([
                NIOSSLServerHandler(context: self.sslContext),
                TransferHandler(server: self),
            ])
        }
        listeners = [control, transfer]

        Log.info("Listening on \(control.localAddress?.description ?? "?") (control) and \(transfer.localAddress?.description ?? "?") (transfers)")
        Log.info("Serving files from \(files.root.path)")

        timers.append(loop.scheduleRepeatedTask(initialDelay: .seconds(10), delay: .seconds(10)) { [unowned self] _ in
            self.checkIdle()
            self.pruneBans()
            self.removeStalledTransfers()
        })
        timers.append(loop.scheduleRepeatedTask(initialDelay: .zero, delay: .minutes(10)) { [unowned self] _ in
            self.refreshStatistics()
        })

        #if canImport(Darwin)
        if config.bonjour {
            bonjour = BonjourAdvertiser(name: config.name, port: config.port)
            bonjour?.start()
        }
        #endif
    }

    private func bind(port: Int, initializer: @escaping (Channel) throws -> Void) throws -> Channel {
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
            .childChannelInitializer { channel in
                do {
                    try initializer(channel)
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }
        do {
            return try bootstrap.bind(host: config.address, port: port).wait()
        } catch where config.address == "::" {
            // No IPv6 on this machine; fall back to IPv4 only.
            return try bootstrap.bind(host: "0.0.0.0", port: port).wait()
        }
    }

    /// Blocks until the server is shut down.
    public func waitUntilClosed() throws {
        for listener in listeners { try listener.closeFuture.wait() }
    }

    public func shutdown() {
        Log.info("Shutting down")
        #if canImport(Darwin)
        bonjour?.stop()
        #endif
        let done = loop.submit {
            for t in self.timers { t.cancel() }
            for c in self.clients.values { c.channel.close(promise: nil) }
            for t in self.transfers { t.channel?.close(promise: nil) }
        }
        _ = try? done.wait()
        for listener in listeners { try? listener.close().wait() }
        try? threadPool.syncShutdownGracefully()
        try? group.syncShutdownGracefully()
    }

    // MARK: Connections

    func clientConnected(_ channel: Channel) -> Client {
        let ip = WiredServer.ipString(channel.remoteAddress)
        let client = Client(id: nextClientID, channel: channel, ip: ip)
        nextClientID = nextClientID == UInt32.max ? 1 : nextClientID + 1
        clients[client.id] = client
        return client
    }

    /// Ends a client's session. Safe to call again for a client that is already gone.
    func clientDisconnected(_ client: Client) {
        guard clients[client.id] === client else { return }
        clients[client.id] = nil

        for t in transfers where t.client === client { removeTransfer(t) }

        for chat in Array(chats.values) where chat.contains(client) {
            chat.remove(client)
            chat.broadcast(.clientLeave, [String(chat.id), String(client.id)])
            if chat.id != Wired.publicChat && chat.members.isEmpty { chats[chat.id] = nil }
        }
        for chat in chats.values { chat.invited.remove(client.id) }

        if client.loggedIn {
            Log.info("\(client.nick) (\(client.login)) logged out from \(client.ip)")
        }
    }

    static func ipString(_ address: SocketAddress?) -> String {
        guard var ip = address?.ipAddress else { return "" }
        if ip.hasPrefix("::ffff:") { ip.removeFirst("::ffff:".count) }
        return ip
    }

    var publicChat: Chat { chats[Wired.publicChat]! }

    var loggedInClients: [Client] { publicChat.members }

    func broadcastToAll(_ msg: Msg, _ fields: [String]) {
        publicChat.broadcast(msg, fields)
    }

    // MARK: Housekeeping

    /// Marks a client active again; announces it if it was idle.
    func touch(_ client: Client) {
        client.lastActive = Date()
        if client.idle {
            client.idle = false
            if client.loggedIn { broadcastToAll(.statusChange, client.statusFields) }
        }
    }

    private func checkIdle() {
        let cutoff = Date().addingTimeInterval(-TimeInterval(config.idleTime))
        for client in loggedInClients where !client.idle && client.lastActive < cutoff {
            client.idle = true
            broadcastToAll(.statusChange, client.statusFields)
        }
    }

    private func pruneBans() {
        let now = Date()
        bans = bans.filter { $0.value > now }
    }

    func isBanned(_ ip: String) -> Bool {
        if let until = bans[ip], until > Date() { return true }
        return false
    }

    func refreshStatistics() {
        let files = self.files
        threadPool.runIfActive(eventLoop: loop) { files.statistics() }.whenSuccess { [weak self] stats in
            self?.filesCount = stats.count
            self?.filesSize = stats.size
        }
    }

    /// Runs blocking file-system work for a command of `client` off the event
    /// loop and hands the result back on it. The client counts as busy until
    /// then.
    func offload<T>(for client: Client, _ work: @escaping () throws -> T, completion: @escaping (Result<T, Error>) -> Void) {
        client.beginWork()
        threadPool.runIfActive(eventLoop: loop, work).whenComplete { result in
            completion(result)
            client.endWork()
        }
    }

    /// Re-reads account privileges for everyone logged in with `matching` accounts,
    /// after an account or group was edited.
    func refreshPrivileges(where matching: (UserAccount) -> Bool) {
        for client in loggedInClients {
            guard let name = client.account?.name, let account = accounts.user(name), matching(account) else { continue }
            let wasAdmin = client.admin
            client.account = account
            client.privileges = accounts.effectivePrivileges(for: account)
            client.send(.privilegesSpecification, client.privileges.fields)
            if wasAdmin != client.admin { broadcastToAll(.statusChange, client.statusFields) }
        }
    }
}

public enum SwirlVersion {
    public static let string = "1.0"
}

// MARK: - Channel handlers

final class ControlHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let server: WiredServer
    private var client: Client?
    private var loginTimeout: Scheduled<Void>?
    private var context: ChannelHandlerContext?
    /// Commands that were read but can't be handled yet.
    private var held = CircularBuffer<ByteBuffer>()
    /// True while a command is being handled on the event loop. One flush of
    /// a long reply can make the connection unwritable and writable again,
    /// which must not start the next command in the middle of that reply.
    private var handling = false

    init(server: WiredServer) { self.server = server }

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func handlerRemoved(context: ChannelHandlerContext) { self.context = nil }

    func channelActive(context: ChannelHandlerContext) {
        let client = server.clientConnected(context.channel)
        client.onWorkChange = { [weak self] in self?.proceed() }
        self.client = client
        let seconds = server.config.loginTimeout
        if seconds > 0 {
            let channel = context.channel
            loginTimeout = context.eventLoop.scheduleTask(in: .seconds(Int64(seconds))) {
                guard !client.loggedIn else { return }
                Log.info("Closing the connection from \(client.ip): no login within \(seconds) seconds")
                channel.close(promise: nil)
            }
        }
        context.fireChannelActive()
    }

    /// A client's commands are handled one at a time and in order: not while
    /// work for an earlier one is still running off the event loop, and not
    /// while its connection has stopped taking the replies. So the replies
    /// come in the order of the commands, and a client that sends requests
    /// without reading the answers can't make them pile up.
    private func canHandleNext(_ context: ChannelHandlerContext) -> Bool {
        context.channel.isWritable && client?.isBusy != true
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        if held.isEmpty && canHandleNext(context) {
            handle(frame)
            proceed()
        } else {
            held.append(frame)
        }
    }

    private func handle(_ frame: ByteBuffer) {
        guard let client, let command = Command(frame: frame) else { return }
        handling = true
        defer { handling = false }
        server.handle(command, from: client)
    }

    /// Handles what was held as far as possible, and reads on only when
    /// nothing is in the way. Handling a command can change both conditions,
    /// which calls this again while the command is being handled; that
    /// inner call does nothing, and this is run again after the command.
    private func proceed() {
        guard let context, !handling else { return }
        while canHandleNext(context), let frame = held.popFirst() { handle(frame) }
        _ = context.channel.setOption(ChannelOptions.autoRead, value: held.isEmpty && canHandleNext(context))
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        proceed()
        context.fireChannelWritabilityChanged()
    }

    func channelInactive(context: ChannelHandlerContext) {
        loginTimeout?.cancel()
        held.removeAll()
        if let client {
            client.onWorkChange = nil
            server.clientDisconnected(client)
        }
        client = nil
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if error is EOTFrameDecoder.FrameTooLong {
            Log.info("Closing the connection from \(client?.ip ?? "?"): a command was longer than \(Wired.maximumCommandLength) bytes")
        }
        context.close(promise: nil)
    }
}
