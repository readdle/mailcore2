//
//  IMAPLoginTests.swift
//  mailcore2
//
//  login() must not report success on a session that is not logged in.
//

#if canImport(Darwin)

import Dispatch
import Foundation
import XCTest

#if SWIFT_PACKAGE
import CMailCore
#endif

@testable import MailCore

final class IMAPLoginTests: XCTestCase {

    private final class ConnectionSlot {
        private let lock = NSLock()
        private var value: MCOIMAPAsyncConnection?
        var connection: MCOIMAPAsyncConnection? {
            get {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
            set {
                lock.lock()
                value = newValue
                lock.unlock()
            }
        }
    }

    private func runOffMainThread(timeout: TimeInterval, _ body: @escaping () -> Void) {
        let finished = expectation(description: "test body")
        DispatchQueue.global(qos: .userInitiated).async {
            body()
            finished.fulfill()
        }
        waitForExpectations(timeout: timeout)
    }

    /// The reconnect flag raised while login() is between its commands - an interrupt from
    /// another thread does that - is met by identity(), the one step of login() whose result is
    /// ignored. It tears the connection down and rebuilds it, and the rebuilt connection is not
    /// logged in. login() must report that instead of success: a caller told "logged in" runs its
    /// command on a session that is not, or - when the rebuild failed - on no mailimap at all.
    func testLoginFailsWhenItsIdentityStepRebuildsTheConnection() throws {
        // The endpoint's reader thread raises the flag on a connection the test thread leases
        // after the endpoint exists; the slot makes that hand-over defined.
        let slot = ConnectionSlot()
        // The flag lands while NAMESPACE is on the wire: after fetchNamespace()'s own
        // connectIfNeeded() has run, before identity()'s does.
        let endpoint = try LeaseTestTCPEndpoint(greeting: "* OK [CAPABILITY IMAP4rev1 ID NAMESPACE] LeaseTestTCPEndpoint ready\r\n",
                                                answers: ["LOGIN": "",
                                                          "CAPABILITY": "* CAPABILITY IMAP4rev1 ID NAMESPACE\r\n",
                                                          "NAMESPACE": "* NAMESPACE ((\"\" \"/\")) NIL NIL\r\n",
                                                          "ID": "* ID NIL\r\n"],
                                                beforeAnswering: ["NAMESPACE": { slot.connection?.scheduleReconnect() }])
        defer { endpoint.stop() }

        let session = MCOIMAPSession()
        session.hostname = "127.0.0.1"
        session.port = UInt32(endpoint.port)
        session.connectionType = ConnectionTypeClear
        session.username = "user"
        session.password = "password"
        session.timeout = 60
        session.maximumConnections = 1

        guard let leased = session.acquireConnection(folder: nil) else {
            return XCTFail("An empty pool with room for 1 connection must satisfy the lease")
        }
        slot.connection = leased

        runOffMainThread(timeout: 30) {
            let expunge = session.expungeOperation(folder: "INBOX")
            expunge.setConnection(leased)
            var error: Error?
            let finished = DispatchSemaphore(value: 0)
            expunge.start { opError in
                error = opError
                finished.signal()
            }
            XCTAssertEqual(finished.wait(timeout: .now() + 10), .success)

            XCTAssertEqual(endpoint.acceptedClientCount, 2, "identity() was expected to rebuild the connection")
            XCTAssertEqual((error as NSError?)?.code, Int(MailCoreError.errorConnection.rawValue),
                           "A login that ends on a rebuilt, unauthenticated connection must fail as a connection error, got \(String(describing: error))")

            session.releaseConnection(leased, disconnect: false)
        }
    }

    // MARK: - Optional extensions during login

    /// Send the wrong tag only once. A recursive login can then finish, and the extra
    /// connection is observable without letting the test recurse indefinitely.
    private func assertWrongTagStopsLogin(command: String, capabilities: String,
                                          file: StaticString = #filePath, line: UInt = #line) throws {
        let lock = NSLock()
        var replies = 0
        let refusal = LeaseTestTCPEndpoint.Refusal(reply: { tag in
            lock.lock()
            defer { lock.unlock() }
            replies += 1
            if replies == 1 {
                return "other-\(tag) OK \(command) completed\r\n"
            }
            return "\(tag) NO Extension unavailable\r\n"
        }, closesConnection: false)

        let namespace = DispatchSemaphore(value: 0)
        let endpoint = try LeaseTestTCPEndpoint(greeting: "* OK [CAPABILITY IMAP4rev1] ready\r\n",
                                                answers: ["LOGIN": "",
                                                          "CAPABILITY": "* CAPABILITY IMAP4rev1 NAMESPACE \(capabilities)\r\n",
                                                          "NAMESPACE": "* NAMESPACE ((\"\" \"/\")) NIL NIL\r\n",
                                                          "NOOP": ""],
                                                refusals: [command: refusal],
                                                beforeAnswering: ["NAMESPACE": { namespace.signal() }])
        defer { endpoint.stop() }

        let session = MCOIMAPSession()
        session.hostname = "127.0.0.1"
        session.port = UInt32(endpoint.port)
        session.connectionType = ConnectionTypeClear
        session.username = "user"
        session.password = "password"
        session.timeout = 10
        session.maximumConnections = 1

        guard let leased = session.acquireConnection(folder: nil) else {
            return XCTFail("Expected a connection from an empty pool", file: file, line: line)
        }
        defer { session.releaseConnection(leased, disconnect: false) }

        func run(_ operation: MCOIMAPOperation) -> NSError? {
            operation.setConnection(leased)
            let finished = DispatchSemaphore(value: 0)
            var error: NSError?
            operation.start { opError in
                error = opError as NSError?
                finished.signal()
            }
            guard finished.wait(timeout: .now() + 5) == .success else {
                XCTFail("Operation timed out", file: file, line: line)
                return nil
            }
            return error
        }

        runOffMainThread(timeout: 30) {
            let error = run(session.checkAccountOperation())
            XCTAssertEqual(lock.withLock { replies }, 1, "Expected one \(command) attempt", file: file, line: line)
            XCTAssertEqual(error?.code, Int(MailCoreError.errorConnection.rawValue), file: file, line: line)
            XCTAssertFalse(leased.isLoggedIn, file: file, line: line)
            XCTAssertEqual(endpoint.acceptedClientCount, 1, "Login must not reconnect recursively", file: file, line: line)
            XCTAssertEqual(namespace.wait(timeout: .now()), .timedOut, "Login must stop before NAMESPACE", file: file, line: line)

            // The next operation reconnects. A matching NO for an optional extension is harmless.
            XCTAssertNil(run(session.noopOperation()), file: file, line: line)
            XCTAssertEqual(lock.withLock { replies }, 2, "Expected the server to refuse \(command) on retry", file: file, line: line)
            XCTAssertEqual(endpoint.acceptedClientCount, 2, file: file, line: line)
            XCTAssertTrue(leased.isLoggedIn, file: file, line: line)
            XCTAssertEqual(namespace.wait(timeout: .now()), .success, file: file, line: line)
        }
    }

    func testWrongTagOnCompressStopsLoginUntilTheNextOperation() throws {
        try assertWrongTagStopsLogin(command: "COMPRESS", capabilities: "COMPRESS=DEFLATE")
    }

    func testWrongTagOnEnableStopsLoginUntilTheNextOperation() throws {
        try assertWrongTagStopsLogin(command: "ENABLE", capabilities: "ENABLE CONDSTORE")
    }

    // MARK: - Login refusals

    /// One per libetpan login path: LOGIN, XOAUTH2 and the SASL exchange (PLAIN answers in the
    /// command, LOGIN waits for the server's prompts). The server refuses them all the same way.
    private enum LoginCommand: String, CaseIterable {
        case login = "LOGIN"
        case xoAuth2 = "AUTHENTICATE"
        case saslPlain = "AUTHENTICATE PLAIN"
        case saslLogin = "AUTHENTICATE LOGIN"

        var refusedCommand: String {
            return rawValue.components(separatedBy: " ")[0]
        }
    }

    /// The error a login gets when the server answers it with `refusal`.
    private func loginError(refusedWith refusal: LeaseTestTCPEndpoint.Refusal, command: LoginCommand) throws -> NSError? {
        let endpoint = try LeaseTestTCPEndpoint(greeting: "* OK [CAPABILITY IMAP4rev1 AUTH=PLAIN AUTH=XOAUTH2] LeaseTestTCPEndpoint ready\r\n",
                                                refusals: [command.refusedCommand: refusal])
        defer { endpoint.stop() }

        let session = MCOIMAPSession()
        session.hostname = "127.0.0.1"
        session.port = UInt32(endpoint.port)
        session.connectionType = ConnectionTypeClear
        session.username = "user"
        switch command {
        case .login:
            session.password = "password"
        case .xoAuth2:
            session.authType = .XOAuth2
            session.OAuth2Token = "token"
        case .saslPlain:
            session.authType = .SASLPlain
            session.password = "password"
        case .saslLogin:
            session.authType = .SASLLogin
            session.password = "password"
        }
        session.timeout = 10
        session.maximumConnections = 1

        var error: NSError?
        runOffMainThread(timeout: 30) {
            let finished = DispatchSemaphore(value: 0)
            session.checkAccountOperation().start { opError in
                error = opError as NSError?
                finished.signal()
            }
            XCTAssertEqual(finished.wait(timeout: .now() + 20), .success)
        }
        return error
    }

    private func assertLogin(refusedWith refusal: LeaseTestTCPEndpoint.Refusal, failsWith code: MailCoreError,
                             file: StaticString = #filePath, line: UInt = #line) throws {
        for command in LoginCommand.allCases {
            let error = try loginError(refusedWith: refusal, command: command)
            XCTAssertEqual(error?.code, Int(code.rawValue), "\(command): \(String(describing: error))", file: file, line: line)
        }
    }

    /// Yahoo and AOL refuse a login over their limit of simultaneous sessions with `* BYE` and
    /// then `NO [LIMIT]`; libetpan stops at the BYE, so the code is only in the buffered tagged line.
    func testLimitAfterByeIsTooManyConnections() throws {
        try assertLogin(refusedWith: .init(reply: { "* BYE IMAP4rev1 Server logging out\r\n\($0) NO [LIMIT] AUTHENTICATE Rate limit hit.\r\n" },
                                           closesConnection: true),
                        failsWith: .errorIMAPTooManySimultaneousConnections)
    }

    func testGmailTooManyConnectionsTextIsStillRecognized() throws {
        try assertLogin(refusedWith: .init(reply: { "\($0) NO [ALERT] Too many simultaneous connections. (Failure)\r\n" }, closesConnection: false),
                        failsWith: .errorGmailTooManySimultaneousConnections)
    }

    /// `[UNAVAILABLE]` is a temporary failure on the server's side; reported as an authentication
    /// error it made the client refresh its token and drop its connections on every attempt.
    func testUnavailableIsATemporaryServerFailure() throws {
        try assertLogin(refusedWith: .init(reply: { "\($0) NO [UNAVAILABLE] AUTHENTICATE Server error - Please try again later\r\n" },
                                           closesConnection: false),
                        failsWith: .errorIMAPUnavailable)
    }

    /// iCloud answers with BAD instead of NO; the code means the same.
    func testUnavailableOnBadIsTheSameTemporaryFailure() throws {
        try assertLogin(refusedWith: .init(reply: { "\($0) BAD [UNAVAILABLE] Service temporarily unavailable\r\n" },
                                           closesConnection: false),
                        failsWith: .errorIMAPUnavailable)
    }

    /// A refusal over the connection limit that also carries the code stays the limit: the more
    /// specific answer, with the pool narrowing it calls for.
    func testUnavailableWithConnectionLimitTextStaysTooManyConnections() throws {
        try assertLogin(refusedWith: .init(reply: { "\($0) NO [UNAVAILABLE] Maximum number of connections from user+IP exceeded\r\n" },
                                           closesConnection: false),
                        failsWith: .errorGmailTooManySimultaneousConnections)
    }

    func testWrongCredentialsStayAnAuthenticationError() throws {
        try assertLogin(refusedWith: .init(reply: { "\($0) NO [AUTHENTICATIONFAILED] Invalid credentials\r\n" }, closesConnection: false),
                        failsWith: .errorAuthentication)
    }

    func testByeWithoutTaggedReplyStaysAConnectionError() throws {
        try assertLogin(refusedWith: .init(reply: { _ in "* BYE IMAP4rev1 Server logging out\r\n" }, closesConnection: true),
                        failsWith: .errorConnection)
    }
}

#endif
