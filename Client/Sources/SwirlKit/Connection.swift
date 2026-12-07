import Foundation
import NIOCore
import NIOPosix
import NIOSSL

enum TLS {
    /// Wired servers use self-signed certificates, so there is nothing to verify
    /// against. TLS 1.0 and plain-RSA suites stay enabled for classic servers.
    static let context: NIOSSLContext = {
        var config = TLSConfiguration.makeClientConfiguration()
        config.certificateVerification = .none
        config.minimumTLSVersion = .tlsv1
        config.cipherSuites = defaultCipherSuites + ":RSA+AES:RSA+3DES"
        return try! NIOSSLContext(configuration: config)
    }()

    static var group: EventLoopGroup { MultiThreadedEventLoopGroup.singleton }
}

public struct ConnectionError: Error, CustomStringConvertible {
    public let description: String
    init(_ description: String) { self.description = description }
}

/// The control connection. Delivers parsed messages on `queue`.
final class ControlConnection {
    private let queue: DispatchQueue
    private var channel: Channel?
    var onMessage: ((WiredMessage) -> Void)?
    var onClose: ((Error?) -> Void)?
    private var closeError: Error?
    /// Set by `close()`, also while the connection is still being made.
    private var closeRequested = false

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    func connect(host: String, port: Int, completion: @escaping (Result<Void, Error>) -> Void) {
        let bootstrap = ClientBootstrap(group: TLS.group)
            .connectTimeout(.seconds(15))
            .channelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .channelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
            .channelInitializer { [weak self] channel in
                do {
                    try channel.pipeline.syncOperations.addHandlers([
                        try NIOSSLClientHandler(context: TLS.context, serverHostname: nil),
                        ByteToMessageHandler(EOTFrameDecoder()),
                        ControlHandler(owner: self),
                    ])
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }
        // Holds on to self until the attempt is over: a channel that comes up
        // after `close()` still has to be closed by someone.
        bootstrap.connect(host: host, port: port).whenComplete { result in
            self.queue.async {
                switch result {
                case .success(let channel):
                    guard !self.closeRequested else {
                        channel.close(promise: nil)
                        return
                    }
                    self.channel = channel
                    completion(.success(()))
                case .failure(let error):
                    completion(.failure(error))
                }
            }
        }
    }

    /// The address the server was reached at.
    var remoteAddress: SocketAddress? { channel?.remoteAddress }

    func send(_ name: String, _ fields: [String] = []) {
        guard let channel else { return }
        channel.writeAndFlush(Encode.command(name, fields, allocator: channel.allocator), promise: nil)
    }

    func close() {
        closeRequested = true
        channel?.close(promise: nil)
    }

    // Called on the event loop by the handler.
    fileprivate func received(_ message: WiredMessage) {
        queue.async { self.onMessage?(message) }
    }

    fileprivate func failed(_ error: Error) {
        closeError = closeError ?? error
    }

    fileprivate func closed() {
        let error = closeError
        queue.async {
            self.channel = nil
            self.onClose?(error)
        }
    }
}

private final class ControlHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    weak var owner: ControlConnection?

    init(owner: ControlConnection?) { self.owner = owner }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if let message = WiredMessage(frame: unwrapInboundIn(data)) { owner?.received(message) }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        owner?.failed(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        owner?.closed()
        context.fireChannelInactive()
    }
}

/// One connection to the transfer port (control port + 1) for a single file.
/// Callbacks arrive on the event loop; the session hops them onto its queue.
final class DataConnection {
    enum Mode {
        /// Receive bytes into `handle` until `expected` bytes have arrived.
        case download(handle: FileHandle, expected: Int64)
        /// Send `remaining` bytes from `handle`, starting at its current position.
        case upload(handle: FileHandle, remaining: Int64)
    }

    private var channel: Channel?
    private var cancelled = false
    private let lock = NSLock()

    /// `progress` gets the number of new bytes; `completion` fires once, with
    /// nil when every byte made it across, unless the connection is cancelled
    /// before it is made. The file handle in `mode` is the connection's alone
    /// from here on. Its handler closes it where it is used, on the event
    /// loop, when the channel ends or is given up; nobody else may, because
    /// two closes from two threads can close a descriptor twice, and the
    /// second time it may be someone else's. If no channel is ever made, the
    /// handle closes itself when it is let go of.
    ///
    /// `address` is an address, not a host name: looking the name up again
    /// could lead to another machine, or to the same one by a route the
    /// server doesn't know the client by. It also means one connection
    /// attempt, and so one channel for the handler's state.
    func start(address: SocketAddress, key: String, mode: Mode,
               progress: @escaping (Int64) -> Void, completion: @escaping (Error?) -> Void) {
        let bootstrap = ClientBootstrap(group: TLS.group)
            .connectTimeout(.seconds(15))
            .channelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .channelInitializer { channel in
                do {
                    try channel.pipeline.syncOperations.addHandlers([
                        try NIOSSLClientHandler(context: TLS.context, serverHostname: nil),
                        DataHandler(key: key, mode: mode, progress: progress, completion: completion),
                    ])
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }
        bootstrap.connect(to: address).whenComplete { [weak self] result in
            switch result {
            case .failure(let error):
                completion(error)
            case .success(let channel):
                guard let self else { channel.close(promise: nil); return }
                self.lock.lock()
                self.channel = channel
                let cancelled = self.cancelled
                self.lock.unlock()
                if cancelled { channel.close(promise: nil) }
            }
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let channel = self.channel
        lock.unlock()
        channel?.close(promise: nil)
    }
}

private final class DataHandler: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let key: String
    private let mode: DataConnection.Mode
    private let progress: (Int64) -> Void
    private var completion: ((Error?) -> Void)?
    private var received: Int64 = 0
    private var sent: Int64 = 0
    private var error: Error?
    /// Set when the connection is to end. The file is not used after that,
    /// although data can still arrive while TLS shuts down.
    private var stopped = false
    private static let chunkSize = 64 * 1024

    init(key: String, mode: DataConnection.Mode, progress: @escaping (Int64) -> Void, completion: @escaping (Error?) -> Void) {
        self.key = key
        self.mode = mode
        self.progress = progress
        self.completion = completion
    }

    func channelActive(context: ChannelHandlerContext) {
        context.writeAndFlush(wrapOutboundOut(Encode.command("TRANSFER", [key], allocator: context.channel.allocator)), promise: nil)
        if case .upload = mode { sendNext(context: context) }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !stopped, case .download(let handle, let expected) = mode else { return }
        let buffer = unwrapInboundIn(data)
        let take = Int(min(Int64(buffer.readableBytes), max(0, expected - received)))
        guard take > 0 else { return }
        do {
            try handle.write(contentsOf: Data(buffer.readableBytesView.prefix(take)))
        } catch {
            self.error = error
            stop()
            context.close(promise: nil)
            return
        }
        received += Int64(take)
        progress(Int64(take))
        if received >= expected {
            stop()
            context.close(promise: nil)
        }
    }

    private func sendNext(context: ChannelHandlerContext) {
        guard !stopped, case .upload(let handle, let remaining) = mode else { return }
        let left = remaining - sent
        guard left > 0 else {
            // Everything is written; the server closes the connection once it has it all.
            return
        }
        let data: Data
        do {
            data = try handle.read(upToCount: Int(min(Int64(Self.chunkSize), left))) ?? Data()
        } catch {
            self.error = error
            stop()
            context.close(promise: nil)
            return
        }
        guard !data.isEmpty else {
            self.error = ConnectionError("The local file got shorter during the upload.")
            stop()
            context.close(promise: nil)
            return
        }
        var buffer = context.channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        let count = Int64(data.count)
        context.writeAndFlush(wrapOutboundOut(buffer)).whenComplete { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.sent += count
                self.progress(count)
                self.sendNext(context: context)
            case .failure(let error):
                self.error = self.error ?? error
            }
        }
    }

    /// Stops using the file and closes it. Only this handler uses it once the
    /// connection is started, so this is the place. More than once does no harm.
    private func stop() {
        stopped = true
        switch mode {
        case .download(let handle, _), .upload(let handle, _): try? handle.close()
        }
    }

    /// A close asked for from outside: the transfer was stopped.
    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        stop()
        context.close(mode: mode, promise: promise)
    }

    /// Also reached for a channel that was closed before it became active,
    /// which gets no `channelInactive`.
    func handlerRemoved(context: ChannelHandlerContext) {
        stop()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // The server ending the stream without a TLS close_notify is normal here.
        if let sslError = error as? NIOSSLError, case .uncleanShutdown = sslError {
            return
        }
        self.error = self.error ?? error
        stop()
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        var result = error
        switch mode {
        case .download(_, let expected):
            if result == nil && received < expected { result = ConnectionError("The transfer was interrupted.") }
        case .upload(_, let remaining):
            if result == nil && sent < remaining { result = ConnectionError("The transfer was interrupted.") }
        }
        stop()
        completion?(result)
        completion = nil
        context.fireChannelInactive()
    }
}
