import XCTest
@testable import SwirlKit

/// What the session sends to log in, depending on the server's protocol
/// version, and which errors end a login. No server is involved: the
/// messages are fed to the session directly.
final class LoginSequenceTests: XCTestCase {
    private var session: WiredSession!
    private var listener: Int32 = -1

    override func setUp() {
        session = WiredSession(identity: .init(nick: "Nick", status: "here", icon: 3, image: Data([1, 2, 3])),
                               downloadsFolder: FileManager.default.temporaryDirectory,
                               queue: DispatchQueue(label: "login-tests"))
        session.autoReconnect = false
    }

    override func tearDown() {
        session.queue.sync { session.disconnect() }
        session = nil
        closeListener()
    }

    /// Once only: the number of a closed socket is given to the next one that
    /// is opened, and closing it again would close that.
    private func closeListener() {
        if listener >= 0 { close(listener) }
        listener = -1
    }

    private func receive(_ code: Int, _ fields: String...) {
        session.queue.sync { session.handle(WiredMessage(code: code, fields: fields)) }
    }

    private func loginCommandNames(protocolVersion: String) -> [String] {
        receive(200, "Server/1.0 (a; b; c)", protocolVersion, "Name", "Description", "2004-08-01T12:00:00+02:00")
        return session.queue.sync { session.loginCommands().map(\.name) }
    }

    func testLoginForAWired11Server() {
        XCTAssertEqual(loginCommandNames(protocolVersion: "1.1"), ["NICK", "ICON", "STATUS", "CLIENT", "USER", "PASS"])
        XCTAssertEqual(session.queue.sync { session.loginCommands()[1].fields.count }, 2)
    }

    func testLoginForAWired10ServerLeavesOutWhatCameLater() {
        XCTAssertEqual(loginCommandNames(protocolVersion: "1.0"), ["NICK", "ICON", "CLIENT", "USER", "PASS"])
        XCTAssertEqual(session.queue.sync { session.loginCommands()[1].fields }, ["3"])
    }

    func testNewerAndUnnamedVersionsCountAsCurrent() {
        XCTAssertTrue(loginCommandNames(protocolVersion: "1.10").contains("STATUS"))
        XCTAssertTrue(loginCommandNames(protocolVersion: "2.0").contains("STATUS"))
        XCTAssertTrue(loginCommandNames(protocolVersion: "").contains("STATUS"))
    }

    /// Opens a TCP port on this machine that takes connections and then says
    /// nothing, so that a login to it stays under way without any network.
    private func silentPort() throws -> Int {
        closeListener()
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, size) == 0 && getsockname(listener, $0, &size) == 0 }
        }
        guard listener >= 0, bound, listen(listener, 4) == 0 else { throw XCTSkip("No local port to listen on") }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    private func startLogin() throws {
        let port = try silentPort()
        session.queue.sync { session.connect(address: "127.0.0.1:\(port)", login: "guest", password: "") { _ in } }
    }

    private var status: ConnectionStatus { session.queue.sync { session.status } }

    func testAnErrorForOneOfTheLoginCommandsDoesNotEndTheLogin() throws {
        try startLogin()
        receive(501, "Command Not Recognized")
        receive(502, "Command Not Implemented")
        receive(503, "Syntax Error")
        XCTAssertEqual(status, .connecting)
        receive(510, "Login Failed")
        guard case .failed(let message) = status else { return XCTFail("\(status)") }
        XCTAssertTrue(message.hasPrefix("Login failed"), message)
    }

    func testAnyOtherErrorEndsTheLogin() throws {
        for code in [500, 511, 516] {
            try startLogin()
            receive(code, "Some Error")
            guard case .failed = status else { return XCTFail("\(code) left the login at \(status)") }
            closeListener()
        }
    }
}
