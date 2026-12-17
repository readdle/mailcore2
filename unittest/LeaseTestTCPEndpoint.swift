//
//  LeaseTestTCPEndpoint.swift
//  mailcore2
//
//  Shared test helper.
//

// Darwin only, like the tests that use it: it needs a POSIX listening socket, and the Android job
// builds the test target without running it.
#if canImport(Darwin)

import Darwin
import Dispatch
import Foundation
import zlib

/// A TCP endpoint that accepts connections and never answers a command.
///
/// Without a greeting, a client sits in its first read until the socket timeout expires - so a
/// command sent here can only end by being interrupted, which makes both interruption and queue
/// occupancy observable in a test. With a greeting, an IMAP connect completes (embed the
/// capabilities in the banner so the client does not follow up with a CAPABILITY command) and the
/// connection then idles, which makes disconnect behavior observable: mailcore tears a connection
/// down by closing the socket, reported here through waitForClientDisconnect().
final class LeaseTestTCPEndpoint {

    /// A reply that refuses a command instead of the default tagged OK.
    struct Refusal {
        /// Lines to send for the command's tag, tagged line included.
        let reply: (_ tag: String) -> String
        /// Close the socket right after the reply, as a server does after an untagged BYE.
        let closesConnection: Bool
    }

    private let listeningSocket: Int32
    private let greeting: String?
    private let answers: [String: String]
    private let refusals: [String: Refusal]
    private let beforeAnswering: [String: () -> Void]
    private let replies: ((String) -> String?)?
    private let textAfterCompressReply: String?
    private let acceptQueue = DispatchQueue(label: "LeaseTestTCPEndpoint.accept")
    private let lock = NSLock()
    private var acceptedSockets: [Int32] = []
    private var openClientCount = 0
    private var everAcceptedClient = false
    private var isClosed = false

    let port: UInt16

    /// Pass an IMAP banner (e.g. "* OK [CAPABILITY IMAP4rev1] ready\r\n") to let connects finish;
    /// pass nil to stay silent so that every command blocks. `answers` maps a command name
    /// (LOGIN, LIST, ...) to the untagged lines to send before its tagged OK, so a test can walk
    /// the client to a chosen state; any command not listed still blocks. `beforeAnswering` runs
    /// a block once a listed command has arrived and before it is answered - while the client is
    /// blocked in that command's read, which is the one moment a test can act on it from another
    /// thread with a known position in the client's command sequence. `refusals` answers a listed
    /// command with its own reply instead. `replies` serves untagged line protocols (SMTP): it maps each
    /// received line to the text to send back, nil for none. A non-nil `textAfterCompressReply`
    /// answers COMPRESS and compresses the connection from there on; the text goes out compressed
    /// in the same send() as the OK. An empty text is a bare flush, as Dovecot may send.
    init(greeting: String? = nil,
         answers: [String: String] = [:],
         refusals: [String: Refusal] = [:],
         beforeAnswering: [String: () -> Void] = [:],
         replies: ((String) -> String?)? = nil,
         textAfterCompressReply: String? = nil) throws {
        self.greeting = greeting
        self.answers = answers
        self.refusals = refusals
        self.beforeAnswering = beforeAnswering
        self.replies = replies
        self.textAfterCompressReply = textAfterCompressReply

        // Everything below works on a local descriptor: a closure that touched `listeningSocket`
        // would capture self before `port` is initialized.
        let fileDescriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard fileDescriptor >= 0 else {
            throw NSError(domain: "LeaseTestTCPEndpoint", code: Int(errno), userInfo: nil)
        }

        var reuse: Int32 = 1
        setsockopt(fileDescriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0 // any free port
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &address) { pointer -> Int32 in
            return pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                return bind(fileDescriptor, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        guard bound == 0, listen(fileDescriptor, 8) == 0 else {
            close(fileDescriptor)
            throw NSError(domain: "LeaseTestTCPEndpoint", code: Int(errno), userInfo: nil)
        }

        var boundAddress = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &boundAddress) { pointer -> Int32 in
            return pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                return getsockname(fileDescriptor, sockaddrPointer, &length)
            }
        }

        guard named == 0 else {
            close(fileDescriptor)
            throw NSError(domain: "LeaseTestTCPEndpoint", code: Int(errno), userInfo: nil)
        }

        listeningSocket = fileDescriptor
        port = UInt16(bigEndian: boundAddress.sin_port)

        acceptQueue.async { [weak self] in
            self?.acceptConnections()
        }
    }

    private func acceptConnections() {
        while true {
            let accepted = accept(listeningSocket, nil, nil)
            guard accepted >= 0 else {
                return // the listening socket was closed
            }

            lock.lock()
            let closed = isClosed
            if closed {
                lock.unlock()
                Darwin.close(accepted)
                return
            }
            acceptedSockets.append(accepted)
            openClientCount += 1
            everAcceptedClient = true
            lock.unlock()

            if let greeting = greeting {
                greeting.utf8CString.withUnsafeBufferPointer { buffer in
                    // -1 for the terminating NUL of a CString; loop out partial writes
                    var sent = 0
                    let total = buffer.count - 1
                    while sent < total {
                        let written = send(accepted, buffer.baseAddress! + sent, total - sent, 0)
                        guard written > 0 else {
                            return
                        }
                        sent += written
                    }
                }
            }

            // Incoming commands are read and discarded - never answered, except the ones listed in
            // `answers` - so EOF, i.e. the client closing its socket, is the only other thing this
            // loop reports. The reader owns the descriptor: closing it from stop() while recv() blocks
            // on it would let the fd number be reused and the loop read somebody else's
            // descriptor; stop() only shuts the socket down, which wakes recv(), and the close
            // happens here.
            let answers = self.answers
            let refusals = self.refusals
            let beforeAnswering = self.beforeAnswering
            let replies = self.replies
            let textAfterCompressReply = self.textAfterCompressReply
            DispatchQueue.global().async { [weak self] in
                var buffer = [UInt8](repeating: 0, count: 1024)
                var pending = ""
                var refusedAndClosed = false
                var compression: RawDeflate?
                while refusedAndClosed == false {
                    let received = recv(accepted, &buffer, buffer.count, 0)
                    guard received > 0 else {
                        break
                    }
                    guard answers.isEmpty == false || refusals.isEmpty == false || replies != nil else {
                        continue
                    }
                    let bytes = Array(buffer[0..<Int(received)])
                    pending += String(decoding: compression?.decompress(bytes) ?? bytes, as: UTF8.self)
                    while let lineEnd = pending.range(of: "\r\n") {
                        let line = String(pending[..<lineEnd.lowerBound])
                        pending.removeSubrange(..<lineEnd.upperBound)
                        if let replies = replies {
                            if let text = replies(line) {
                                let reply = Array(text.utf8)
                                _ = reply.withUnsafeBufferPointer { send(accepted, $0.baseAddress!, $0.count, 0) }
                            }
                            continue
                        }
                        let words = line.split(separator: " ")
                        guard words.count >= 2 else {
                            continue
                        }
                        let command = words[1].uppercased()
                        var reply: [UInt8]
                        if command == "COMPRESS", let text = textAfterCompressReply {
                            let started = RawDeflate()
                            compression = started
                            reply = Array("\(words[0]) OK Begin compression.\r\n".utf8) + started.compress(Array(text.utf8))
                            _ = reply.withUnsafeBufferPointer { send(accepted, $0.baseAddress!, $0.count, 0) }
                            continue
                        }
                        if let refusal = refusals[command] {
                            reply = Array(refusal.reply(String(words[0])).utf8)
                            refusedAndClosed = refusal.closesConnection
                        }
                        else if let untagged = answers[command] {
                            beforeAnswering[command]?()
                            reply = Array((untagged + "\(words[0]) OK \(words[1]) completed\r\n").utf8)
                        }
                        else {
                            continue
                        }
                        reply = compression?.compress(reply) ?? reply
                        _ = reply.withUnsafeBufferPointer { send(accepted, $0.baseAddress!, $0.count, 0) }
                        if refusedAndClosed {
                            break
                        }
                    }
                }
                Darwin.close(accepted)
                guard let self = self else {
                    return
                }
                self.lock.lock()
                self.openClientCount -= 1
                self.lock.unlock()
            }
        }
    }

    /// How many clients connected so far, closed ones included.
    var acceptedClientCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return acceptedSockets.count
    }

    /// Waits until at least one client was accepted and every accepted client has closed its
    /// socket. Returns false when clients are still connected after the timeout.
    func waitForClientDisconnect(timeout: TimeInterval) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            lock.lock()
            let disconnected = everAcceptedClient && openClientCount == 0
            lock.unlock()
            if disconnected {
                return true
            }
            usleep(50_000)
        }
        return false
    }

    func stop() {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        isClosed = true
        let sockets = acceptedSockets
        acceptedSockets = []
        lock.unlock()

        // shutdown() wakes the blocked accept()/recv() calls without invalidating the fd
        // numbers under them; each descriptor is then closed by the thread that owns it
        // (accepted sockets by their readers, the listening one right here after the wakeup).
        shutdown(listeningSocket, SHUT_RDWR)
        Darwin.close(listeningSocket)
        for accepted in sockets {
            shutdown(accepted, SHUT_RDWR)
        }
    }
}

/// The two raw deflate streams of an IMAP COMPRESS=DEFLATE connection (RFC 4978).
private final class RawDeflate {

    private var deflater = z_stream()
    private var inflater = z_stream()

    init() {
        deflateInit2_(&deflater, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
                      ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        inflateInit2_(&inflater, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    }

    deinit {
        deflateEnd(&deflater)
        inflateEnd(&inflater)
    }

    /// Ends with a sync flush, so no input still makes the five bytes of an empty block.
    func compress(_ bytes: [UInt8]) -> [UInt8] {
        return run(&deflater, bytes) { deflate($0, Z_SYNC_FLUSH) }
    }

    func decompress(_ bytes: [UInt8]) -> [UInt8] {
        return run(&inflater, bytes) { inflate($0, Z_SYNC_FLUSH) }
    }

    private func run(_ stream: inout z_stream, _ input: [UInt8], _ step: (UnsafeMutablePointer<z_stream>) -> Int32) -> [UInt8] {
        var input = input
        // Enough for the few lines a test sends at once.
        var output = [UInt8](repeating: 0, count: 64 * 1024)
        let capacity = output.count
        input.withUnsafeMutableBufferPointer { source in
            output.withUnsafeMutableBufferPointer { target in
                stream.next_in = source.baseAddress
                stream.avail_in = uInt(source.count)
                stream.next_out = target.baseAddress
                stream.avail_out = uInt(capacity)
                _ = step(&stream)
            }
        }
        return Array(output[0..<(capacity - Int(stream.avail_out))])
    }
}

#endif
