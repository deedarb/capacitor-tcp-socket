import XCTest
import Capacitor
@testable import Plugin

/// Drives the plugin the way the bridge does — one `CAPPluginCall` per method call — against
/// peers on the loopback interface, and checks what JS would see: results, events, error codes.
final class TcpSocketTests: XCTestCase {
    private enum Outcome {
        case resolved([String: Any])
        case rejected(code: String?, message: String)
    }

    private var plugin: TcpSocketPlugin!

    override func setUp() {
        super.setUp()
        plugin = TcpSocketPlugin()
        // Set up by the bridge's initializer, which a plugin under test does not go through.
        plugin.eventListeners = NSMutableDictionary()
        plugin.retainedEventArguments = NSMutableDictionary()
    }

    override func tearDown() {
        plugin = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func invoke(_ method: String, _ options: [String: Any] = [:], timeout: TimeInterval = 5) -> Outcome {
        let done = expectation(description: method)
        var outcome: Outcome?
        let call = CAPPluginCall(callbackId: method, methodName: method, options: options, success: { result, _ in
            outcome = .resolved(result?.data ?? [:])
            done.fulfill()
        }, error: { error in
            outcome = .rejected(code: error?.code, message: error?.message ?? "")
            done.fulfill()
        })!
        switch method {
        case "connect": plugin.connect(call)
        case "send": plugin.send(call)
        case "read": plugin.read(call)
        case "disconnect": plugin.disconnect(call)
        case "listen": plugin.listen(call)
        case "stopListening": plugin.stopListening(call)
        case "getLocalAddress": plugin.getLocalAddress(call)
        default: XCTFail("no such method: \(method)")
        }
        wait(for: [done], timeout: timeout)
        return outcome ?? .rejected(code: nil, message: "not settled")
    }

    private func resolved(_ method: String, _ options: [String: Any] = [:], timeout: TimeInterval = 5,
                          file: StaticString = #filePath, line: UInt = #line) -> [String: Any] {
        switch invoke(method, options, timeout: timeout) {
        case .resolved(let data):
            return data
        case .rejected(let code, let message):
            XCTFail("\(method) rejected: \(code ?? "nil") \(message)", file: file, line: line)
            return [:]
        }
    }

    private func assertRejects(_ method: String, _ options: [String: Any] = [:], code: String,
                               timeout: TimeInterval = 5,
                               file: StaticString = #filePath, line: UInt = #line) {
        switch invoke(method, options, timeout: timeout) {
        case .resolved(let data):
            XCTFail("\(method) resolved with \(data), expected \(code)", file: file, line: line)
        case .rejected(let actual, let message):
            XCTAssertEqual(actual, code, message, file: file, line: line)
        }
    }

    /// Records the events JS would get for `eventName`.
    private func listen(for eventName: String, onEvent: @escaping ([String: Any]) -> Void) {
        let listener = CAPPluginCall(callbackId: eventName, methodName: "addListener",
                                     options: ["eventName": eventName], success: { result, _ in
            onEvent(result?.data ?? [:])
        }, error: { _ in })!
        plugin.addEventListener(eventName, listener: listener)
    }

    /// A socket of its own, closed after the test.
    private func peerSocket() -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0, String(cString: strerror(errno)))
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        addTeardownBlock { close(fd) }
        return fd
    }

    private func loopback(port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        return address
    }

    /// Binds `fd` to a free loopback port and returns the port.
    private func bindToFreePort(_ fd: Int32) -> Int {
        var address = loopback(port: 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        XCTAssertTrue(bound, String(cString: strerror(errno)))
        return Int(UInt16(bigEndian: address.sin_port))
    }

    /// A listening socket on a free loopback port, standing in for the device on the other end.
    private func peerServer() -> (fd: Int32, port: Int) {
        let fd = peerSocket()
        let port = bindToFreePort(fd)
        XCTAssertEqual(Darwin.listen(fd, 8), 0)
        return (fd, port)
    }

    /// A loopback port nothing listens on, held for the rest of the test: bound but not listening,
    /// so no other process can take it meanwhile. Darwin answers a connect to it with nothing at
    /// all, so the connect runs into its timeout.
    private func silentPort() -> Int {
        bindToFreePort(peerSocket())
    }

    private func peerConnect(port: Int) -> Int32 {
        let fd = peerSocket()
        var address = loopback(port: port)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(result, 0, String(cString: strerror(errno)))
        return fd
    }

    private func peerWrite(_ fd: Int32, _ text: String) {
        let bytes = Array(text.utf8)
        XCTAssertEqual(Darwin.send(fd, bytes, bytes.count, 0), bytes.count)
    }

    /// One recv, waiting up to 5 s.
    private func peerRead(_ fd: Int32) -> String {
        var buffer = [UInt8](repeating: 0, count: 1024)
        let count = recv(fd, &buffer, buffer.count, 0)
        return count > 0 ? String(decoding: buffer[0..<count], as: UTF8.self) : ""
    }

    /// Connects the plugin to a fresh peer and returns the client id and the peer's end.
    private func connectedPair() throws -> (client: Int, peer: Int32) {
        let server = peerServer()
        var accepted: Int32 = -1
        let acceptedPeer = expectation(description: "accept")
        DispatchQueue.global().async {
            accepted = accept(server.fd, nil, nil)
            acceptedPeer.fulfill()
        }
        let result = resolved("connect", ["ipAddress": "127.0.0.1", "port": server.port, "timeout": 5])
        wait(for: [acceptedPeer], timeout: 5)
        XCTAssertGreaterThanOrEqual(accepted, 0)
        let peer = accepted
        addTeardownBlock { close(peer) }
        return (try XCTUnwrap(result["client"] as? Int), peer)
    }

    private func base64(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
    }

    // MARK: - Error codes

    func testInvalidOptionsRejectWithInvalidArgument() {
        assertRejects("connect", [:], code: TcpSocketPlugin.ErrorCode.invalidArgument)
        assertRejects("connect", ["ipAddress": "127.0.0.1", "port": 70000], code: TcpSocketPlugin.ErrorCode.invalidArgument)
        assertRejects("send", ["data": ""], code: TcpSocketPlugin.ErrorCode.invalidArgument)
        assertRejects("send", ["client": 42, "data": ""], code: TcpSocketPlugin.ErrorCode.invalidArgument)
        assertRejects("read", ["client": 42], code: TcpSocketPlugin.ErrorCode.invalidArgument)
        assertRejects("disconnect", [:], code: TcpSocketPlugin.ErrorCode.invalidArgument)
        assertRejects("disconnect", ["client": 42], code: TcpSocketPlugin.ErrorCode.invalidArgument)
        assertRejects("stopListening", [:], code: TcpSocketPlugin.ErrorCode.invalidArgument)
        assertRejects("stopListening", ["server": 42], code: TcpSocketPlugin.ErrorCode.invalidArgument)
    }

    func testTimedOutConnectRejectsWithConnectFailed() {
        let port = silentPort()
        assertRejects("connect", ["ipAddress": "127.0.0.1", "port": port, "timeout": 1],
                      code: TcpSocketPlugin.ErrorCode.connectFailed)
    }

    func testRefusedConnectRejectsAtOnce() {
        let server = peerServer()
        close(server.fd)
        // Not after the 10 s timeout: NWConnection waits on a refused port, the plugin does not.
        assertRejects("connect", ["ipAddress": "127.0.0.1", "port": server.port, "timeout": 10],
                      code: TcpSocketPlugin.ErrorCode.connectFailed, timeout: 3)
    }

    func testUnknownHostRejectsWithConnectFailed() {
        assertRejects("connect", ["ipAddress": "no-such-host.invalid", "port": 80, "timeout": 10],
                      code: TcpSocketPlugin.ErrorCode.connectFailed, timeout: 12)
    }

    func testInvalidBase64RejectsWithInvalidArgument() throws {
        let (client, _) = try connectedPair()
        assertRejects("send", ["client": client, "data": "%%%"], code: TcpSocketPlugin.ErrorCode.invalidArgument)
    }

    // MARK: - Client

    func testSendAndReadRoundTrip() throws {
        let (client, peer) = try connectedPair()

        _ = resolved("send", ["client": client, "data": base64("hello")])
        XCTAssertEqual(peerRead(peer), "hello")

        peerWrite(peer, "world")
        let result = resolved("read", ["client": client, "expectLen": 1024, "timeout": 5])
        XCTAssertEqual(result["result"] as? String, base64("world"))
    }

    func testReadHonoursExpectLen() throws {
        let (client, peer) = try connectedPair()
        peerWrite(peer, "abcdef")

        let first = resolved("read", ["client": client, "expectLen": 4, "timeout": 5])
        let second = resolved("read", ["client": client, "expectLen": 4, "timeout": 5])
        XCTAssertEqual(first["result"] as? String, base64("abcd"))
        XCTAssertEqual(second["result"] as? String, base64("ef"))
    }

    func testReadOnASilentPeerResolvesEmptyAfterTimeout() throws {
        let (client, _) = try connectedPair()
        let started = Date()
        let result = resolved("read", ["client": client, "expectLen": 16, "timeout": 1])
        XCTAssertEqual(result["result"] as? String, "")
        XCTAssertGreaterThan(Date().timeIntervalSince(started), 0.8)
    }

    func testReadWithTimeoutZeroReturnsAtOnce() throws {
        let (client, peer) = try connectedPair()
        let started = Date()
        XCTAssertEqual(resolved("read", ["client": client, "timeout": 0])["result"] as? String, "")
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)

        // What has arrived meanwhile is there for the next one.
        peerWrite(peer, "abc")
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(resolved("read", ["client": client, "timeout": 0])["result"] as? String, base64("abc"))
    }

    func testPeerCloseFiresDisconnectionOnceAndLaterCallsRejectClosed() throws {
        let (client, peer) = try connectedPair()
        var disconnected: [Int] = []
        listen(for: "disconnection") { disconnected.append($0["client"] as? Int ?? -1) }

        close(peer)
        let result = resolved("read", ["client": client, "expectLen": 16, "timeout": 5])
        XCTAssertEqual(result["result"] as? String, "")
        XCTAssertEqual(disconnected, [client])

        assertRejects("read", ["client": client], code: TcpSocketPlugin.ErrorCode.closed)
        assertRejects("send", ["client": client, "data": base64("x")], code: TcpSocketPlugin.ErrorCode.closed)
        XCTAssertEqual(disconnected, [client])
    }

    func testDataBeforeThePeerClosesIsReadFirst() throws {
        let (client, peer) = try connectedPair()
        peerWrite(peer, "last words")
        close(peer)
        Thread.sleep(forTimeInterval: 0.3)

        XCTAssertEqual(resolved("read", ["client": client, "timeout": 5])["result"] as? String, base64("last words"))
        XCTAssertEqual(resolved("read", ["client": client, "timeout": 5])["result"] as? String, "")
        assertRejects("read", ["client": client], code: TcpSocketPlugin.ErrorCode.closed)
    }

    func testDisconnectIsIdempotentAndClosesTheClient() throws {
        let (client, _) = try connectedPair()
        var disconnected = 0
        listen(for: "disconnection") { _ in disconnected += 1 }

        XCTAssertEqual(resolved("disconnect", ["client": client])["client"] as? Int, client)
        XCTAssertEqual(resolved("disconnect", ["client": client])["client"] as? Int, client)
        assertRejects("send", ["client": client, "data": base64("x")], code: TcpSocketPlugin.ErrorCode.closed)
        assertRejects("read", ["client": client], code: TcpSocketPlugin.ErrorCode.closed)
        // A local disconnect is not a peer event.
        XCTAssertEqual(disconnected, 0)
    }

    func testDisconnectEndsAWaitingRead() throws {
        let (client, _) = try connectedPair()
        let settled = expectation(description: "read settled")
        var code: String?
        let call = CAPPluginCall(callbackId: "read", methodName: "read",
                                 options: ["client": client, "timeout": 30], success: { _, _ in
            settled.fulfill()
        }, error: { error in
            code = error?.code
            settled.fulfill()
        })!
        plugin.read(call)
        Thread.sleep(forTimeInterval: 0.2)
        _ = resolved("disconnect", ["client": client])
        wait(for: [settled], timeout: 5)
        XCTAssertEqual(code, TcpSocketPlugin.ErrorCode.closed)
    }

    func testSendToAPeerThatDoesNotReadTimesOut() throws {
        let (client, _) = try connectedPair()
        var disconnected: [Int] = []
        listen(for: "disconnection") { disconnected.append($0["client"] as? Int ?? -1) }

        // More than the loopback send and receive buffers hold together.
        let data = Data(count: 64 << 20).base64EncodedString()
        assertRejects("send", ["client": client, "data": data, "timeout": 1],
                      code: TcpSocketPlugin.ErrorCode.timeout, timeout: 10)
        XCTAssertEqual(disconnected, [client])
        assertRejects("read", ["client": client], code: TcpSocketPlugin.ErrorCode.closed)
    }

    func testLargeRoundTripArrivesWhole() throws {
        let (client, peer) = try connectedPair()
        var bytes = [UInt8](repeating: 0, count: 3 << 20)
        for index in bytes.indices { bytes[index] = UInt8(truncatingIfNeeded: index &* 31) }

        // The peer echoes everything back.
        DispatchQueue.global().async {
            var buffer = [UInt8](repeating: 0, count: 65536)
            var echoed = 0
            while echoed < bytes.count {
                let count = recv(peer, &buffer, buffer.count, 0)
                if count <= 0 { return }
                _ = buffer.withUnsafeBytes { Darwin.send(peer, $0.baseAddress, count, 0) }
                echoed += count
            }
        }
        _ = resolved("send", ["client": client, "data": Data(bytes).base64EncodedString()], timeout: 10)
        var received = Data()
        while received.count < bytes.count {
            let chunk = resolved("read", ["client": client, "expectLen": 1 << 20, "timeout": 5])["result"] as? String
            guard let text = chunk, !text.isEmpty, let data = Data(base64Encoded: text) else { break }
            received.append(data)
        }
        XCTAssertEqual(received, Data(bytes))
    }

    func testManySmallReadsOfAStreamGetEveryByteInOrder() throws {
        let (client, peer) = try connectedPair()
        var bytes = [UInt8](repeating: 0, count: 2 << 20)
        for index in bytes.indices { bytes[index] = UInt8(truncatingIfNeeded: index &* 7 &+ index >> 10) }
        // The peer keeps the read-ahead buffer topped up while reads take a little at a time.
        DispatchQueue.global().async {
            _ = bytes.withUnsafeBytes { raw in
                var sent = 0
                while sent < raw.count {
                    let count = Darwin.send(peer, raw.baseAddress!.advanced(by: sent), raw.count - sent, 0)
                    if count <= 0 { return }
                    sent += count
                }
            }
        }
        var received = Data()
        while received.count < bytes.count {
            let chunk = resolved("read", ["client": client, "expectLen": 1000, "timeout": 5])["result"] as? String
            guard let text = chunk, !text.isEmpty, let data = Data(base64Encoded: text) else { break }
            XCTAssertLessThanOrEqual(data.count, 1000)
            received.append(data)
        }
        XCTAssertEqual(received, Data(bytes))
    }

    // MARK: - Server

    func testListenEmitsConnectionForAnAcceptedPeer() throws {
        let connected = expectation(description: "connection")
        var event: [String: Any] = [:]
        listen(for: "connection") {
            event = $0
            connected.fulfill()
        }

        // Port 0: the system picks a free one, and listen reports it.
        let listening = resolved("listen", ["port": 0])
        let server = try XCTUnwrap(listening["server"] as? Int)
        let port = try XCTUnwrap(listening["port"] as? Int)
        XCTAssertGreaterThan(port, 0)
        let peer = peerConnect(port: port)
        wait(for: [connected], timeout: 5)

        XCTAssertEqual(event["server"] as? Int, server)
        XCTAssertEqual(event["address"] as? String, "127.0.0.1")
        let client = try XCTUnwrap(event["client"] as? Int)

        // The accepted peer is an ordinary client.
        peerWrite(peer, "ping")
        XCTAssertEqual(resolved("read", ["client": client, "expectLen": 16, "timeout": 5])["result"] as? String,
                       base64("ping"))

        _ = resolved("stopListening", ["server": server])
        // Idempotent, and the accepted client stays open.
        _ = resolved("stopListening", ["server": server])
        _ = resolved("send", ["client": client, "data": base64("pong")])
        XCTAssertEqual(peerRead(peer), "pong")
    }

    func testConnectionBeforeAnyListenerIsRetained() throws {
        let port = try XCTUnwrap(resolved("listen", ["port": 0])["port"] as? Int)
        _ = peerConnect(port: port)

        // Delivered to the first listener, however late it comes.
        let connected = expectation(description: "connection")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.listen(for: "connection") { _ in connected.fulfill() }
        }
        wait(for: [connected], timeout: 5)
    }

    func testListenOnABusyPortRejectsWithListenFailed() throws {
        let listening = resolved("listen", ["port": 0])
        let port = try XCTUnwrap(listening["port"] as? Int)
        assertRejects("listen", ["port": port], code: TcpSocketPlugin.ErrorCode.listenFailed)

        _ = resolved("stopListening", ["server": try XCTUnwrap(listening["server"] as? Int)])
    }

    func testListenRightAfterStopListeningOnTheSamePort() throws {
        // NWListener lets go of the port after cancel() returns: stopListening waits for that.
        var port = 0
        for _ in 0..<20 {
            let listening = resolved("listen", ["port": port])
            port = try XCTUnwrap(listening["port"] as? Int)
            _ = resolved("stopListening", ["server": try XCTUnwrap(listening["server"] as? Int)])
        }
    }
}
