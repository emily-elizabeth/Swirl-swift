import Foundation
import NIOCore

/// A file transfer from the moment it is requested until it ends (RFC 2 §4.2).
final class Transfer {
    enum Kind { case download, upload }
    /// `preparing`: an upload whose partial file is still being checked. It
    /// already counts as the upload of its file and against the client's
    /// limit, but can't be given a slot yet.
    enum State { case preparing, queued, waiting, running }

    let kind: Kind
    let client: Client
    let path: String
    /// Downloads: the file. Uploads: the partial ".WiredTransfer" file.
    let url: URL
    /// Uploads only: where the file goes once complete.
    let finalURL: URL?
    /// Uploads only: `FileStore.collisionKey` of the partial and the final
    /// file. No other upload may name either while this one exists.
    let claims: Set<String>
    let size: Int64
    private(set) var offset: Int64
    let speedLimit: Int

    var state: State
    var lastQueuePosition = -1
    var key = ""
    var timeout: Scheduled<Void>?
    var channel: Channel?
    var handle: FileHandle?
    var transferred: Int64
    var startDate = Date()
    var finished = false
    /// While running: since when the server has been waiting for the client to
    /// send or take data. Nil while it is the server's turn: reading or
    /// writing the file, or pausing to keep to a speed limit.
    var waitingSince: NIODeadline?
    /// Whether the file was inside a drop box when the transfer was requested.
    var inDropBox = false

    init(kind: Kind, client: Client, path: String, url: URL, finalURL: URL?, size: Int64, offset: Int64, speedLimit: Int,
         state: State = .queued, claims: Set<String> = []) {
        self.kind = kind
        self.client = client
        self.path = path
        self.url = url
        self.finalURL = finalURL
        self.claims = claims
        self.size = size
        self.offset = offset
        self.speedLimit = speedLimit
        self.state = state
        self.transferred = offset
    }

    /// Sets where a transfer that hasn't started yet will begin.
    func setStartOffset(_ offset: Int64) {
        self.offset = offset
        transferred = offset
    }

    var holdsSlot: Bool { state == .waiting || state == .running }

    var sessionBytes: Int64 { transferred - offset }

    static let maximumChunkSize = 64 * 1024

    /// How much of a file is read and sent, or written, at a time. Under a
    /// speed limit it is what the limit allows in a second, so that a slow
    /// transfer trickles instead of moving 64 KiB or more and then nothing
    /// for as long as that takes to pay off, which looks like a stall.
    var chunkSize: Int {
        speedLimit > 0 ? min(Self.maximumChunkSize, speedLimit) : Self.maximumChunkSize
    }

    /// Set while a job on the thread pool is reading or writing `handle`.
    private var usingFile = false
    private var closeFileWhenFree = false

    /// To be called on the event loop before `handle` is given to the thread
    /// pool. One job at a time: the next is started when the last has come back.
    func fileJobStarted() {
        assert(!usingFile)
        usingFile = true
    }

    /// To be called on the event loop when the job has come back.
    func fileJobDone() {
        usingFile = false
        if closeFileWhenFree { closeFile() }
    }

    /// Closes the file, now or when the thread pool has stopped using it:
    /// a descriptor closed under a read or write may by then belong to
    /// another file.
    func closeFile() {
        guard !usingFile else { closeFileWhenFree = true; return }
        closeFileWhenFree = false
        try? handle?.close()
        handle = nil
    }

    var speed: Int {
        let elapsed = Date().timeIntervalSince(startDate)
        guard state == .running, elapsed > 0.5 else { return 0 }
        return Int(Double(sessionBytes) / elapsed)
    }

    /// How long to pause to stay under `speedLimit` bytes per second.
    var throttleDelay: TimeAmount {
        guard speedLimit > 0 else { return .zero }
        let expected = Double(sessionBytes) / Double(speedLimit)
        let actual = Date().timeIntervalSince(startDate)
        let wait = expected - actual
        return wait > 0.001 ? .milliseconds(Int64(wait * 1000)) : .zero
    }

    /// `path RS transferred RS size RS speed`, for 308 Client Information.
    var infoField: String {
        [path, String(transferred), String(size), String(speed)].joined(separator: Wired.rs)
    }

    static func makeKey() -> String {
        var rng = SystemRandomNumberGenerator()
        return (0..<20).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &rng)) }.joined()
    }
}

extension WiredServer {
    func enqueue(_ transfer: Transfer) {
        transfers.append(transfer)
        rescheduleTransfers()
    }

    /// Puts a `preparing` upload at the end of the queue, to start at `offset`.
    func enqueuePrepared(_ transfer: Transfer, at offset: Int64) {
        transfer.setStartOffset(offset)
        transfer.state = .queued
        // Behind everything queued while it was being checked, so that no
        // queue position that was already sent goes up.
        transfers.removeAll { $0 === transfer }
        transfers.append(transfer)
        rescheduleTransfers()
    }

    func transferCount(for client: Client, kind: Transfer.Kind) -> Int {
        transfers.filter { $0.client === client && $0.kind == kind }.count
    }

    /// Hands out free slots in queue order and tells everyone else where they stand.
    func rescheduleTransfers() {
        for kind in [Transfer.Kind.download, .upload] {
            let limit = kind == .download ? config.totalDownloads : config.totalUploads
            var active = transfers.filter { $0.kind == kind && $0.holdsSlot }.count
            var position = 0
            for t in transfers where t.kind == kind && t.state == .queued {
                if limit <= 0 || active < limit {
                    activate(t)
                    active += 1
                } else {
                    position += 1
                    if t.lastQueuePosition != position {
                        t.lastQueuePosition = position
                        t.client.send(.transferQueued, [t.path, String(position)])
                    }
                }
            }
        }
    }

    private func activate(_ t: Transfer) {
        t.state = .waiting
        t.key = Transfer.makeKey()
        t.client.send(.transferReady, [t.path, String(t.offset), t.key])
        guard let timeout = transferTimeout else { return }
        t.timeout = loop.scheduleTask(in: timeout) { [weak self, weak t] in
            guard let self, let t, t.state == .waiting else { return }
            Log.info("Transfer of \(t.path) for \(t.client.nick) timed out waiting for a connection")
            self.removeTransfer(t)
        }
    }

    func removeTransfer(_ t: Transfer) {
        guard let index = transfers.firstIndex(where: { $0 === t }) else { return }
        transfers.remove(at: index)
        t.finished = true
        t.timeout?.cancel()
        t.closeFile()
        t.channel?.close(promise: nil)
        rescheduleTransfers()
    }

    // MARK: Transfer connections

    /// Called when a connection to the transfer port sends `TRANSFER key`.
    func transferConnected(key: String, channel: Channel) -> Transfer? {
        guard let t = transfers.first(where: { $0.state == .waiting && $0.key == key }) else { return nil }
        // The key travels over the client's own control connection; also insist
        // that the transfer comes from the same address.
        guard WiredServer.ipString(channel.remoteAddress) == t.client.ip else { return nil }
        t.timeout?.cancel()
        t.state = .running
        t.channel = channel
        t.startDate = Date()

        do {
            switch t.kind {
            case .download:
                let handle = try FileHandle(forReadingFrom: t.url)
                try handle.seek(toOffset: UInt64(t.offset))
                t.handle = handle
                Log.info("\(t.client.nick) started downloading \(t.path) at \(t.offset)/\(t.size)")
                sendNextChunk(t)
            case .upload:
                if !FileManager.default.fileExists(atPath: t.url.path) {
                    _ = FileManager.default.createFile(atPath: t.url.path, contents: nil)
                }
                let handle = try FileHandle(forWritingTo: t.url)
                try handle.truncate(atOffset: UInt64(t.offset))
                try handle.seek(toOffset: UInt64(t.offset))
                t.handle = handle
                t.waitingSince = .now()
                Log.info("\(t.client.nick) started uploading \(t.path) at \(t.offset)/\(t.size)")
                if t.transferred >= t.size { finishUpload(t) }
            }
        } catch {
            Log.info("Could not open \(t.url.path): \(error)")
            removeTransfer(t)
            return nil
        }
        return t
    }

    func transferDisconnected(_ t: Transfer) {
        guard !t.finished else { return }
        Log.info("Transfer of \(t.path) for \(t.client.nick) stopped at \(t.transferred)/\(t.size)")
        removeTransfer(t)
    }

    /// `transferTimeout` from the settings, nil if it is 0 (no limit).
    var transferTimeout: TimeAmount? {
        config.transferTimeout > 0 ? .seconds(Int64(config.transferTimeout)) : nil
    }

    /// Ends running transfers that have waited for their client longer than
    /// `transferTimeout`, so that they don't keep their slots. A download
    /// waits until the client has taken a whole chunk.
    func removeStalledTransfers() {
        guard let timeout = transferTimeout else { return }
        let cutoff = NIODeadline.now() - timeout
        for t in transfers where t.state == .running {
            guard let since = t.waitingSince, since < cutoff else { continue }
            Log.info("Transfer of \(t.path) for \(t.client.nick) stalled at \(t.transferred)/\(t.size)")
            removeTransfer(t)
        }
    }

    // MARK: Downloads

    private func sendNextChunk(_ t: Transfer) {
        guard !t.finished, let channel = t.channel, channel.isActive, let handle = t.handle else { return }
        t.waitingSince = nil
        let count = t.chunkSize
        t.fileJobStarted()
        threadPool.runIfActive(eventLoop: loop) { () throws -> Data in
            try handle.read(upToCount: count) ?? Data()
        }.whenComplete { [weak self] result in
            t.fileJobDone()
            guard let self, !t.finished else { return }
            switch result {
            case .failure:
                self.removeTransfer(t)
            case .success(let data) where data.isEmpty:
                Log.info("\(t.client.nick) finished downloading \(t.path)")
                t.finished = true
                channel.close(promise: nil)
                self.removeTransfer(t)
            case .success(let data):
                var buffer = channel.allocator.buffer(capacity: data.count)
                buffer.writeBytes(data)
                t.transferred += Int64(data.count)
                t.waitingSince = .now()
                channel.writeAndFlush(buffer).whenComplete { result in
                    guard case .success = result else { self.removeTransfer(t); return }
                    t.waitingSince = nil
                    let delay = t.throttleDelay
                    if delay > .zero {
                        self.loop.scheduleTask(in: delay) { self.sendNextChunk(t) }
                    } else {
                        self.sendNextChunk(t)
                    }
                }
            }
        }
    }

    // MARK: Uploads

    /// Writes received bytes; `completion(true)` means "ready for more".
    func writeUpload(_ t: Transfer, _ buffer: ByteBuffer, completion: @escaping (Bool) -> Void) {
        guard !t.finished, let handle = t.handle else { completion(false); return }
        let remaining = t.size - t.transferred
        guard remaining > 0 else { completion(true); return }
        let count = min(Int64(buffer.readableBytes), remaining)
        let data = Data(buffer.readableBytesView.prefix(Int(count)))
        t.waitingSince = nil
        t.fileJobStarted()
        threadPool.runIfActive(eventLoop: loop) {
            try handle.write(contentsOf: data)
        }.whenComplete { [weak self] result in
            t.fileJobDone()
            guard let self, !t.finished else { completion(false); return }
            guard case .success = result else {
                Log.info("Write failed for upload \(t.path)")
                self.removeTransfer(t)
                completion(false)
                return
            }
            t.transferred += count
            if t.transferred >= t.size {
                // No job is out here, so this closes the file before it renames it.
                self.finishUpload(t)
                completion(false)
                return
            }
            let ready = {
                t.waitingSince = .now()
                completion(true)
            }
            let delay = t.throttleDelay
            if delay > .zero {
                self.loop.scheduleTask(in: delay, ready)
            } else {
                ready()
            }
        }
    }

    private func finishUpload(_ t: Transfer) {
        t.closeFile()
        if let finalURL = t.finalURL {
            if FileManager.default.fileExists(atPath: finalURL.path) {
                Log.info("Upload of \(t.path) finished but a file appeared at that path; leaving \(t.url.lastPathComponent)")
            } else {
                do {
                    try FileManager.default.moveItem(at: t.url, to: finalURL)
                    Log.info("\(t.client.nick) finished uploading \(t.path)")
                } catch {
                    Log.info("Could not finalize upload \(t.path): \(error)")
                }
            }
        }
        t.finished = true
        t.channel?.close(promise: nil)
        removeTransfer(t)
        refreshStatistics()
    }
}

/// Pipeline handler for the transfer port: reads the `TRANSFER key` line, then
/// either streams a file out or writes incoming bytes to disk, pausing reads
/// while disk writes are in flight.
final class TransferHandler: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let server: WiredServer
    private var context: ChannelHandlerContext?
    private var header: ByteBuffer?
    private var transfer: Transfer?
    private var pending: [ByteBuffer] = []
    private var writing = false
    private var readRequested = false
    private var disconnected = false
    private var commandTimeout: Scheduled<Void>?

    init(server: WiredServer) { self.server = server }

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func handlerRemoved(context: ChannelHandlerContext) { self.context = nil }

    func channelActive(context: ChannelHandlerContext) {
        if let timeout = server.transferTimeout {
            let channel = context.channel
            commandTimeout = context.eventLoop.scheduleTask(in: timeout) {
                Log.info("Closing the transfer connection from \(WiredServer.ipString(channel.remoteAddress)): no TRANSFER command in time")
                channel.close(promise: nil)
            }
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        if let transfer {
            if transfer.kind == .upload { pending.append(buffer) }
            return
        }

        if header == nil { header = buffer } else { header!.writeBuffer(&buffer) }
        guard let view = header?.readableBytesView, let eot = view.firstIndex(of: Wired.EOT) else {
            if (header?.readableBytes ?? 0) > 4096 { context.close(promise: nil) }
            return
        }
        let line = header!.readSlice(length: eot - view.startIndex)!
        header!.moveReaderIndex(forwardBy: 1)
        let rest = header!
        header = nil

        guard let command = Command(frame: line), command.name == "TRANSFER",
              let t = server.transferConnected(key: command[0], channel: context.channel) else {
            context.close(promise: nil)
            return
        }
        commandTimeout?.cancel()
        transfer = t
        if t.kind == .upload && rest.readableBytes > 0 { pending.append(rest) }
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        drain()
        context.fireChannelReadComplete()
    }

    private func drain() {
        guard !writing, let t = transfer, t.kind == .upload, !pending.isEmpty else { return }
        writing = true
        var combined = pending.removeFirst()
        while !pending.isEmpty {
            var next = pending.removeFirst()
            combined.writeBuffer(&next)
        }
        // Under a speed limit one chunk is written, and paid for with a pause,
        // at a time. The rest waits here, and nothing more is read from the
        // socket while it does, so the client is slowed down evenly.
        if t.speedLimit > 0, let chunk = combined.readSlice(length: min(t.chunkSize, combined.readableBytes)) {
            if combined.readableBytes > 0 { pending.append(combined) }
            combined = chunk
        }
        // Strong capture: the pipeline may drop this handler on disconnect while a
        // write is still in flight, and the final disconnect step must still run.
        server.writeUpload(t, combined) { more in
            self.writing = false
            guard more else { return }
            self.drain()
            if self.disconnected && !self.writing {
                // The client went away; everything it sent is now on disk.
                self.server.transferDisconnected(t)
                self.transfer = nil
                return
            }
            if !self.writing && self.readRequested {
                self.readRequested = false
                self.context?.read()
            }
        }
    }

    /// Outbound `read` requests (from auto-read) are held back while a disk write is in flight.
    func read(context: ChannelHandlerContext) {
        if writing || !pending.isEmpty {
            readRequested = true
        } else {
            context.read()
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        commandTimeout?.cancel()
        disconnected = true
        // Bytes that arrived just before the disconnect are still written to the
        // partial file, so a later resume starts from the right place.
        if let t = transfer, t.kind == .upload, !pending.isEmpty || writing {
            drain()
        } else {
            if let transfer { server.transferDisconnected(transfer) }
            transfer = nil
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}
