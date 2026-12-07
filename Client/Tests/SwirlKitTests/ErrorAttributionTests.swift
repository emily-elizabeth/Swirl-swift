import XCTest
@testable import SwirlKit

/// Which command a 5xx error is reported for. Wired errors name no command, so
/// the session works it out. No server is involved: commands go nowhere and
/// the replies are fed to the session directly.
final class ErrorAttributionTests: XCTestCase {
    private var folder: URL!
    private var session: WiredSession!
    private var errors: [String] = []

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("swirl-errors-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        session = WiredSession(identity: .init(nick: "Test"), downloadsFolder: folder, queue: DispatchQueue(label: "error-tests"))
        errors = []
        session.onEvent = { [unowned self] event in
            if case .error(let text) = event { self.errors.append(text) }
        }
    }

    override func tearDown() {
        session.queue.sync { session.transfers.forEach { session.cancel($0.id) } }
        session = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func onQueue<T>(_ work: () -> T) -> T { session.queue.sync(execute: work) }

    private func receive(_ code: Int, _ fields: String...) {
        onQueue { session.handle(WiredMessage(code: code, fields: fields)) }
    }

    private func download(_ path: String) {
        onQueue {
            let item: FileItem? = FileItem(message: WiredMessage(code: 410, fields: [path, "0", "1000"]))
            if let item { session.download(item) }
        }
    }

    private func state(of path: String) -> TransferItem.State? {
        onQueue { session.transfers.first { $0.remotePath == path }?.state }
    }

    /// Answers the transfer of `path` with a 400 and returns the state that
    /// gives, read before the transfer connection it starts could fail.
    /// An upload sends its PUT only once the file's checksum is there, and
    /// a 400 before that need not be taken, so this tries for a while.
    private func stateAfterReady(_ path: String) -> TransferItem.State? {
        let deadline = Date().addingTimeInterval(5)
        var state: TransferItem.State?
        repeat {
            if state != nil { Thread.sleep(forTimeInterval: 0.02) }
            state = onQueue {
                session.handle(WiredMessage(code: 400, fields: [path, "0", "key"]))
                return session.transfers.first { $0.remotePath == path }?.state
            }
        } while state == .preparing && Date() < deadline
        return state
    }

    private func isFailed(_ state: TransferItem.State?) -> Bool {
        if case .failed = state { return true }
        return false
    }

    func testErrorIsReportedForTheCommandAndNotForTheListingSentAfterIt() {
        onQueue { session.createFolder("/Uploads/new") }        // FOLDER, PING, LIST
        receive(516, "Permission Denied")
        XCTAssertEqual(errors, ["New folder /Uploads/new: Permission Denied"])
        XCTAssertEqual(onQueue { session.listings["/Uploads"]?.loading }, true)
        receive(202, "Pong")
        receive(411, "/Uploads", "0")
        XCTAssertEqual(onQueue { session.listings["/Uploads"]?.loading }, false)
        XCTAssertEqual(errors.count, 1)
    }

    func testListingCallbackSurvivesTheErrorOfAnotherCommand() {
        var listed = false
        onQueue {
            session.delete("/Uploads/gone")                     // DELETE, PING, LIST
            session.list("/Uploads") { _ in listed = true }
        }
        receive(520, "File or Directory Not Found")
        XCTAssertEqual(errors, ["Delete /Uploads/gone: File or Directory Not Found"])
        XCTAssertFalse(listed)
        receive(202, "Pong")
        receive(411, "/Uploads", "0")
        XCTAssertTrue(listed)
    }

    func testEachOfSeveralDownloadsGetsItsOwnReply() {
        download("/Uploads/a.bin")
        download("/Uploads/b.bin")
        receive(520, "File or Directory Not Found")
        XCTAssertTrue(isFailed(state(of: "/Uploads/a.bin")))
        XCTAssertEqual(state(of: "/Uploads/b.bin"), .preparing)
        XCTAssertEqual(stateAfterReady("/Uploads/b.bin"), .connecting)
        XCTAssertEqual(errors, [])
    }

    func testAnErrorOnlySomeCommandsProduceSkipsTheOthers() {
        onQueue {
            session.list("/Uploads")
            session.sendPrivateMessage("hello", to: 5)
        }
        receive(512, "Client Not Found")
        XCTAssertEqual(errors, ["Private message User 5: Client Not Found"])
        XCTAssertEqual(onQueue { session.listings["/Uploads"]?.loading }, true)
    }

    /// A command without a reply is closed by the 202 for the PING sent
    /// behind it, so it isn't blamed for what comes after.
    func testSilentCommandIsSettledByThePingBehindIt() {
        onQueue { session.sendPrivateMessage("hello", to: 5) }
        receive(202, "Pong")
        onQueue { session.sendPrivateMessage("hello", to: 6) }
        receive(512, "Client Not Found")
        XCTAssertEqual(errors, ["Private message User 6: Client Not Found"])
    }

    func testCommandsThatWereAnsweredAreNotBlamedLater() {
        onQueue { session.list("/Uploads") }
        receive(411, "/Uploads", "0")
        onQueue { session.setComment("x", for: "/Uploads/a.bin") }
        receive(516, "Permission Denied")
        XCTAssertEqual(errors, ["Comment /Uploads/a.bin: Permission Denied"])
    }

    func testTwoListingsOfOnePathAreAnsweredInTurn() {
        onQueue {
            session.list("/Uploads")
            session.list("/Uploads")
        }
        receive(411, "/Uploads", "0")
        receive(520, "File or Directory Not Found")
        XCTAssertEqual(errors, ["List /Uploads: File or Directory Not Found"])
        receive(520, "File or Directory Not Found")
        XCTAssertEqual(errors.last, "File or Directory Not Found")
    }

    func testAnErrorAnyCommandCanCauseGoesToTheOldestOpenOne() {
        onQueue {
            session.list("/Uploads")
            session.postNews("hello")
        }
        receive(500, "Command Failed")
        XCTAssertEqual(errors, ["List /Uploads: Command Failed"])
    }

    func testUploadingIntoFoldersThatExistStaysQuiet() throws {
        let local = folder.appendingPathComponent("album")
        try FileManager.default.createDirectory(at: local.appendingPathComponent("disc"), withIntermediateDirectories: true)
        try Data(count: 100).write(to: local.appendingPathComponent("disc/track.bin"))
        onQueue { session.upload(local, to: "/Uploads") }       // FOLDER album, PING, FOLDER album/disc, PING; the PUT follows
        receive(521, "File or Directory Exists")
        receive(202, "Pong")
        receive(521, "File or Directory Exists")
        receive(202, "Pong")
        XCTAssertEqual(errors, [])
        XCTAssertEqual(state(of: "/Uploads/album/disc/track.bin"), .preparing)
        XCTAssertEqual(stateAfterReady("/Uploads/album/disc/track.bin"), .connecting)
    }
}
