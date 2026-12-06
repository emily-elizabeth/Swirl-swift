import XCTest
@testable import SwirlServer

/// Tests of the file store against a folder on disk. They need no running server.
final class FileStoreTests: XCTestCase {
    private var base: URL!
    private var store: FileStore!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("swirl-files-\(UUID().uuidString)")
        let root = base.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = FileStore(root: root, showDotFiles: false)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: base)
    }

    /// Creates a folder with two files outside the share and links both the
    /// folder and one of the files into it.
    private func linkIntoShare() throws {
        let outside = base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data(count: 5000).write(to: outside.appendingPathComponent("big.bin"))
        try Data(count: 10).write(to: outside.appendingPathComponent("small.bin"))
        try FileManager.default.createSymbolicLink(at: store.root.appendingPathComponent("Linked"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: store.root.appendingPathComponent("linked.bin"),
                                                   withDestinationURL: outside.appendingPathComponent("big.bin"))
    }

    func testSymlinkedFolderIsListedAsAFolder() throws {
        try linkIntoShare()
        let entry = try XCTUnwrap(store.list(path: "/", viewDropBoxes: true).first { $0.path == "/Linked" })
        XCTAssertEqual(entry.type, .directory)
        XCTAssertEqual(entry.size, 2)
        XCTAssertEqual(store.list(path: "/Linked", viewDropBoxes: true).map(\.path), ["/Linked/big.bin", "/Linked/small.bin"])
    }

    func testSymlinkedFileHasTheSizeOfItsTarget() throws {
        try linkIntoShare()
        let entry = try XCTUnwrap(store.list(path: "/", viewDropBoxes: true).first { $0.path == "/linked.bin" })
        XCTAssertEqual(entry.type, .file)
        XCTAssertEqual(entry.size, 5000)
        XCTAssertEqual(FileStore.size(of: store.url(for: "/linked.bin")), 5000)
    }

    func testRelativeLinkAndChainOfLinks() throws {
        try linkIntoShare()
        let root = store.root.path
        try FileManager.default.createSymbolicLink(atPath: root + "/relative", withDestinationPath: "../outside")
        try FileManager.default.createSymbolicLink(atPath: root + "/chain.bin", withDestinationPath: "linked.bin")
        let entries = store.list(path: "/", viewDropBoxes: true)
        XCTAssertEqual(entries.first { $0.path == "/relative" }?.type, .directory)
        XCTAssertEqual(entries.first { $0.path == "/chain.bin" }?.size, 5000)
    }

    /// /tmp is itself a link to /private/tmp on macOS.
    func testLinkToASystemFolderThatIsALinkItself() throws {
        try FileManager.default.createSymbolicLink(atPath: store.root.path + "/Scratch", withDestinationPath: "/tmp")
        XCTAssertEqual(store.list(path: "/", viewDropBoxes: true).first?.type, .directory)
    }

    func testLinksThatCannotBeFollowedAreListedAsFiles() throws {
        let root = store.root.path
        try FileManager.default.createSymbolicLink(atPath: root + "/dangling", withDestinationPath: "../gone")
        try FileManager.default.createSymbolicLink(atPath: root + "/loop", withDestinationPath: "loop")
        let entries = store.list(path: "/", viewDropBoxes: true)
        XCTAssertEqual(entries.map(\.path), ["/dangling", "/loop"])
        XCTAssertEqual(entries.map(\.type), [.file, .file])
    }

    func testSearchReportsALinkedFolderButStaysOutOfIt() throws {
        try linkIntoShare()
        let found = store.search("bin", includeDropBoxes: true).map(\.path)
        XCTAssertEqual(found, ["/linked.bin"])
        XCTAssertEqual(store.search("Linked", includeDropBoxes: true).first { $0.path == "/Linked" }?.type, .directory)
    }
}
