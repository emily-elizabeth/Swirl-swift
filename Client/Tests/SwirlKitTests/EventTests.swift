import XCTest
@testable import SwirlKit

/// What the session reports as events, which is what the apps assign sounds
/// to. No server is involved: the messages are fed in.
final class EventTests: XCTestCase {
    private var session: WiredSession!
    private var events: [String] = []

    override func setUp() {
        session = WiredSession(identity: .init(nick: "Test"), downloadsFolder: FileManager.default.temporaryDirectory,
                               queue: DispatchQueue(label: "event-tests"))
        events = []
        session.onEvent = { [unowned self] event in
            switch event {
            case .connected: self.events.append("connected")
            case .userJoined(let room, let nick): self.events.append("joined \(room) \(nick)")
            case .userLeft(let room, let nick): self.events.append("left \(room) \(nick)")
            case .chat(let room, let from, let nick, let text): self.events.append("chat \(room) \(from) \(nick) \(text)")
            case .newsPosted(let post): self.events.append("news \(post.nick) \(post.text)")
            default: self.events.append("other")
            }
        }
        // Logged in as user 7.
        feed(201, "7")
        events = []
    }

    private func feed(_ code: Int, _ fields: String...) {
        session.queue.sync { session.handle(WiredMessage(code: code, fields: fields)) }
    }

    /// A 302 for `nick`, user `id`, coming into `room`.
    private func join(_ room: String, _ id: String, _ nick: String) {
        feed(302, room, id, "0", "0", "0", nick, nick.lowercased(), "10.0.0.1", "host", "", "")
    }

    func testLoggingInIsAnEvent() {
        feed(201, "7")
        XCTAssertEqual(events, ["connected"])
    }

    func testOthersComingAndGoingAreEvents() {
        join("1", "9", "Ann")
        feed(303, "1", "9")
        XCTAssertEqual(events, ["joined 1 Ann", "left 1 Ann"])
    }

    func testMyOwnJoinIsNoEvent() {
        join("1", "7", "Test")
        XCTAssertEqual(events, [])
    }

    func testAKickedUserHasLeftOnce() {
        join("1", "9", "Ann")
        join("1", "8", "Bob")
        events = []
        feed(306, "9", "8", "bye")
        // A server that sends a 303 after the 306 too.
        feed(303, "1", "9")
        XCTAssertEqual(events, ["left 1 Ann"])
    }

    func testWhatOthersSayIsAnEventAndWhatISayIsNot() {
        join("1", "9", "Ann")
        events = []
        feed(300, "1", "9", "hello")
        feed(301, "1", "9", "waves")
        feed(300, "1", "7", "hello yourself")
        XCTAssertEqual(events, ["chat 1 9 Ann hello", "chat 1 9 Ann waves"])
    }

    func testChatInARoomIAmNotInIsNoEvent() {
        feed(300, "44", "9", "hello")
        XCTAssertEqual(events, [])
    }

    func testANewPostIsAnEventAndTheNewsListIsNot() {
        feed(320, "Ann", "2026-12-01T10:00:00+00:00", "old")
        feed(321)
        XCTAssertEqual(events, [])
        feed(322, "Ann", "2026-12-07T10:00:00+00:00", "new")
        XCTAssertEqual(events, ["news Ann new"])
    }
}
