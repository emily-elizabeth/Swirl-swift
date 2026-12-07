import XCTest
@testable import SwirlServer

/// Things the original server's clients rely on. No running server is needed.
final class CompatibilityTests: XCTestCase {
    private var root: URL!
    private var store: FileStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("swirl-compat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = FileStore(root: root, showDotFiles: false)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    func testDatesAlwaysHaveANumericOffset() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(WiredDate.string(date, timeZone: try XCTUnwrap(TimeZone(identifier: "UTC"))), "2023-11-14T22:13:20+00:00")
        XCTAssertEqual(WiredDate.string(date, timeZone: try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))), "2023-11-14T23:13:20+01:00")
        // Local mean time, before the place had a time zone: 44 minutes and 30 seconds behind.
        XCTAssertEqual(WiredDate.string(Date(timeIntervalSince1970: 0), timeZone: try XCTUnwrap(TimeZone(identifier: "Africa/Monrovia"))),
                       "1969-12-31T23:15:30-00:44")
        XCTAssertEqual(WiredDate.date("2023-11-14T22:13:20+00:00"), date)
        XCTAssertEqual(WiredDate.date("2023-11-14T22:13:20Z"), date)
    }

    private func make(_ path: String, folder: Bool = false, type: FileType? = nil) throws {
        let url = root.appendingPathComponent(path)
        if folder {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            if let type { try store.setFolderType(type, of: url) }
        } else {
            try Data("x".utf8).write(to: url)
        }
    }

    func testARecursiveListingHasEachFolderFollowedByItsContents() throws {
        try make("a", folder: true)
        try make("a/b", folder: true)
        try make("a/b/deep.txt")
        try make("a/file.txt")
        try make("z.txt")
        XCTAssertEqual(store.listRecursive(path: "/", includeDropBoxes: false).map(\.path),
                       ["/a", "/a/b", "/a/b/deep.txt", "/a/file.txt", "/z.txt"])
        XCTAssertEqual(store.listRecursive(path: "/a/b", includeDropBoxes: false).map(\.path), ["/a/b/deep.txt"])
    }

    func testARecursiveListingLeavesOutWhatIsInADropBox() throws {
        try make("box", folder: true, type: .dropBox)
        try make("box/secret.txt")
        try make("open", folder: true, type: .uploads)
        try make("open/file.txt")
        XCTAssertEqual(store.listRecursive(path: "/", includeDropBoxes: false).map(\.path), ["/box", "/open", "/open/file.txt"])
        XCTAssertEqual(store.listRecursive(path: "/", includeDropBoxes: true).map(\.path),
                       ["/box", "/box/secret.txt", "/open", "/open/file.txt"])
    }

    func testARecursiveListingStopsAtTheOriginalServersDepth() throws {
        let deep = (1...22).map { "d\($0)" }
        try make(deep.joined(separator: "/"), folder: true)
        let listed = store.listRecursive(path: "/", includeDropBoxes: false).map(\.path)
        XCTAssertEqual(listed.count, FileStore.maximumListingDepth)
        XCTAssertEqual(listed.last, "/" + deep.prefix(20).joined(separator: "/"))
    }

    /// A link is listed, and as long as links are listed as files that is
    /// all. Once they are listed as what they lead to, this is the test that
    /// a link back up the tree is not gone into for ever.
    func testARecursiveListingDoesNotFollowALinkBackUp() throws {
        try make("a", folder: true)
        try make("a/file.txt")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("a/up"), withDestinationURL: root)
        XCTAssertEqual(store.listRecursive(path: "/", includeDropBoxes: false).map(\.path), ["/a", "/a/file.txt", "/a/up"])
    }
}
