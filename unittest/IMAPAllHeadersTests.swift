//
//  IMAPAllHeadersTests.swift
//  mailcore2
//
//  IMAPMessagesRequestKindAllHeaders: the requested headers come as the whole header section,
//  BODY.PEEK[HEADER], so headers a server leaves out of a HEADER.FIELDS reply still arrive.
//

#if canImport(Darwin)

import Dispatch
import Foundation
import XCTest

#if SWIFT_PACKAGE
import CMailCore
#endif

@testable import MailCore

final class IMAPAllHeadersTests: XCTestCase {

    private let headerSection = "Date: Fri, 09 Oct 2026 12:41:28 +0000\r\n"
        + "From: Spark <noreply@example.com>\r\n"
        + "To: user@example.com\r\n"
        + "Subject: Confirm your email\r\n"
        + "Message-ID: <id@example.com>\r\n"
        + "X-Readdle-Message-Type: confirm-mail-account\r\n"
        + "X-Readdle-Token: token-123\r\n"
        + "X-Unrequested: present\r\n"
        + "\r\n"

    private struct Fetch {
        var header: MCOMessageHeader?
        var sentCommands: [String]
    }

    private func runOffMainThread(timeout: TimeInterval, _ body: @escaping () -> Void) {
        let finished = expectation(description: "test body")
        DispatchQueue.global(qos: .userInitiated).async {
            body()
            finished.fulfill()
        }
        waitForExpectations(timeout: timeout)
    }

    /// Fetches message 1 with `kind` from a server that answers with `section` holding
    /// `headerSection`, whatever the client asked for, and records the commands the client sent.
    private func fetch(kind: MCOIMAPMessagesRequestKind,
                       extraHeaders: [String]?,
                       byUID: Bool,
                       section: String,
                       file: StaticString = #filePath,
                       line: UInt = #line) throws -> Fetch {
        let envelope = "ENVELOPE (\"Fri, 09 Oct 2026 12:41:28 +0000\" \"Confirm your email\""
            + " ((\"Spark\" NIL \"noreply\" \"example.com\")) NIL NIL ((NIL NIL \"user\" \"example.com\")) NIL NIL NIL \"<id@example.com>\")"
        let fetchReply = "* 1 FETCH (UID 1 \(envelope) BODY[\(section)] {\(headerSection.utf8.count)}\r\n\(headerSection))\r\n"
        let endpoint = try LeaseTestTCPEndpoint(greeting: "* OK [CAPABILITY IMAP4rev1] LeaseTestTCPEndpoint ready\r\n",
                                                answers: ["LOGIN": "",
                                                          "CAPABILITY": "* CAPABILITY IMAP4rev1\r\n",
                                                          "LIST": "* LIST (\\Noselect) \"/\" \"\"\r\n",
                                                          "SELECT": "* 1 EXISTS\r\n* OK [UIDVALIDITY 1] UIDs valid\r\n",
                                                          "UID": fetchReply,
                                                          "FETCH": fetchReply])
        defer { endpoint.stop() }

        let session = MCOIMAPSession()
        session.hostname = "127.0.0.1"
        session.port = UInt32(endpoint.port)
        session.connectionType = ConnectionTypeClear
        session.username = "user"
        session.password = "password"
        session.timeout = 10
        session.maximumConnections = 1

        let sentLock = NSLock()
        var sentCommands = [String]()
        session.setConnectionLogger(MCOConnectionLogger { _, type, data in
            guard type == ConnectionLogTypeSent, let data = data else {
                return
            }
            sentLock.lock()
            sentCommands.append(String(decoding: data, as: UTF8.self))
            sentLock.unlock()
        })

        let operation = byUID
            ? session.fetchMessagesByUid(folder: "INBOX", kind: kind, uids: MCOIndexSet(index: 1))
            : session.fetchMessagesByNumber(folder: "INBOX", kind: kind, numbers: MCOIndexSet(index: 1))
        operation.extraHeaders = extraHeaders

        var fetched: [MCOIMAPMessage]?
        var fetchError: Error?
        runOffMainThread(timeout: 30) {
            let finished = DispatchSemaphore(value: 0)
            operation.start { error, messages, _ in
                fetchError = error
                fetched = messages
                finished.signal()
            }
            XCTAssertEqual(finished.wait(timeout: .now() + 20), .success, "The fetch did not finish", file: file, line: line)
        }
        XCTAssertNil(fetchError, file: file, line: line)
        XCTAssertEqual(fetched?.count, 1, file: file, line: line)

        sentLock.lock()
        defer { sentLock.unlock() }
        return Fetch(header: fetched?.first?.header, sentCommands: sentCommands)
    }

    private func fetchCommand(in fetch: Fetch, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        return try XCTUnwrap(fetch.sentCommands.first { $0.contains("FETCH") }, "No FETCH was sent", file: file, line: line)
    }

    /// The confirmation-email lookup: headers by sequence number with a list of extra headers.
    func testExtraHeadersByNumberFetchTheWholeHeaderSection() throws {
        let fetch = try fetch(kind: [.headers, .size, .allHeaders],
                              extraHeaders: ["X-Readdle-Message-Type", "X-Readdle-Token"],
                              byUID: false,
                              section: "HEADER")

        let command = try fetchCommand(in: fetch)
        XCTAssertTrue(command.contains("BODY.PEEK[HEADER]"), command)
        XCTAssertFalse(command.contains("HEADER.FIELDS"), command)

        let header = try XCTUnwrap(fetch.header)
        XCTAssertEqual(header.extraHeaderValue(forName: "X-Readdle-Message-Type"), "confirm-mail-account")
        XCTAssertEqual(header.extraHeaderValue(forName: "X-Readdle-Token"), "token-123")
        XCTAssertEqual(header.extraHeaderValue(forName: "X-Unrequested"), "present")
        XCTAssertEqual(header.subject, "Confirm your email")
        XCTAssertEqual(header.from?.mailbox, "noreply@example.com")
    }

    func testExtraHeadersByUIDFetchTheWholeHeaderSection() throws {
        let fetch = try fetch(kind: [.headers, .allHeaders], extraHeaders: ["X-Readdle-Token"], byUID: true, section: "HEADER")

        let command = try fetchCommand(in: fetch)
        XCTAssertTrue(command.contains("UID FETCH"), command)
        XCTAssertTrue(command.contains("BODY.PEEK[HEADER]"), command)
        XCTAssertFalse(command.contains("HEADER.FIELDS"), command)

        let header = try XCTUnwrap(fetch.header)
        XCTAssertEqual(header.extraHeaderValue(forName: "X-Readdle-Token"), "token-123")
        XCTAssertEqual(header.messageID, "id@example.com")
    }

    func testFullHeadersFetchTheWholeHeaderSection() throws {
        let fetch = try fetch(kind: [.fullHeaders, .allHeaders], extraHeaders: nil, byUID: true, section: "HEADER")

        XCTAssertTrue(try fetchCommand(in: fetch).contains("BODY.PEEK[HEADER]"))
        XCTAssertEqual(fetch.header?.extraHeaderValue(forName: "X-Readdle-Message-Type"), "confirm-mail-account")
    }

    /// Without the option the request is the one it always was.
    func testWithoutAllHeadersOnlyTheNamedFieldsAreRequested() throws {
        let fetch = try fetch(kind: [.headers],
                              extraHeaders: ["X-Readdle-Token"],
                              byUID: false,
                              section: "HEADER.FIELDS (References X-Readdle-Token)")

        let command = try fetchCommand(in: fetch)
        XCTAssertTrue(command.contains("BODY.PEEK[HEADER.FIELDS (References X-Readdle-Token)]"), command)
        XCTAssertFalse(command.contains("BODY.PEEK[HEADER]"), command)
    }
}

#endif
