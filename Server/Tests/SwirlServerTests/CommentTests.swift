import XCTest
@testable import SwirlServer

/// Tests of the comments file in a temporary folder. They need no running server.
final class CommentTests: XCTestCase {
    private var root: URL!
    private var store: FileStore!
    private var commentsFile: URL { root.appendingPathComponent(".wired/comments") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("swirl-comments-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".wired"), withIntermediateDirectories: true)
        store = FileStore(root: root, showDotFiles: false)
        for name in ["a.txt", "b.txt"] { try Data().write(to: root.appendingPathComponent(name)) }
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func comment(_ name: String) -> String { store.comment(for: root.appendingPathComponent(name)) }

    private func write(_ text: String) throws { try Data(text.utf8).write(to: commentsFile) }

    func testReadsTheOriginalServersFile() throws {
        try write("a.txt\u{1C}first\u{1D}b.txt\u{1C}second\u{1D}")
        XCTAssertEqual(comment("a.txt"), "first")
        XCTAssertEqual(comment("b.txt"), "second")
    }

    /// The original server stores an RS in a comment as it comes.
    func testAnOriginalFileIsOnlySplitAtItsOwnSeparator() throws {
        try write("a.txt\u{1C}one\u{1E}two\u{1D}x\u{1E}b.txt\u{1C}other\u{1D}")
        XCTAssertEqual(comment("a.txt"), "one\u{1E}two")
        XCTAssertEqual(comment("b.txt"), "")
    }

    func testReadsTheFileVersion10Wrote() throws {
        try write("a.txt\u{1C}first\u{1E}b.txt\u{1C}second\u{1E}")
        XCTAssertEqual(comment("a.txt"), "first")
        XCTAssertEqual(comment("b.txt"), "second")
    }

    /// Version 1.0 stored GS and FS in a comment as they came.
    func testAVersion10FileIsOnlySplitAtItsOwnSeparator() throws {
        try write("a.txt\u{1C}x\u{1D}b.txt\u{1C}injected\u{1E}")
        XCTAssertEqual(comment("a.txt"), "x\u{1D}b.txt injected")
        XCTAssertEqual(comment("b.txt"), "")
    }

    func testAVersion10FileIsRewrittenInTheOriginalFormat() throws {
        try write("a.txt\u{1C}first\u{1E}b.txt\u{1C}second\u{1E}")
        try store.setComment("third", for: root.appendingPathComponent("b.txt"))
        XCTAssertEqual(try Data(contentsOf: commentsFile), Data("a.txt\u{1C}first\u{1D}b.txt\u{1C}third\u{1D}".utf8))
    }

    func testARecordWithoutACommentPartIsSkipped() throws {
        try write("broken\u{1D}a.txt\u{1C}first")
        XCTAssertEqual(comment("a.txt"), "first")
    }

    func testWritesTheOriginalServersFormat() throws {
        try store.setComment("first", for: root.appendingPathComponent("a.txt"))
        try store.setComment("second", for: root.appendingPathComponent("b.txt"))
        XCTAssertEqual(try Data(contentsOf: commentsFile), Data("a.txt\u{1C}first\u{1D}b.txt\u{1C}second\u{1D}".utf8))
    }

    func testAnEmptyCommentRemovesTheRecordAndThenTheFile() throws {
        try store.setComment("first", for: root.appendingPathComponent("a.txt"))
        try store.setComment("second", for: root.appendingPathComponent("b.txt"))
        try store.setComment("", for: root.appendingPathComponent("a.txt"))
        XCTAssertEqual(try Data(contentsOf: commentsFile), Data("b.txt\u{1C}second\u{1D}".utf8))
        try store.setComment("", for: root.appendingPathComponent("b.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: commentsFile.path))
    }

    func testSeparatorsInACommentCannotStartAnotherRecord() throws {
        try store.setComment("hello\u{1E}b.txt\u{1C}injected\u{1D}more\0end", for: root.appendingPathComponent("a.txt"))
        XCTAssertEqual(comment("a.txt"), "hello b.txt injected more end")
        XCTAssertEqual(comment("b.txt"), "")
    }

    func testANameWithASeparatorGetsNoComment() {
        for name in ["odd\u{1C}name", "odd\u{1D}name", "odd\u{1E}name"] {
            XCTAssertThrowsError(try store.setComment("x", for: root.appendingPathComponent(name)), name.debugDescription)
        }
    }

    func testACommentMovesWithItsItem() throws {
        try store.setComment("first", for: root.appendingPathComponent("a.txt"))
        store.moveComment(from: root.appendingPathComponent("a.txt"), to: root.appendingPathComponent("c.txt"))
        XCTAssertEqual(comment("a.txt"), "")
        XCTAssertEqual(comment("c.txt"), "first")
    }
}
