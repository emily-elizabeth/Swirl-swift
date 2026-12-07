import XCTest
@testable import SwirlKit

/// How the session keeps its lists while replies arrive. No server is
/// involved: the messages are fed in.
final class SessionStateTests: XCTestCase {
    private var session: WiredSession!

    override func setUp() {
        session = WiredSession(identity: .init(nick: "Test"), downloadsFolder: FileManager.default.temporaryDirectory,
                               queue: DispatchQueue(label: "state-tests"))
    }

    private func on<T>(_ body: (WiredSession) -> T) -> T { session.queue.sync { body(session) } }

    private func feed(_ code: Int, _ fields: String...) {
        on { $0.handle(WiredMessage(code: code, fields: fields)) }
    }

    func testABareIPv6AddressIsAHostWithoutAPort() {
        func parse(_ text: String) -> String {
            let (host, port) = WiredSession.parse(address: text)
            return "\(host) \(port)"
        }
        XCTAssertEqual(parse("fe80::1"), "fe80::1 2000")
        XCTAssertEqual(parse("::1"), "::1 2000")
        XCTAssertEqual(parse("2001:db8::2:1"), "2001:db8::2:1 2000")
        XCTAssertEqual(parse("[fe80::1]:2100"), "fe80::1 2100")
        XCTAssertEqual(parse("example.org:2100"), "example.org 2100")
    }

    func testAskingForAListingAgainKeepsWhatHasArrived() {
        var first: [String]?
        on { $0.list("/a") { first = $0.items.map(\.path) } }
        feed(410, "/a/one", "0", "1")
        feed(410, "/a/two", "0", "1")
        on { $0.list("/a") }
        feed(410, "/a/three", "0", "1")
        feed(411, "/a", "0")
        XCTAssertEqual(first, ["/a/one", "/a/three", "/a/two"])
        // The second reply, complete in itself.
        feed(410, "/a/one", "0", "1")
        feed(411, "/a", "0")
        XCTAssertEqual(on { $0.listings["/a"]?.items.map(\.path) }, ["/a/one"])
    }

    func testAClearedSearchStaysCleared() {
        on { $0.search("x") }
        feed(420, "/a/x", "0", "1")
        on { $0.clearSearch() }
        feed(421)
        XCTAssertNil(on { $0.searchResults })
        XCTAssertFalse(on { $0.searching })
    }

    func testOnlyTheLastSearchIsShown() {
        on { $0.search("x") }
        feed(420, "/a/x", "0", "1")
        on { $0.search("y") }
        feed(421)
        XCTAssertNil(on { $0.searchResults })
        XCTAssertTrue(on { $0.searching })
        feed(420, "/a/y", "0", "1")
        feed(421)
        XCTAssertEqual(on { $0.searchResults?.map(\.path) }, ["/a/y"])
        XCTAssertFalse(on { $0.searching })
    }

    func testAFailedSearchIsOverAndShowsNothing() {
        on { $0.search("x") }
        feed(420, "/a/x", "0", "1")
        feed(421)
        XCTAssertEqual(on { $0.searchResults?.count }, 1)
        on { $0.search("y") }
        feed(500, "Command Failed")
        XCTAssertFalse(on { $0.searching })
        XCTAssertNil(on { $0.searchResults })
    }

    func testOneOfTwoSearchesFailing() {
        on { $0.search("x") }
        on { $0.search("y") }
        feed(500, "Command Failed")
        XCTAssertTrue(on { $0.searching })
        feed(420, "/a/y", "0", "1")
        feed(421)
        XCTAssertEqual(on { $0.searchResults?.map(\.path) }, ["/a/y"])
    }

    func testAnEmptySearchClearsTheSearch() {
        on { $0.search("x") }
        on { $0.search("") }
        feed(420, "/a/x", "0", "1")
        feed(421)
        XCTAssertNil(on { $0.searchResults })
        XCTAssertFalse(on { $0.searching })
    }

    /// While reconnecting, nothing is sent. A search from then must not
    /// be waited for after the login.
    func testASearchThatWasNeverSentIsForgottenAtLogin() {
        on { $0.search("x") }
        feed(201, "5")
        XCTAssertFalse(on { $0.searching })
        on { $0.search("y") }
        feed(420, "/a/y", "0", "1")
        feed(421)
        XCTAssertEqual(on { $0.searchResults?.map(\.path) }, ["/a/y"])
    }

    func testNewsPostedWhileTheListArrivesIsKept() {
        on { $0.reloadNews() }
        feed(320, "a", "2026-01-01T10:00:00+00:00", "first")
        feed(322, "b", "2026-01-01T11:00:00+00:00", "second")
        feed(321)
        XCTAssertEqual(on { $0.news.map(\.text) }, ["first", "second"])
    }

    func testNewsThatIsAlsoInTheListIsNotShownTwice() {
        on { $0.reloadNews() }
        feed(322, "b", "2026-01-01T11:00:00+00:00", "second")
        feed(320, "a", "2026-01-01T10:00:00+00:00", "first")
        feed(320, "b", "2026-01-01T11:00:00+00:00", "second")
        feed(321)
        XCTAssertEqual(on { $0.news.map(\.text) }, ["first", "second"])
    }

    func testNewsPostedEarlierIsNotBroughtBackByALaterList() {
        feed(322, "b", "2026-01-01T11:00:00+00:00", "second")
        XCTAssertEqual(on { $0.news.map(\.text) }, ["second"])
        // Someone cleared the news; the list comes back empty.
        on { $0.reloadNews() }
        feed(321)
        XCTAssertEqual(on { $0.news.map(\.text) }, [])
    }

    func testAskingForTheNewsAgainKeepsWhatHasArrived() {
        on { $0.reloadNews() }
        feed(320, "a", "2026-01-01T10:00:00+00:00", "first")
        on { $0.reloadNews() }
        feed(320, "b", "2026-01-01T11:00:00+00:00", "second")
        feed(321)
        XCTAssertEqual(on { $0.news.map(\.text) }, ["first", "second"])
        // Posted before the second list has ended, and not in it.
        feed(322, "c", "2026-01-01T12:00:00+00:00", "third")
        feed(320, "a", "2026-01-01T10:00:00+00:00", "first")
        feed(320, "b", "2026-01-01T11:00:00+00:00", "second")
        feed(321)
        XCTAssertEqual(on { $0.news.map(\.text) }, ["first", "second", "third"])
    }

    func testClearingTheNewsIsTakenBackWhenTheServerRefuses() {
        feed(322, "a", "2026-01-01T10:00:00+00:00", "first")
        on { $0.clearNews() }
        XCTAssertEqual(on { $0.news.count }, 0)
        feed(516, "Permission Denied")
        // The list that was asked for in turn.
        feed(320, "a", "2026-01-01T10:00:00+00:00", "first")
        feed(321)
        XCTAssertEqual(on { $0.news.map(\.text) }, ["first"])
    }

    func testAnInfoRequestThatFailsIsForgotten() {
        var answers: [UInt32] = []
        on { $0.getInfo(7) { answers.append($0.id) } }
        feed(512, "Client Not Found")
        on { $0.getInfo(7) { answers.append($0.id) } }
        feed(308, "7")
        XCTAssertEqual(answers, [7])
    }
}
