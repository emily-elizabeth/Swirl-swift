import XCTest
@testable import SwirlServer

/// What MOVE takes for "the destination is the source under another spelling".
final class RenameTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("swirl-rename-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file("a"))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func file(_ name: String) -> URL { root.appendingPathComponent(name) }

    func testAnotherSpellingOfTheNameIsTheSameEntry() throws {
        // Only on a volume that ignores case does "A" exist at all.
        try XCTSkipUnless(FileManager.default.fileExists(atPath: file("A").path), "the volume tells case apart")
        XCTAssertTrue(FileStore.isSameEntry(file("a"), file("A")))
    }

    func testAnotherFileIsNotTheSameEntry() throws {
        try Data("x".utf8).write(to: file("b"))
        XCTAssertFalse(FileStore.isSameEntry(file("a"), file("b")))
    }

    func testAHardLinkIsNotTheSameEntry() throws {
        try FileManager.default.linkItem(at: file("a"), to: file("b"))
        try FileManager.default.linkItem(at: file("a"), to: root.appendingPathComponent("sub/a"))
        XCTAssertFalse(FileStore.isSameEntry(file("a"), file("b")))
        XCTAssertFalse(FileStore.isSameEntry(file("a"), root.appendingPathComponent("sub/a")))
    }

    func testASymbolicLinkIsNotTheSameEntry() throws {
        try FileManager.default.createSymbolicLink(at: file("link"), withDestinationURL: file("a"))
        XCTAssertFalse(FileStore.isSameEntry(file("link"), file("a")))
    }

    func testAMissingDestinationIsNotTheSameEntry() {
        XCTAssertFalse(FileStore.isSameEntry(file("a"), file("missing")))
    }
}
