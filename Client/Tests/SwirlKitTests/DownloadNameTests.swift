import XCTest
@testable import SwirlKit

/// Which local files downloads are given. No server is involved: the
/// transfers never get past waiting for one.
final class DownloadNameTests: XCTestCase {
    private var folder: URL!
    private var session: WiredSession!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("swirl-names-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        session = WiredSession(identity: .init(nick: "Test"), downloadsFolder: folder, queue: DispatchQueue(label: "name-tests"))
    }

    override func tearDown() {
        session = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private func download(_ path: String, in session: WiredSession? = nil) {
        let session = session ?? self.session!
        session.queue.sync {
            let item: FileItem? = FileItem(message: WiredMessage(code: 410, fields: [path, "0", "1000"]))
            if let item { session.download(item) }
        }
    }

    private func localNames(of session: WiredSession? = nil) -> [String] {
        let session = session ?? self.session!
        return session.queue.sync { session.transfers.map(\.localURL.lastPathComponent) }
    }

    func testTwoFilesOfTheSameNameGetDifferentLocalFiles() {
        download("/a/report.pdf")
        download("/b/report.pdf")
        download("/c/report.pdf")
        XCTAssertEqual(localNames(), ["report.pdf", "report 2.pdf", "report 3.pdf"])
    }

    func testTheSameFileTwiceGetsTwoLocalFiles() {
        download("/a/report.pdf")
        download("/a/report.pdf")
        XCTAssertEqual(localNames(), ["report.pdf", "report 2.pdf"])
    }

    /// The Mac's volumes don't tell these apart, a Wired server's may.
    func testNamesThatDifferOnlyInCaseGetDifferentLocalFiles() {
        download("/a/README")
        download("/a/readme")
        XCTAssertEqual(localNames(), ["README", "readme 2"])
    }

    /// Each window has a session of its own; they share the downloads folder.
    func testAnotherSessionDoesNotGetTheSameLocalFile() {
        let other = WiredSession(identity: .init(nick: "Other"), downloadsFolder: folder, queue: DispatchQueue(label: "name-tests-2"))
        download("/a/report.pdf")
        download("/a/report.pdf", in: other)
        XCTAssertEqual(localNames(), ["report.pdf"])
        XCTAssertEqual(localNames(of: other), ["report 2.pdf"])
    }

    func testADownloadThatIsOverGivesItsNameBack() {
        download("/a/report.pdf")
        session.queue.sync { session.transfers.forEach { session.cancel($0.id) } }
        download("/a/report.pdf")
        XCTAssertEqual(localNames(), ["report.pdf", "report.pdf"])
    }

    /// The server refuses the GET, for instance at the account's download limit.
    func testADownloadTheServerRefusesGivesItsNameBack() throws {
        try Data(count: 10).write(to: folder.appendingPathComponent("report.pdf.WiredTransfer"))
        download("/a/report.pdf")
        session.queue.sync { session.handle(WiredMessage(code: 523, fields: [])) }
        XCTAssertFalse(session.queue.sync { session.transfers[0].state.isActive })
        download("/a/report.pdf")
        XCTAssertEqual(localNames(), ["report.pdf", "report.pdf"])
    }

    /// The first of two downloads of one file has its 400, the second is refused.
    func testARefusalIsForTheDownloadStillWaitingForItsAnswer() {
        download("/a/report.pdf")
        download("/a/report.pdf")
        let states: [TransferItem.State] = session.queue.sync {
            session.handle(WiredMessage(code: 400, fields: ["/a/report.pdf", "0", "key"]))
            session.handle(WiredMessage(code: 523, fields: []))
            return session.transfers.map(\.state)
        }
        XCTAssertEqual(states[0], .connecting)
        XCTAssertFalse(states[1].isActive)
    }

    /// The first of two downloads of one file is still comparing its partial
    /// file with the server's, so only the second has sent its GET.
    func testAnAnswerIsNotForADownloadThatHasNotAskedYet() throws {
        try Data(count: Wired.checksumLength).write(to: folder.appendingPathComponent("report.pdf.WiredTransfer"))
        let item: FileItem? = FileItem(message: WiredMessage(code: 410, fields: ["/a/report.pdf", "0", "2000000"]))
        let states: [TransferItem.State] = try session.queue.sync {
            session.download(try XCTUnwrap(item))
            session.download(try XCTUnwrap(item))
            session.handle(WiredMessage(code: 523, fields: []))
            return session.transfers.map(\.state)
        }
        XCTAssertEqual(states[0], .preparing)
        XCTAssertFalse(states[1].isActive)
    }

    /// The partial file can't be opened for writing: a folder is in its place.
    func testADownloadThatCannotWriteGivesItsNameBack() throws {
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("report.pdf.WiredTransfer"), withIntermediateDirectories: true)
        download("/a/report.pdf")
        session.queue.sync { session.handle(WiredMessage(code: 400, fields: ["/a/report.pdf", "0", "key"])) }
        XCTAssertFalse(session.queue.sync { session.transfers[0].state.isActive })
        download("/a/report.pdf")
        XCTAssertEqual(localNames(), ["report.pdf", "report.pdf"])
    }

    func testAPartialFileLeftBehindIsPickedUpButOnlyOnce() throws {
        // With the final name taken too, only picking up the partial file gives "report.pdf".
        try Data(count: 10).write(to: folder.appendingPathComponent("report.pdf"))
        try Data(count: 10).write(to: folder.appendingPathComponent("report.pdf.WiredTransfer"))
        download("/a/report.pdf")
        download("/b/report.pdf")
        XCTAssertEqual(localNames(), ["report.pdf", "report 2.pdf"])
    }

    func testAnExistingFileIsNotOverwritten() throws {
        try Data(count: 10).write(to: folder.appendingPathComponent("report.pdf"))
        download("/a/report.pdf")
        XCTAssertEqual(localNames(), ["report 2.pdf"])
    }
}
