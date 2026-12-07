import XCTest
@testable import SwirlKit

/// Keepalive and reconnect tests. They need the server from SessionTests plus a
/// misbehaving proxy in front of it (Tests/flaky_proxy.py):
///
///     SWIRL_TEST_ADDRESS=127.0.0.1:2000 SWIRL_TEST_ADMIN_PASSWORD=...
///     SWIRL_TEST_PROXY_ADDRESS=127.0.0.1:3000 SWIRL_TEST_PROXY_CONTROL=/tmp/proxyctl
final class ReconnectTests: XCTestCase {
    var address = ""
    var proxy = ""
    var control: URL!
    var adminPassword = ""
    var sessions: [WiredSession] = []

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let a = env["SWIRL_TEST_ADDRESS"], let pw = env["SWIRL_TEST_ADMIN_PASSWORD"],
              let p = env["SWIRL_TEST_PROXY_ADDRESS"], let c = env["SWIRL_TEST_PROXY_CONTROL"] else {
            throw XCTSkip("Set SWIRL_TEST_ADDRESS, SWIRL_TEST_ADMIN_PASSWORD, SWIRL_TEST_PROXY_ADDRESS and SWIRL_TEST_PROXY_CONTROL")
        }
        address = a
        adminPassword = pw
        proxy = p
        control = URL(fileURLWithPath: c)
        try? FileManager.default.removeItem(at: control.appendingPathComponent("freeze"))
    }

    override func tearDown() {
        // Nil when setUp skipped the test.
        if let control { try? FileManager.default.removeItem(at: control.appendingPathComponent("freeze")) }
        for s in sessions { s.queue.sync { s.disconnect() } }
        sessions.removeAll()
    }

    // MARK: Helpers

    func makeSession(_ nick: String, fast: Bool = true) -> WiredSession {
        let s = WiredSession(identity: .init(nick: nick), downloadsFolder: FileManager.default.temporaryDirectory,
                             queue: DispatchQueue(label: "session-\(nick)"))
        if fast {
            s.keepaliveInterval = 1     // PING 1 s after each PONG; dead if no PONG within 1 s
            s.reconnectDelays = [0.5, 1]
            s.loginTimeout = 2
        }
        sessions.append(s)
        return s
    }

    func login(_ s: WiredSession, via address: String, login: String = "guest", password: String = "") -> Bool {
        let done = DispatchSemaphore(value: 0)
        var ok = false
        s.queue.async {
            s.connect(address: address, login: login, password: password) { r in
                if case .success = r { ok = true }
                done.signal()
            }
        }
        _ = done.wait(timeout: .now() + 10)
        return ok
    }

    func eventually(_ s: WiredSession, timeout: TimeInterval = 10, _ condition: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if s.queue.sync(execute: condition) { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    func on(_ s: WiredSession, _ work: @escaping () -> Void) { s.queue.sync(execute: work) }

    func dropConnections() {
        FileManager.default.createFile(atPath: control.appendingPathComponent("drop").path, contents: nil)
    }

    func setFrozen(_ frozen: Bool) {
        let url = control.appendingPathComponent("freeze")
        if frozen { FileManager.default.createFile(atPath: url.path, contents: nil) }
        else { try? FileManager.default.removeItem(at: url) }
    }

    // MARK: Tests

    func testKeepaliveSendsPings() throws {
        let s = makeSession("Pinger")
        XCTAssertTrue(login(s, via: proxy))
        // Idle for 4 s with a 1 s keepalive: several PING/PONG rounds, still connected.
        Thread.sleep(forTimeInterval: 4)
        on(s) { XCTAssertEqual(s.status, .connected) }
    }

    func testReconnectsAfterDrop() throws {
        let admin = makeSession("Admin", fast: false)
        XCTAssertTrue(login(admin, via: address, login: "admin", password: adminPassword))
        let guest = makeSession("Guest")
        XCTAssertTrue(login(guest, via: proxy))
        let guestID = guest.queue.sync { guest.myID }
        XCTAssertTrue(eventually(admin) { admin.user(guestID) != nil })

        on(admin) { admin.setTopic("Reconnect test topic") }
        XCTAssertTrue(eventually(guest) { guest.publicRoom?.topic?.text == "Reconnect test topic" })
        on(guest) { guest.say("before the drop") }
        XCTAssertTrue(eventually(guest) { guest.publicRoom?.lines.contains { $0.text == "before the drop" } ?? false })
        on(admin) { admin.sendPrivateMessage("hello guest", to: guestID) }
        XCTAssertTrue(eventually(guest) { !guest.conversations.isEmpty })

        var disconnectedEvents = 0
        on(guest) {
            guest.onEvent = { if case .disconnected = $0 { disconnectedEvents += 1 } }
        }
        dropConnections()
        XCTAssertTrue(eventually(guest) { guest.isReconnecting }, "notices the drop")
        on(guest) { XCTAssertTrue(guest.isOnline, "still shows the server while reconnecting") }
        XCTAssertTrue(eventually(guest) { guest.status == .connected }, "reconnects by itself")

        on(guest) {
            let lines = guest.publicRoom!.lines.map(\.text)
            XCTAssertTrue(lines.contains("before the drop"), "chat history kept")
            XCTAssertTrue(lines.contains { $0.hasPrefix("Connection lost") })
            XCTAssertEqual(lines.last { $0 == "Reconnected." }, "Reconnected.")
            XCTAssertEqual(guest.conversations.first?.messages.first?.text, "hello guest", "private messages kept")
            XCTAssertNil(guest.conversations.first.flatMap { guest.user($0.id) }, "but not under a user id of the old connection")
            XCTAssertEqual(disconnectedEvents, 0, "no 'Disconnected' alert for a drop that was recovered")
            let afterReconnect = lines.split(separator: "Reconnected.", omittingEmptySubsequences: false).last ?? []
            XCTAssertFalse(afterReconnect.contains { $0.contains("changed the topic") }, "the re-sent topic isn't announced as a change")
        }
        let newID = guest.queue.sync { guest.myID }
        XCTAssertTrue(eventually(guest) { guest.users.contains { $0.id == newID } }, "user list reloaded")
        XCTAssertTrue(eventually(admin) { admin.user(newID)?.nick == "Guest" }, "others see it rejoin")

        on(guest) { guest.say("after the drop") }
        XCTAssertTrue(eventually(admin) { admin.publicRoom!.lines.contains { $0.text == "after the drop" } }, "chat works again")
    }

    func testDetectsSilentConnectionAndRecovers() throws {
        let guest = makeSession("Silent")
        XCTAssertTrue(login(guest, via: proxy))
        setFrozen(true)
        // Nothing comes back: the next PING goes unanswered and the connection is given up on.
        XCTAssertTrue(eventually(guest, timeout: 8) { guest.isReconnecting }, "dead connection detected")
        on(guest) {
            XCTAssertTrue(guest.publicRoom!.lines.contains { $0.text.contains("stopped responding") })
        }
        // Attempts made while the network is still dead time out and are retried.
        Thread.sleep(forTimeInterval: 3)
        on(guest) { XCTAssertTrue(guest.isReconnecting, "keeps trying"); XCTAssertGreaterThan(guest.reconnectAttempt, 1) }
        setFrozen(false)
        XCTAssertTrue(eventually(guest, timeout: 12) { guest.status == .connected }, "recovers once the network is back")
    }

    func testDisconnectStopsReconnecting() throws {
        let s = makeSession("Quitter")
        s.reconnectDelays = [5]
        XCTAssertTrue(login(s, via: proxy))
        dropConnections()
        XCTAssertTrue(eventually(s) { s.isReconnecting })
        on(s) { s.disconnect() }
        Thread.sleep(forTimeInterval: 1)
        on(s) { XCTAssertEqual(s.status, .disconnected) }
    }

    func testReconnectNow() throws {
        let s = makeSession("Eager")
        s.reconnectDelays = [60]
        XCTAssertTrue(login(s, via: proxy))
        dropConnections()
        XCTAssertTrue(eventually(s) { s.isReconnecting })
        on(s) { s.reconnectNow() }
        XCTAssertTrue(eventually(s, timeout: 5) { s.status == .connected }, "Reconnect Now skips the 60 s wait")
    }

    func testNoReconnectAfterKick() throws {
        let admin = makeSession("Admin", fast: false)
        XCTAssertTrue(login(admin, via: address, login: "admin", password: adminPassword))
        let guest = makeSession("Kicked")
        XCTAssertTrue(login(guest, via: proxy))
        let guestID = guest.queue.sync { guest.myID }
        XCTAssertTrue(eventually(admin) { admin.user(guestID) != nil })
        on(admin) { admin.kick(guestID, reason: "bye") }
        XCTAssertTrue(eventually(guest) { guest.status == .disconnected })
        Thread.sleep(forTimeInterval: 2)
        on(guest) { XCTAssertEqual(guest.status, .disconnected, "a kick is not retried") }
    }

    func testStopsWhenLoginIsRefusedOnReconnect() throws {
        let admin = makeSession("Admin", fast: false)
        XCTAssertTrue(login(admin, via: address, login: "admin", password: adminPassword))
        let name = "rc\(UUID().uuidString.prefix(6))"
        on(admin) { admin.saveAccount(AccountSpec(name: name, isGroup: false), isNew: true, newPassword: "old") }
        XCTAssertTrue(eventually(admin) { admin.userAccounts.contains(name) })

        let user = makeSession("Changeling")
        user.reconnectDelays = [1.5]
        XCTAssertTrue(login(user, via: proxy, login: name, password: "old"))
        dropConnections()
        XCTAssertTrue(eventually(user) { user.isReconnecting })
        var spec: AccountSpec?
        on(admin) { admin.readAccount(name, group: false) { spec = try? $0.get() } }
        XCTAssertTrue(eventually(admin) { spec != nil })
        on(admin) { admin.saveAccount(spec!, isNew: false, newPassword: "new") }
        XCTAssertTrue(eventually(user, timeout: 8) {
            if case .failed(let m) = user.status { return m.contains("Login failed") }
            return false
        }, "a changed password ends reconnecting with a clear message")
        on(admin) { admin.deleteAccount(name, group: false) }
    }
}
