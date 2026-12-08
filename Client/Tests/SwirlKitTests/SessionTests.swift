import XCTest
@testable import SwirlKit

/// Integration tests against a running Wired 1.1 server.
///
/// Set SWIRL_TEST_ADDRESS (e.g. "127.0.0.1:2000") and SWIRL_TEST_ADMIN_PASSWORD
/// to run them; they're skipped otherwise. The server needs the default
/// admin/guest accounts and an Uploads folder.
final class SessionTests: XCTestCase {
    var address = ""
    var adminPassword = ""
    var sessions: [WiredSession] = []
    var temp: URL!

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let a = env["SWIRL_TEST_ADDRESS"], let p = env["SWIRL_TEST_ADMIN_PASSWORD"] else {
            throw XCTSkip("Set SWIRL_TEST_ADDRESS and SWIRL_TEST_ADMIN_PASSWORD to run integration tests")
        }
        address = a
        adminPassword = p
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("swirl-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDown() {
        for s in sessions { s.queue.sync { s.disconnect() } }
        sessions.removeAll()
        if let temp { try? FileManager.default.removeItem(at: temp) }
    }

    // MARK: Helpers

    func makeSession(_ nick: String) -> WiredSession {
        let downloads = temp.appendingPathComponent("downloads-\(nick)")
        let s = WiredSession(identity: .init(nick: nick, status: "testing"), downloadsFolder: downloads,
                             queue: DispatchQueue(label: "session-\(nick)"))
        sessions.append(s)
        return s
    }

    @discardableResult
    func connect(_ s: WiredSession, login: String, password: String) -> Result<Void, Error> {
        let done = DispatchSemaphore(value: 0)
        var result: Result<Void, Error>!
        s.queue.async {
            s.connect(address: self.address, login: login, password: password) { r in
                result = r
                done.signal()
            }
        }
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success, "login timed out")
        return result
    }

    func connected(_ nick: String, admin: Bool = false) throws -> WiredSession {
        let s = makeSession(nick)
        let r = connect(s, login: admin ? "admin" : "guest", password: admin ? adminPassword : "")
        if case .failure(let e) = r { XCTFail("login failed: \(e)"); throw e }
        // Wait for the initial user list.
        XCTAssertTrue(eventually(s) { !s.users.isEmpty })
        return s
    }

    func eventually(_ s: WiredSession, timeout: TimeInterval = 8, _ condition: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if s.queue.sync(execute: condition) { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    func on(_ s: WiredSession, _ work: @escaping () -> Void) { s.queue.sync(execute: work) }

    func randomData(_ count: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &g) })
    }

    // MARK: Tests

    func testAddressParsing() {
        XCTAssertTrue(WiredSession.parse(address: "example.com") == ("example.com", 2000))
        XCTAssertTrue(WiredSession.parse(address: "example.com:2010") == ("example.com", 2010))
        XCTAssertTrue(WiredSession.parse(address: "wired://example.com:2010/") == ("example.com", 2010))
        XCTAssertTrue(WiredSession.parse(address: "[::1]:2001") == ("::1", 2001))
    }

    func testLoginFailure() {
        let s = makeSession("Bad")
        let r = connect(s, login: "admin", password: "definitely wrong")
        guard case .failure(let e) = r else { return XCTFail("expected failure") }
        XCTAssertTrue("\(e)".contains("Login failed"))
        on(s) { XCTAssertEqual(s.status, .failed("Login failed. Check the login and password.")) }
    }

    func testConnectionRefused() {
        let s = makeSession("Nobody")
        let done = DispatchSemaphore(value: 0)
        var result: Result<Void, Error>!
        s.queue.async { s.connect(address: "127.0.0.1:1", login: "", password: "") { result = $0; done.signal() } }
        XCTAssertEqual(done.wait(timeout: .now() + 20), .success)
        guard case .failure = result else { return XCTFail("expected failure") }
    }

    func testLoginState() throws {
        let admin = try connected("Admin", admin: true)
        on(admin) {
            XCTAssertEqual(admin.serverInfo?.protocolVersion, "1.1")
            XCTAssertEqual(admin.status, .connected)
            XCTAssertEqual(admin.me?.nick, "Admin")
            XCTAssertEqual(admin.me?.status, "testing")
        }
        XCTAssertTrue(eventually(admin) { admin.privileges.has(.kickUsers) })
    }

    func testChat() throws {
        let admin = try connected("Admin", admin: true)
        let guest = try connected("Guest")
        let guestID = guest.queue.sync { guest.myID }

        XCTAssertTrue(eventually(admin) { admin.users.contains { $0.nick == "Guest" } }, "admin sees guest join")
        XCTAssertTrue(eventually(guest) { admin.queue.sync { admin.users.count } == guest.users.count })

        on(admin) { admin.say("hello\nsecond line") }
        XCTAssertTrue(eventually(guest) {
            guest.publicRoom!.lines.filter { if case .say(nick: "Admin", _) = $0.kind { return true }; return false }
                .map(\.text) == ["hello", "second line"]
        }, "multi-line chat arrives as separate lines")

        on(guest) { guest.action("waves") }
        XCTAssertTrue(eventually(admin) {
            admin.publicRoom!.lines.contains { $0.kind == .action(nick: "Guest", userID: guestID) && $0.text == "waves" }
        })

        on(guest) { guest.setNick("Guesty") }
        XCTAssertTrue(eventually(admin) { admin.user(guestID)?.nick == "Guesty" })
        XCTAssertTrue(eventually(admin) { admin.publicRoom!.lines.contains { $0.text == "Guest is now known as Guesty." } })

        on(guest) { guest.setStatus("busy") }
        XCTAssertTrue(eventually(admin) { admin.user(guestID)?.status == "busy" })

        on(admin) { admin.setTopic("Welcome") }
        XCTAssertTrue(eventually(guest) { guest.publicRoom?.topic?.text == "Welcome" })

        var events: [SessionEvent] = []
        on(guest) { guest.onEvent = { events.append($0) } }
        let adminID = admin.queue.sync { admin.myID }
        on(admin) { admin.sendPrivateMessage("psst", to: guestID) }
        XCTAssertTrue(eventually(guest) { guest.conversations.first?.messages.first?.text == "psst" })
        on(guest) {
            XCTAssertEqual(guest.conversations.first?.id, adminID)
            XCTAssertEqual(guest.conversations.first?.unread, 1)
            XCTAssertTrue(events.contains { if case .privateMessage(_, "Admin", "psst") = $0 { return true }; return false })
        }
        on(admin) { XCTAssertEqual(admin.conversations.first?.messages.first?.incoming, false) }

        on(admin) { admin.broadcast("attention") }
        XCTAssertTrue(eventually(guest) { events.contains { if case .broadcast("Admin", "attention") = $0 { return true }; return false } })

        on(guest) { guest.broadcast("nope") }
        XCTAssertTrue(eventually(guest) { events.contains { if case .error(let t) = $0 { return t == "Broadcast: Permission Denied" }; return false } },
                      "errors name the command that failed")

        var info: UserInfo?
        on(guest) { guest.getInfo(adminID) { info = $0 } }
        XCTAssertTrue(eventually(guest) { info != nil })
        XCTAssertEqual(info?.nick, "Admin")
        XCTAssertTrue(info?.clientVersion.hasPrefix("Swirl/1.0") ?? false)
    }

    func testPrivateChat() throws {
        let admin = try connected("Admin", admin: true)
        let guest = try connected("Guest")
        let guestID = guest.queue.sync { guest.myID }
        XCTAssertTrue(eventually(admin) { admin.user(guestID) != nil })

        on(admin) { admin.startPrivateChat(inviting: guestID) }
        XCTAssertTrue(eventually(guest) { guest.invitations.count == 1 })
        on(guest) { guest.accept(guest.invitations[0]) }
        XCTAssertTrue(eventually(admin) { admin.privateRooms.first?.users.count == 2 })
        XCTAssertTrue(eventually(guest) { guest.privateRooms.first?.users.count == 2 })

        let roomID = admin.queue.sync { admin.privateRooms[0].id }
        on(admin) { admin.setTopic("secret", in: roomID) }
        on(admin) { admin.say("just us", in: roomID) }
        XCTAssertTrue(eventually(guest) { guest.rooms[roomID]?.lines.contains { $0.text == "just us" } ?? false })
        on(guest) { XCTAssertFalse(guest.publicRoom!.lines.contains { $0.text == "just us" }) }
        XCTAssertTrue(eventually(guest) { guest.rooms[roomID]?.topic?.text == "secret" })

        on(guest) { guest.leave(roomID) }
        XCTAssertTrue(eventually(admin) { admin.rooms[roomID]?.users.count == 1 })
        on(guest) { XCTAssertNil(guest.rooms[roomID]) }

        // Decline path.
        on(admin) { admin.startPrivateChat(inviting: guestID) }
        XCTAssertTrue(eventually(guest) { guest.invitations.count == 1 })
        on(guest) { guest.decline(guest.invitations[0]) }
        XCTAssertTrue(eventually(admin) { admin.privateRooms.contains { $0.lines.contains { $0.text == "Guest declined the invitation." } } })
    }

    func testNews() throws {
        let admin = try connected("Admin", admin: true)
        let guest = try connected("Guest")
        let marker = "news \(UUID().uuidString)"
        on(guest) { guest.postNews(marker) }
        XCTAssertTrue(eventually(admin) { admin.news.last?.text == marker && admin.news.last?.nick == "Guest" })
        // The reloaded list holds new values, so its last post has another id.
        let announced = admin.queue.sync { admin.news.last?.id }
        on(admin) { admin.reloadNews() }
        XCTAssertTrue(eventually(admin) {
            admin.news.last?.id != announced && admin.news.last?.text == marker && admin.news.last?.date != nil
        })

        // A guest may not clear the news. Its own list is emptied when the
        // command goes out, and is fetched again when the server refuses.
        // Nothing else is under way that could bring the post back.
        XCTAssertTrue(eventually(guest) { guest.news.last?.text == marker })
        on(guest) { guest.clearNews() }
        XCTAssertTrue(eventually(guest) { guest.news.last?.text == marker })
    }

    func testWhoWaitsForAnAnswerHearsAboutADisconnect() throws {
        let guest = try connected("Guest")
        var result: Result<FileInfo, Error>?
        on(guest) {
            guest.stat("/Uploads") { result = $0 }
            guest.disconnect()
        }
        guard case .failure? = result else { return XCTFail("no answer, or an answer: \(String(describing: result))") }
    }

    func testFilesAndTransfers() throws {
        let guest = try connected("Guest")
        let folder = "/Uploads/test-\(UUID().uuidString.prefix(8))"

        on(guest) { guest.list("/") }
        XCTAssertTrue(eventually(guest) { guest.listings["/"].map { !$0.loading && $0.items.contains { $0.path == "/Uploads" && $0.kind == .uploads } } ?? false })

        on(guest) { guest.createFolder(folder) }
        XCTAssertTrue(eventually(guest) { guest.listings["/Uploads"]?.items.contains { $0.path == folder } ?? false })

        // Upload a 2.5 MB file and a small folder.
        let content = randomData(2_500_000)
        let local = temp.appendingPathComponent("payload.bin")
        try content.write(to: local)
        let localFolder = temp.appendingPathComponent("Bundle")
        try FileManager.default.createDirectory(at: localFolder.appendingPathComponent("Inner"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: localFolder.appendingPathComponent("a.txt"))
        try Data("bb".utf8).write(to: localFolder.appendingPathComponent("Inner/b.txt"))

        var finished: [String] = []
        on(guest) {
            guest.onEvent = { if case .transferFinished(let transfer) = $0 { finished.append(transfer.name) } }
            guest.upload(local, to: folder)
            guest.upload(localFolder, to: folder)
        }
        XCTAssertTrue(eventually(guest, timeout: 20) { guest.transfers.count == 3 && guest.transfers.allSatisfy { $0.state == .finished } },
                      "uploads finish: \(guest.queue.sync { guest.transfers.map(\.state) })")
        XCTAssertEqual(guest.queue.sync { finished.sorted() }, ["a.txt", "b.txt", "payload.bin"], "each finished transfer is an event")

        var info: FileInfo?
        on(guest) { guest.stat(folder + "/payload.bin") { info = try? $0.get() } }
        XCTAssertTrue(eventually(guest) { info != nil })
        XCTAssertEqual(info?.size, Int64(content.count))
        XCTAssertEqual(info?.checksum, Wired.checksum(of: local))

        // Download the file, then the whole folder recursively.
        let fileItem = guest.queue.sync { guest.listings[folder]?.items.first { $0.name == "payload.bin" } }
        XCTAssertNotNil(fileItem)
        on(guest) { guest.clearFinishedTransfers(); guest.download(fileItem!) }
        XCTAssertTrue(eventually(guest, timeout: 20) { guest.transfers.first?.state == .finished })
        let downloaded = guest.queue.sync { guest.transfers[0].localURL }
        XCTAssertEqual(try Data(contentsOf: downloaded), content)
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloaded.path + Wired.partialSuffix))

        // Downloading again doesn't overwrite: it picks a new name.
        on(guest) { guest.clearFinishedTransfers(); guest.download(fileItem!) }
        XCTAssertTrue(eventually(guest, timeout: 20) { guest.transfers.first?.state == .finished })
        XCTAssertEqual(guest.queue.sync { guest.transfers[0].localURL.lastPathComponent }, "payload 2.bin")

        let bundleItem = guest.queue.sync { guest.listings[folder]?.items.first { $0.name == "Bundle" } }
        XCTAssertNotNil(bundleItem)
        on(guest) { guest.clearFinishedTransfers(); guest.download(bundleItem!) }
        XCTAssertTrue(eventually(guest, timeout: 20) { guest.transfers.count == 2 && guest.transfers.allSatisfy { $0.state == .finished } })
        let root = guest.queue.sync { guest.downloadsFolder }.appendingPathComponent("Bundle")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Inner/b.txt"), encoding: .utf8), "bb")

        on(guest) { guest.search("payload") }
        XCTAssertTrue(eventually(guest) { guest.searchResults?.contains { $0.path == folder + "/payload.bin" } ?? false })

        // Upload onto an existing file fails and names the transfer.
        on(guest) { guest.clearFinishedTransfers(); guest.upload(local, to: folder) }
        XCTAssertTrue(eventually(guest) { guest.transfers.first?.state == .failed("File or Directory Exists") })
    }

    func testResumeDownload() throws {
        let admin = try connected("Admin", admin: true)
        let content = randomData(3_000_000)
        let local = temp.appendingPathComponent("resume.bin")
        try content.write(to: local)
        let remoteDir = "/Uploads"
        let name = "resume-\(UUID().uuidString.prefix(8)).bin"
        let named = temp.appendingPathComponent(name)
        try FileManager.default.copyItem(at: local, to: named)
        on(admin) { admin.upload(named, to: remoteDir) }
        XCTAssertTrue(eventually(admin, timeout: 20) { admin.transfers.first?.state == .finished })

        // Pretend an earlier download stopped at 1.5 MB.
        let downloads = admin.queue.sync { admin.downloadsFolder }
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try content.prefix(1_500_000).write(to: downloads.appendingPathComponent(name + Wired.partialSuffix))

        on(admin) { admin.clearFinishedTransfers(); admin.list(remoteDir) }
        XCTAssertTrue(eventually(admin) { admin.listings[remoteDir]?.items.contains { $0.name == name } ?? false })
        let item = admin.queue.sync { admin.listings[remoteDir]!.items.first { $0.name == name }! }
        on(admin) { admin.download(item) }
        XCTAssertTrue(eventually(admin, timeout: 20) { admin.transfers.first?.state == .finished })
        on(admin) { XCTAssertEqual(admin.transfers[0].offset, 1_500_000, "resumed from the partial file") }
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent(name)), content)

        on(admin) { admin.delete(remoteDir + "/" + name) }
    }

    /// Stopping a download in the middle leaves its file to the connection to
    /// close. What is on disk afterwards has to be good to carry on from.
    func testADownloadStoppedHalfWayIsCarriedOn() throws {
        let admin = try connected("Admin", admin: true)
        // An account that downloads slowly enough to be stopped in the middle.
        let login = "slow\(UUID().uuidString.prefix(6))"
        var privileges = Privileges()
        privileges[.download] = 1
        privileges[.downloadSpeed] = 700_000
        on(admin) { admin.saveAccount(AccountSpec(name: login, privileges: privileges, isGroup: false), isNew: true, newPassword: "pw") }

        let content = randomData(3_000_000)
        let name = "stop-\(UUID().uuidString.prefix(8)).bin"
        let local = temp.appendingPathComponent(name)
        try content.write(to: local)
        on(admin) { admin.upload(local, to: "/Uploads") }
        XCTAssertTrue(eventually(admin, timeout: 20) { admin.transfers.first?.state == .finished })

        let slow = makeSession("Slow")
        if case .failure(let error) = connect(slow, login: login, password: "pw") { throw error }
        on(slow) { slow.list("/Uploads") }
        XCTAssertTrue(eventually(slow) { slow.listings["/Uploads"]?.items.contains { $0.name == name } ?? false })
        let item = slow.queue.sync { slow.listings["/Uploads"]!.items.first { $0.name == name }! }
        let downloads = slow.queue.sync { slow.downloadsFolder }
        let partial = downloads.appendingPathComponent(name + Wired.partialSuffix)

        on(slow) { slow.download(item) }
        XCTAssertTrue(eventually(slow, timeout: 20) { slow.transfers.last.map { $0.state == .running && $0.transferred > 1_200_000 } ?? false })
        on(slow) { slow.transfers.last.map { slow.cancel($0.id) } }
        // The server has to see the connection end before it takes the file's next GET.
        Thread.sleep(forTimeInterval: 1)
        let kept = Wired.fileSize(partial)
        XCTAssertGreaterThan(kept, 1_000_000)
        XCTAssertLessThan(kept, Int64(content.count))
        XCTAssertEqual(try Data(contentsOf: partial), content.prefix(Int(kept)))

        on(slow) { slow.download(item) }
        XCTAssertTrue(eventually(slow, timeout: 20) { slow.transfers.last?.state == .finished })
        on(slow) { XCTAssertEqual(slow.transfers.last?.offset, kept, "carried on from the partial file") }
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent(name)), content)

        on(admin) {
            admin.delete("/Uploads/" + name)
            admin.deleteAccount(login, group: false)
        }
    }

    func testAccounts() throws {
        let admin = try connected("Admin", admin: true)
        let name = "user\(UUID().uuidString.prefix(6))"
        on(admin) { admin.reloadAccounts() }
        XCTAssertTrue(eventually(admin) { admin.userAccounts.contains("admin") && admin.userAccounts.contains("guest") })

        var privileges = Privileges()
        privileges[.download] = 1
        privileges[.downloadSpeed] = 5000
        on(admin) { admin.saveAccount(AccountSpec(name: name, privileges: privileges, isGroup: false), isNew: true, newPassword: "pw") }
        XCTAssertTrue(eventually(admin) { admin.userAccounts.contains(name) })

        var spec: AccountSpec?
        on(admin) { admin.readAccount(name, group: false) { spec = try? $0.get() } }
        XCTAssertTrue(eventually(admin) { spec != nil })
        XCTAssertEqual(spec?.password, Wired.sha1Hex("pw"))
        XCTAssertEqual(spec?.privileges[.downloadSpeed], 5000)

        let user = makeSession("NewUser")
        if case .failure(let e) = connect(user, login: name, password: "pw") { XCTFail("new account can't log in: \(e)") }

        var failure: Error?
        on(admin) { admin.readAccount("no-such-user", group: false) { if case .failure(let e) = $0 { failure = e } } }
        XCTAssertTrue(eventually(admin) { failure != nil })

        on(admin) { admin.deleteAccount(name, group: false) }
        XCTAssertTrue(eventually(admin) { !admin.userAccounts.contains(name) })
    }

    func testWhatIsDoneWhileDisconnectedIsNotCarriedOver() throws {
        let admin = try connected("Admin", admin: true)
        on(admin) {
            admin.disconnect()
            admin.openConversation(with: 1)
        }
        if case .failure(let error) = connect(admin, login: "guest", password: "") { XCTFail("\(error)") }
        on(admin) { XCTAssertTrue(admin.conversations.isEmpty) }
    }

    func testAnAbandonedLoginChangesNothing() throws {
        let s = makeSession("Quitter")
        var completed = false
        on(s) {
            s.connect(address: self.address, login: "guest", password: "") { _ in completed = true }
            s.disconnect()
        }
        // Long enough for the server's replies to an attempt that went ahead.
        Thread.sleep(forTimeInterval: 1)
        on(s) {
            XCTAssertEqual(s.status, .disconnected)
            XCTAssertTrue(s.users.isEmpty)
            XCTAssertFalse(completed)
        }
    }

    func testNothingIsCarriedOverToTheNextConnection() throws {
        let admin = try connected("Admin", admin: true)
        let guest = try connected("Guest")
        let adminID = admin.queue.sync { admin.myID }
        on(guest) { guest.sendPrivateMessage("hello", to: adminID) }
        on(guest) { guest.postNews("news \(UUID().uuidString)") }
        XCTAssertTrue(eventually(admin) { admin.conversations.count == 1 && !admin.news.isEmpty && admin.banner != nil })
        XCTAssertTrue(eventually(admin) { admin.privileges.has(.kickUsers) && admin.serverInfo != nil })

        on(admin) { admin.disconnect() }
        on(admin) {
            XCTAssertTrue(admin.conversations.isEmpty)
            XCTAssertTrue(admin.news.isEmpty)
            XCTAssertNil(admin.banner)
            XCTAssertNil(admin.serverInfo)
            XCTAssertEqual(admin.privileges, Privileges())
        }

        // As a guest this time: nothing of the admin's session may show through.
        if case .failure(let error) = connect(admin, login: "guest", password: "") { XCTFail("\(error)") }
        XCTAssertTrue(eventually(admin) { !admin.users.isEmpty && !admin.news.isEmpty })
        on(admin) {
            XCTAssertTrue(admin.conversations.isEmpty)
            XCTAssertFalse(admin.privileges.has(.kickUsers))
        }
    }

    func testKick() throws {
        let admin = try connected("Admin", admin: true)
        let guest = try connected("Guest")
        let guestID = guest.queue.sync { guest.myID }
        var events: [SessionEvent] = []
        on(guest) { guest.onEvent = { events.append($0) } }
        XCTAssertTrue(eventually(admin) { admin.user(guestID) != nil })

        on(admin) { admin.kick(guestID, reason: "bye") }
        XCTAssertTrue(eventually(guest) { events.contains { if case .kicked("Admin", "bye", false) = $0 { return true }; return false } })
        XCTAssertTrue(eventually(guest) { guest.status == .disconnected })
        XCTAssertTrue(eventually(admin) { admin.user(guestID) == nil && admin.publicRoom!.lines.contains { $0.text == "Guest was kicked by Admin: bye." } })
    }
}

/// News ordering, no server needed.
final class NewsOrderingTests: XCTestCase {
    func post(_ text: String, _ seconds: TimeInterval?) -> NewsPost {
        NewsPost(nick: "n", date: seconds.map { Date(timeIntervalSince1970: 1_000_000 + $0) }, text: text)
    }

    func testOldestFirstServer() {
        let sorted = WiredSession.newestFirst([post("a", 1), post("b", 2), post("c", 3)])
        XCTAssertEqual(sorted.map(\.text), ["c", "b", "a"])
    }

    func testNewestFirstServer() {
        let sorted = WiredSession.newestFirst([post("c", 3), post("b", 2), post("a", 1)])
        XCTAssertEqual(sorted.map(\.text), ["c", "b", "a"])
    }

    func testSameSecondKeepsServerOrder() {
        // Oldest-first server: within one second, later in the list is newer.
        XCTAssertEqual(WiredSession.newestFirst([post("a", 1), post("b", 5), post("c", 5)]).map(\.text), ["c", "b", "a"])
        // Newest-first server: earlier in the list is newer.
        XCTAssertEqual(WiredSession.newestFirst([post("c", 5), post("b", 5), post("a", 1)]).map(\.text), ["c", "b", "a"])
    }

    func testMissingDatesFallBackToSpecOrder() {
        XCTAssertEqual(WiredSession.newestFirst([post("a", nil), post("b", 2), post("c", nil)]).map(\.text), ["c", "b", "a"])
    }

    func testEmpty() {
        XCTAssertTrue(WiredSession.newestFirst([]).isEmpty)
    }
}
