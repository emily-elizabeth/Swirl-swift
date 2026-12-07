import XCTest
@testable import SwirlServer

/// Tests of the account files in a temporary folder. They need no running server.
final class AccountStoreTests: XCTestCase {
    private var root: URL!
    private var paths: ServerPaths!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("swirl-accounts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        paths = ServerPaths(root: root)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func store() throws -> AccountStore {
        let store = AccountStore(usersURL: paths.users, groupsURL: paths.groups)
        try store.load()
        return store
    }

    private func user(_ name: String) -> UserAccount {
        UserAccount(name: name, password: "", group: "", privileges: .guestDefault)
    }

    private func permissions(of url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    func testNamesThatWouldNotSurviveAReloadAreRefused() {
        for name in ["", "a:b", "a\nb", "#admin", " admin", "admin ", "\tadmin", "a\u{1E}b", "a\0b",
                     "a:\u{301}b", "#\u{301}x", "a\u{2028}b"] {
            XCTAssertFalse(AccountStore.validName(name), name.debugDescription)
        }
        for name in ["admin", "a b", "a#b", "ünï", "x\u{600}", "\u{301}g"] {
            XCTAssertTrue(AccountStore.validName(name), name.debugDescription)
        }
    }

    /// A ":" next to certain marks is one Character with them. Read by
    /// Character, the fields behind it would move by one place.
    func testNamesWithMarksNextToTheSeparatorComeBackUnchanged() throws {
        var privileges = Privileges.none
        privileges[.kickUsers] = 1
        let accounts = try store()
        try accounts.createGroup(GroupAccount(name: "\u{301}g", privileges: privileges))
        try accounts.createUser(UserAccount(name: "x\u{600}", password: "", group: "\u{301}g", privileges: privileges))
        let reloaded = try store()
        let user = try XCTUnwrap(reloaded.users.first)
        XCTAssertEqual(user.name.unicodeScalars.map(\.value), [0x78, 0x600])
        XCTAssertEqual(user.group.unicodeScalars.map(\.value), [0x301, 0x67])
        XCTAssertEqual(user.privileges, privileges)
        XCTAssertEqual(reloaded.groups.first?.privileges, privileges)
    }

    /// The original server, from 1.3, has a folder after the privileges, and
    /// writes the field also when it is empty. Older files have no such field.
    func testTheOriginalServersFilesFieldIsKeptAsItWas() throws {
        let all = Array(repeating: "1", count: 23).joined(separator: ":")
        let none = Array(repeating: "0", count: 23).joined(separator: ":")
        try "alice:abc:friends:\(all):/Uploads/alice\nbob:::\(all):\ncarol:::\(all)\n".write(to: paths.users, atomically: true, encoding: .utf8)
        try "friends:\(all):/Shared\nothers:\(all):\nold:\(all)\n".write(to: paths.groups, atomically: true, encoding: .utf8)
        let accounts = try store()
        XCTAssertEqual(accounts.users.map(\.files), ["/Uploads/alice", "", nil])
        XCTAssertEqual(accounts.groups.map(\.files), ["/Shared", "", nil])
        XCTAssertEqual(accounts.user("bob")?.privileges[.changeTopic], 1)
        // Alice is in a group with a folder, which took the place of her own.
        XCTAssertEqual(accounts.confinementNotes.count, 1)
        XCTAssertTrue(accounts.confinementNotes[0].contains("\"friends\"") && accounts.confinementNotes[0].contains("/Shared"))

        try accounts.editUser(UserAccount(name: "alice", password: "def", group: "friends", privileges: .none))
        try accounts.editGroup(GroupAccount(name: "friends", privileges: .none))
        try accounts.deleteGroup("old")

        func lines(_ url: URL) throws -> [String] {
            try String(contentsOf: url, encoding: .utf8).split(separator: "\n").filter { !$0.hasPrefix("#") }.map(String.init)
        }
        XCTAssertEqual(try lines(paths.users), ["alice:def:friends:\(none):/Uploads/alice", "bob:::\(all):", "carol:::\(all)"])
        XCTAssertEqual(try lines(paths.groups), ["friends:\(none):/Shared", "others:\(all):"])
    }

    /// The original server before 1.1 wrote 19 privileges.
    func testAShortLineHasNoFilesField() throws {
        try "dave:::\(Array(repeating: "1", count: 19).joined(separator: ":"))\n".write(to: paths.users, atomically: true, encoding: .utf8)
        let accounts = try store()
        XCTAssertNil(accounts.user("dave")?.files)
        XCTAssertEqual(accounts.user("dave")?.privileges[.downloadSpeed], 1)
        XCTAssertEqual(accounts.user("dave")?.privileges[.changeTopic], 0)
    }

    func testAccountFilesAreReadableByTheOwnerOnly() throws {
        let accounts = try store()
        try accounts.createUser(user("alice"))
        try accounts.createGroup(GroupAccount(name: "friends", privileges: .none))
        XCTAssertEqual(try permissions(of: paths.users), 0o600)
        XCTAssertEqual(try permissions(of: paths.groups), 0o600)
    }

    func testFilesFromBeforeAreTightenedWhenRead() throws {
        try "alice::\n".write(to: paths.users, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: paths.users.path)
        _ = try store()
        XCTAssertEqual(try permissions(of: paths.users), 0o600)
    }

    /// A folder in the place of the groups file makes writing it fail,
    /// whoever runs the tests.
    func testAChangeThatCannotBeSavedIsTakenBack() throws {
        let accounts = try store()
        try accounts.createGroup(GroupAccount(name: "friends", privileges: .none))
        try accounts.createUser(UserAccount(name: "alice", password: "", group: "friends", privileges: .guestDefault))
        let usersBefore = try String(contentsOf: paths.users, encoding: .utf8)
        try FileManager.default.removeItem(at: paths.groups)
        try FileManager.default.createDirectory(at: paths.groups.appendingPathComponent("in the way"), withIntermediateDirectories: true)

        XCTAssertThrowsError(try accounts.createGroup(GroupAccount(name: "more", privileges: .none)))
        XCTAssertThrowsError(try accounts.deleteGroup("friends"))
        XCTAssertEqual(accounts.groups.map(\.name), ["friends"])
        XCTAssertEqual(accounts.users.map(\.group), ["friends"])
        XCTAssertEqual(try String(contentsOf: paths.users, encoding: .utf8), usersBefore)
    }

    func testFirstRunSetupKeepsAGroupsFileThatIsThere() throws {
        try "# kept\nfriends:1:0:1\n".write(to: paths.groups, atomically: true, encoding: .utf8)
        let before = try String(contentsOf: paths.groups, encoding: .utf8)
        XCTAssertNotNil(try ServerSetup.prepare(root: root))
        XCTAssertEqual(try String(contentsOf: paths.groups, encoding: .utf8), before)
        let accounts = try store()
        XCTAssertEqual(accounts.groups.map(\.name), ["friends"])
        XCTAssertEqual(Set(accounts.users.map(\.name)), ["admin", "guest"])
    }
}
