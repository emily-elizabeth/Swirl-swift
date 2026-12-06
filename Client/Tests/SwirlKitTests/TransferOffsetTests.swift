import XCTest
@testable import SwirlKit

/// How the session takes the offset a server sends in 400 Transfer Ready.
/// No server is involved: the messages are fed to the session directly, and
/// each transfer is cancelled before its transfer connection could come up.
final class TransferOffsetTests: XCTestCase {
    private let megabyte = 1_048_576
    private let remote = "/Uploads/a.bin"
    private var folder: URL!
    private var session: WiredSession!

    private var partial: URL { folder.appendingPathComponent("a.bin.WiredTransfer") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("swirl-offset-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        session = WiredSession(identity: .init(nick: "Test"), downloadsFolder: folder, queue: DispatchQueue(label: "offset-tests"))
    }

    override func tearDown() {
        session = nil
        try? FileManager.default.removeItem(at: folder)
    }

    /// Answers the transfer that is waiting with a 400 at `offset` and returns the state that gives.
    /// An upload sends its PUT only once the file's checksum is there, and
    /// a 400 before that need not be taken, so this tries for a while.
    private func answerReady(at offset: Int, path: String? = nil) -> TransferItem.State? {
        let deadline = Date().addingTimeInterval(5)
        var state: TransferItem.State?
        repeat {
            if state != nil { Thread.sleep(forTimeInterval: 0.02) }
            state = session.queue.sync {
                session.handle(WiredMessage(code: 400, fields: [path ?? remote, String(offset), "key"]))
                return session.transfers.first?.state
            }
        } while state == .preparing && Date() < deadline
        session.queue.sync { session.transfers.first.map { session.cancel($0.id) } }
        return state
    }

    private func startDownload(listedSize: String) {
        session.queue.sync {
            let item: FileItem? = FileItem(message: WiredMessage(code: 410, fields: [remote, "0", listedSize]))
            if let item { session.download(item) }
        }
    }

    /// Starts a download over a partial file of one megabyte, answers the STAT
    /// with the matching checksum and waits until the client has asked to resume.
    private func startResume() throws {
        try Data(count: megabyte).write(to: partial)
        startDownload(listedSize: "2000000")
        let checksum = Wired.checksum(of: partial)
        session.queue.sync {
            session.handle(WiredMessage(code: 402, fields: [remote, "0", "2000000", "", "", checksum, ""]))
        }
        let deadline = Date().addingTimeInterval(5)
        while session.queue.sync(execute: { session.transfers.first?.offset }) != Int64(megabyte), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertEqual(session.queue.sync { session.transfers.first?.offset }, Int64(megabyte))
    }

    private func isFailed(_ state: TransferItem.State?) -> Bool {
        if case .failed = state { return true }
        return false
    }

    func testFreshDownloadStartsAtZero() {
        startDownload(listedSize: "1000")
        XCTAssertEqual(answerReady(at: 0), .connecting)
    }

    func testNegativeOffsetFailsTheTransfer() {
        startDownload(listedSize: "1000")
        XCTAssertTrue(isFailed(answerReady(at: -1)))
    }

    func testFreshDownloadCannotStartLater() {
        startDownload(listedSize: "1000")
        XCTAssertTrue(isFailed(answerReady(at: 500)))
    }

    func testPartialFileThatWasNotVerifiedIsNotKept() throws {
        try Data(count: 300).write(to: partial)
        startDownload(listedSize: "1000")
        XCTAssertTrue(isFailed(answerReady(at: 300)))
        XCTAssertEqual(Wired.fileSize(partial), 300)
    }

    func testResumeAtTheRequestedOffset() throws {
        try startResume()
        XCTAssertEqual(answerReady(at: megabyte), .connecting)
        XCTAssertEqual(Wired.fileSize(partial), Int64(megabyte))
    }

    func testResumeAtASmallerOffsetCutsThePartialFile() throws {
        try startResume()
        XCTAssertEqual(answerReady(at: 500_000), .connecting)
        XCTAssertEqual(Wired.fileSize(partial), 500_000)
    }

    func testResumePastTheRequestedOffsetFailsAndLeavesTheFile() throws {
        try startResume()
        XCTAssertTrue(isFailed(answerReady(at: megabyte + 1)))
        XCTAssertEqual(Wired.fileSize(partial), Int64(megabyte))
    }

    func testListedSizeAtTheEdgeOfTheNumberRange() {
        startDownload(listedSize: String(Int64.min))
        XCTAssertEqual(answerReady(at: 0), .connecting)
    }

    func testUploadOffsetWithinTheFile() throws {
        let local = folder.appendingPathComponent("up.bin")
        try Data(count: 1000).write(to: local)
        session.queue.sync { session.upload(local, to: "/Uploads") }
        XCTAssertEqual(answerReady(at: 1000, path: "/Uploads/up.bin"), .connecting)
    }

    func testUploadOffsetPastTheFileFails() throws {
        let local = folder.appendingPathComponent("up.bin")
        try Data(count: 1000).write(to: local)
        session.queue.sync { session.upload(local, to: "/Uploads") }
        XCTAssertTrue(isFailed(answerReady(at: 1001, path: "/Uploads/up.bin")))
    }
}
