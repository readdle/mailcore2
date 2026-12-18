//
//  IMAPCompressTests.swift
//  mailcore2
//
//  Replies must stay matched to their commands after COMPRESS, and a connection on which they are
//  not must be dropped.
//

// Darwin only: the tests need a POSIX listening socket, and the Android job builds the test target
// without running it.
#if canImport(Darwin)

import Dispatch
import Foundation
import XCTest

#if SWIFT_PACKAGE
import CMailCore
#endif

@testable import MailCore

final class IMAPCompressTests: XCTestCase {

    private static let capabilities = "IMAP4rev1 ENABLE QRESYNC NAMESPACE COMPRESS=DEFLATE"

    private static let answers = ["LOGIN": "",
                                  "CAPABILITY": "* CAPABILITY \(capabilities)\r\n",
                                  "ENABLE": "* ENABLED QRESYNC\r\n",
                                  "NAMESPACE": "* NAMESPACE ((\"\" \"/\")) NIL NIL\r\n",
                                  "NOOP": ""]

    /// Runs `count` NOOPs one after another on one leased connection.
    private func noopErrorCodes(count: Int, on endpoint: LeaseTestTCPEndpoint) throws -> [Int?] {
        let session = MCOIMAPSession()
        session.hostname = "127.0.0.1"
        session.port = UInt32(endpoint.port)
        session.connectionType = ConnectionTypeClear
        session.username = "user"
        session.password = "password"
        session.timeout = 10
        session.maximumConnections = 1

        let leased = try XCTUnwrap(session.acquireConnection(folder: nil))
        var codes: [Int?] = []
        // mailcore hands parts of an operation's lifecycle to the main queue and waits for them.
        let finished = expectation(description: "commands")
        DispatchQueue.global(qos: .userInitiated).async {
            for _ in 0..<count {
                let noop = session.noopOperation()
                noop.setConnection(leased)
                let completed = DispatchSemaphore(value: 0)
                noop.start { error in
                    codes.append((error as NSError?)?.code)
                    completed.signal()
                }
                completed.wait()
            }
            session.releaseConnection(leased, disconnect: true)
            finished.fulfill()
        }
        waitForExpectations(timeout: 60)
        return codes
    }

    private func checkRepliesStayMatched(whenCompressReplyIsFollowedBy text: String, line: UInt = #line) throws {
        let endpoint = try LeaseTestTCPEndpoint(greeting: "* OK [CAPABILITY \(Self.capabilities)] ready\r\n",
                                                answers: Self.answers,
                                                textAfterCompressReply: text)
        defer { endpoint.stop() }

        XCTAssertEqual(try noopErrorCodes(count: 3, on: endpoint), [nil, nil, nil], line: line)
        XCTAssertEqual(endpoint.acceptedClientCount, 1, "The connection was expected to survive COMPRESS", line: line)
    }

    /// Dovecot may flush its new compressed stream before it has anything to say. When those five
    /// bytes arrive in the same read as the OK, they belong to the decompressor: parsed as text,
    /// they spoil the reply to ENABLE, and every later command reads the reply to the one before.
    func testFlushInTheSameReadAsTheCompressReply() throws {
        try checkRepliesStayMatched(whenCompressReplyIsFollowedBy: "")
    }

    /// The same for real data, more than the decompressor reads at once and little compressible.
    func testDataInTheSameReadAsTheCompressReply() throws {
        let noise = (0..<120).map { _ in UUID().uuidString }.joined(separator: " ")
        try checkRepliesStayMatched(whenCompressReplyIsFollowedBy: "* OK \(noise)\r\n")
    }

    /// A COMPRESS that breaks the connection fails the login. The next command of the login would
    /// otherwise reconnect and log in again from inside it, until the stack ran out.
    func testConnectionClosedOnCompressFailsTheLogin() throws {
        let endpoint = try LeaseTestTCPEndpoint(greeting: "* OK [CAPABILITY \(Self.capabilities)] ready\r\n",
                                                answers: Self.answers,
                                                refusals: ["COMPRESS": .init(reply: { _ in "" }, closesConnection: true)])
        defer { endpoint.stop() }

        XCTAssertNotNil(try noopErrorCodes(count: 1, on: endpoint).first ?? nil)
        XCTAssertEqual(endpoint.acceptedClientCount, 1, "Login was expected not to reconnect from inside itself")
    }

    /// Whatever puts the replies out of step, the connection is of no use from then on: the next
    /// operation must get a new one.
    func testReplyToAnotherCommandDropsTheConnection() throws {
        var answers = Self.answers
        answers["NOOP"] = nil
        let lock = NSLock()
        var isFirst = true
        let endpoint = try LeaseTestTCPEndpoint(
            greeting: "* OK [CAPABILITY IMAP4rev1 NAMESPACE] ready\r\n",
            answers: answers.merging(["CAPABILITY": "* CAPABILITY IMAP4rev1 NAMESPACE\r\n"]) { $1 },
            refusals: ["NOOP": .init(reply: { tag in
                lock.lock()
                defer { lock.unlock() }
                defer { isFirst = false }
                return "\(isFirst ? "0" : tag) OK NOOP completed\r\n"
            }, closesConnection: false)])
        defer { endpoint.stop() }

        XCTAssertEqual(try noopErrorCodes(count: 2, on: endpoint), [Int(MailCoreError.errorConnection.rawValue), nil])
        XCTAssertEqual(endpoint.acceptedClientCount, 2)
    }
}

#endif
