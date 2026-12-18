import Foundation
import Network
import Capacitor

/**
 * Please read the Capacitor iOS Plugin Development Guide
 * here: https://capacitorjs.com/docs/plugins/ios
 */
@objc(TcpSocketPlugin)
public class TcpSocketPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "TcpSocketPlugin"
    public let jsName = "TcpSocket"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "connect", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "send", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "read", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "disconnect", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "listen", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stopListening", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getLocalAddress", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "checkPermissions", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "requestPermissions", returnType: CAPPluginReturnPromise)
    ]

    /// Client ids are indexes into this pool: connections from `connect` and accepted ones alike.
    /// A closed client's slot is nil, so ids stay stable and are never reused, and a stale one
    /// answers "Socket closed". Calls in flight keep their own reference to the connection.
    private var clients: [TcpConnection?] = []
    /// Guards `clients` and `generation`, and the delivery of `connection` events.
    private let clientsLock = NSLock()
    /// Bumped by `closeAll()`: a connect or accept that started for an earlier page closes its
    /// connection instead of adding it to the pool.
    private var generation = 0

    /// A listening socket, and the calls waiting for it to let go of its port.
    private final class Server {
        let listener: NWListener
        private let lock = NSLock()
        private var cancelled = false
        private var onCancelled: [() -> Void] = []

        init(_ listener: NWListener) {
            self.listener = listener
        }

        /// Cancels the listener. `completion` runs once the port is free again: NWListener lets go
        /// of it on its own queue, after `cancel()` has returned.
        func stop(_ completion: (() -> Void)? = nil) {
            lock.lock()
            if cancelled {
                lock.unlock()
                completion?()
                return
            }
            if let completion = completion {
                onCancelled.append(completion)
            }
            lock.unlock()
            listener.cancel()
        }

        /// From the listener's `.cancelled` state.
        func didCancel() {
            lock.lock()
            cancelled = true
            let waiting = onCancelled
            onCancelled = []
            lock.unlock()
            waiting.forEach { $0() }
        }
    }

    /// A stopped server keeps its slot, so ids stay stable.
    private var servers: [Server] = []
    private let serversLock = NSLock()
    private let listenerQueue = DispatchQueue(label: "tcp-socket.listener", qos: .userInitiated)

    /// Watches the web view for a new page; see `load()`.
    private var pageObservation: NSKeyValueObservation?

    override public func load() {
        // The bridge drops every event listener when the web view starts a new page (reload, live
        // update). Connections the old page opened would outlive it unreachable: their ids are
        // lost, a listening one keeps its port. Close them all with the page that owned them.
        pageObservation = webView?.observe(\.isLoading, options: [.new]) { [weak self] _, change in
            if change.newValue == true {
                self?.closeAll()
            }
        }
    }

    deinit {
        closeAll()
    }

    /// Closes every client and server, with no events: the page they belonged to is gone.
    private func closeAll() {
        clientsLock.lock()
        generation += 1
        // Retained for a listener that never came: the new page must not get the old one's clients.
        retainedEventArguments?.removeObject(forKey: "connection")
        let open = clients.compactMap { $0 }
        clients = clients.map { _ in nil }
        clientsLock.unlock()
        open.forEach { $0.close() }

        serversLock.lock()
        let listening = servers
        serversLock.unlock()
        listening.forEach { $0.stop() }
    }

    private func currentGeneration() -> Int {
        clientsLock.lock()
        defer { clientsLock.unlock() }
        return generation
    }

    /// Appends a client and returns its id — or closes it and returns nil when the page it was
    /// opened for is gone. Caller holds `clientsLock`.
    private func addClientLocked(_ connection: TcpConnection, pageGeneration: Int) -> Int? {
        guard pageGeneration == generation else {
            connection.close()
            return nil
        }
        clients.append(connection)
        return clients.count - 1
    }

    private enum Slot {
        /// Never handed out.
        case unknown
        case closed
        case open(TcpConnection)
    }

    private func slot(_ index: Int) -> Slot {
        clientsLock.lock()
        defer { clientsLock.unlock() }
        guard index >= 0, index < clients.count else { return .unknown }
        guard let connection = clients[index], connection.isOpen else { return .closed }
        return .open(connection)
    }

    /// Frees the slot of a closed client.
    private func release(_ index: Int, _ connection: TcpConnection) {
        clientsLock.lock()
        if index < clients.count, clients[index] === connection {
            clients[index] = nil
        }
        clientsLock.unlock()
    }

    /// Closes the client and tells JS the peer is gone — once: only the close that actually
    /// closes the connection emits the event, and a local `disconnect` is not a peer event.
    private func peerGone(_ index: Int, _ connection: TcpConnection) {
        let wasOpen = connection.close()
        release(index, connection)
        if wasOpen {
            notifyListeners("disconnection", data: ["client": index])
        }
    }

    /// How long `listen` waits for the port to be bound; a listener on a fixed port settles sooner.
    private static let listenStartLimit: TimeInterval = 10

    /// Rejection for a call whose work outlived the plugin (bridge torn down meanwhile).
    private static let pluginReleased = "Plugin released"

    /// `code` of a rejection, the same on every platform: `TcpSocketErrorCode` in definitions.ts.
    enum ErrorCode {
        static let invalidArgument = "INVALID_ARGUMENT"
        static let closed = "CLOSED"
        static let timeout = "TIMEOUT"
        static let connectFailed = "CONNECT_FAILED"
        static let listenFailed = "LISTEN_FAILED"
        static let ioError = "IO_ERROR"
    }

    /// Settles a call once, from whichever of two threads gets there first.
    private final class Once {
        private let lock = NSLock()
        private var done = false

        /// True for the first caller only.
        func settle() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    /// The client a call names, or nil after rejecting the call.
    private func openClient(_ call: CAPPluginCall) -> (index: Int, connection: TcpConnection)? {
        let index = call.getInt("client", -1)
        if index == -1 {
            call.reject("No client specified", ErrorCode.invalidArgument)
            return nil
        }
        switch slot(index) {
        case .unknown:
            call.reject("Invalid client index", ErrorCode.invalidArgument)
            return nil
        case .closed:
            call.reject("Socket closed", ErrorCode.closed)
            return nil
        case .open(let connection):
            return (index, connection)
        }
    }

    @objc func connect(_ call: CAPPluginCall) {
        guard let host = call.getString("ipAddress"), !host.isEmpty else {
            call.reject("Must provide ip address to connect", ErrorCode.invalidArgument)
            return
        }
        let port = call.getInt("port", 9100)
        guard port > 0, port <= 65535, let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            call.reject("Port out of range: \(port)", ErrorCode.invalidArgument)
            return
        }
        // Seconds, default 10; 0 = no limit. Clamped so the deadline arithmetic cannot overflow.
        let timeout = min(max(0, call.getInt("timeout", 10)), Int(Int32.max))

        let pageGeneration = currentGeneration()
        let connection = TcpConnection(host: host, port: endpointPort)
        connection.start(timeout: timeout) { [weak self] result in
            switch result {
            case .failed(let message):
                call.reject("Failed to connect to \(host):\(port): \(message)", ErrorCode.connectFailed)
            case .ready:
                guard let self = self else {
                    connection.close()
                    call.reject(TcpSocketPlugin.pluginReleased, ErrorCode.closed)
                    return
                }
                self.clientsLock.lock()
                let index = self.addClientLocked(connection, pageGeneration: pageGeneration)
                self.clientsLock.unlock()
                guard let clientIndex = index else {
                    // The page reloaded while connecting: nobody is left to use this connection.
                    call.reject("Socket closed", ErrorCode.closed)
                    return
                }
                call.resolve(["client": clientIndex])
            }
        }
    }

    @objc func send(_ call: CAPPluginCall) {
        guard let (clientIndex, connection) = openClient(call) else { return }
        guard let base64Data = call.getString("data") else {
            call.reject("No data provided", ErrorCode.invalidArgument)
            return
        }
        guard let data = Data(base64Encoded: base64Data) else {
            call.reject("Invalid base64 data", ErrorCode.invalidArgument)
            return
        }
        // Seconds; 0 (the default) = no limit. Clamped so the deadline arithmetic cannot overflow.
        let timeoutSec = min(max(0, call.getInt("timeout", 0)), Int(Int32.max))

        // Settled once: by the send, or by the timeout — whichever comes first.
        let once = Once()
        // Counted from the call, not from when the sends before it are done: a send queued behind
        // a stuck one still times out, and closing the connection frees both.
        let watchdog: DispatchWorkItem? = timeoutSec == 0 ? nil : DispatchWorkItem { [weak self] in
            guard once.settle() else { return }
            // The peer is not reading; the connection is of no use with half a message in it.
            self?.peerGone(clientIndex, connection)
            call.reject("Send timed out", ErrorCode.timeout)
        }
        if let watchdog = watchdog {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .seconds(timeoutSec), execute: watchdog)
        }

        connection.send(data) { [weak self] result in
            guard once.settle() else { return }
            watchdog?.cancel()
            switch result {
            case .sent:
                call.resolve()
            case .closed:
                call.reject("Socket closed", ErrorCode.closed)
            case .failed(let message):
                // Broken pipe / connection reset: the peer is gone.
                self?.peerGone(clientIndex, connection)
                call.reject(message, ErrorCode.ioError)
            }
        }
    }

    @objc func read(_ call: CAPPluginCall) {
        guard let (clientIndex, connection) = openClient(call) else { return }
        let expectLen = max(1, call.getInt("expectLen", 1024))
        // Seconds, default 10; 0 = only what is already there.
        let timeout = min(max(0, call.getInt("timeout", 10)), Int(Int32.max))

        connection.read(maxLength: expectLen, timeout: timeout) { [weak self] result in
            switch result {
            case .data(let data):
                // Raw bytes as base64: the caller decides how to decode them.
                call.resolve(["result": data.base64EncodedString()])
            case .nothing:
                // Peer connected and went silent: not an error for the caller, just nothing to read.
                call.resolve(["result": ""])
            case .ended:
                // End of stream: the peer closed. Report it once; further reads are rejected.
                self?.peerGone(clientIndex, connection)
                call.resolve(["result": ""])
            case .failed(let message):
                // Connection reset and the like: the peer is gone.
                self?.peerGone(clientIndex, connection)
                call.reject(message, ErrorCode.ioError)
            case .closed:
                call.reject("Socket closed", ErrorCode.closed)
            }
        }
    }

    @objc func disconnect(_ call: CAPPluginCall) {
        let clientIndex = call.getInt("client", -1)
        if clientIndex == -1 {
            call.reject("No client specified", ErrorCode.invalidArgument)
            return
        }
        switch slot(clientIndex) {
        case .unknown:
            call.reject("Invalid client index", ErrorCode.invalidArgument)
            return
        case .closed:
            // Idempotent.
            break
        case .open(let connection):
            // A read waiting on this connection gets "Socket closed".
            connection.close()
            release(clientIndex, connection)
        }
        call.resolve(["client": clientIndex])
    }

    @objc func listen(_ call: CAPPluginCall) {
        let port = call.getInt("port", 9100)
        guard port >= 0, port <= 65535 else {
            call.reject("Port out of range: \(port)", ErrorCode.invalidArgument)
            return
        }
        let listener: NWListener
        do {
            let endpointPort = port == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(rawValue: UInt16(port)) ?? .any
            listener = try NWListener(using: .tcp, on: endpointPort)
        } catch {
            call.reject(Self.describe(error), ErrorCode.listenFailed)
            return
        }
        let server = Server(listener)
        serversLock.lock()
        servers.append(server)
        let serverIndex = servers.count - 1
        serversLock.unlock()
        let pageGeneration = currentGeneration()

        // Settled once: when the port is bound, when binding it failed (a busy port), or when the
        // listener gives up waiting for a network.
        let once = Once()
        let resolve = { (boundPort: Int) in
            if once.settle() {
                call.resolve(["server": serverIndex, "port": boundPort])
            }
        }
        let reject = { (message: String) in
            if once.settle() {
                server.stop()
                call.reject(message, ErrorCode.listenFailed)
            }
        }
        var waitingFor: NWError?
        listener.stateUpdateHandler = { [weak server] state in
            switch state {
            case .ready:
                resolve(Int(server?.listener.port?.rawValue ?? 0))
            case .waiting(let error):
                // No network to listen on (airplane mode, Wi-Fi still joining). A socket binds
                // regardless, and this listener accepts once the network is there: with the port
                // known already, that is a listening server. Port 0 waits for the port to be picked.
                waitingFor = error
                NSLog("TcpSocket: listener waiting: \(TcpConnection.describe(error))")
                if port != 0 {
                    resolve(port)
                } else if let picked = server?.listener.port?.rawValue, picked != 0 {
                    resolve(Int(picked))
                }
            case .failed(let error):
                reject(TcpConnection.describe(error))
                // No event once it was listening: as on Android, a listener that broke for good is
                // only logged.
                NSLog("TcpSocket: listener failed, closing it: \(TcpConnection.describe(error))")
                server?.stop()
            case .cancelled:
                server?.didCancel()
                // stopListening or a page reload before the port was bound.
                reject("Server closed")
            default:
                break
            }
        }
        listenerQueue.asyncAfter(deadline: .now() + TcpSocketPlugin.listenStartLimit) {
            var message = "Server not listening after \(Int(TcpSocketPlugin.listenStartLimit)) s"
            if let reason = waitingFor {
                message += " (\(TcpConnection.describe(reason)))"
            }
            reject(message)
        }
        listener.newConnectionHandler = { [weak self] accepted in
            guard let self = self else {
                accepted.cancel()
                return
            }
            self.accept(accepted, server: serverIndex, pageGeneration: pageGeneration)
        }
        listener.start(queue: listenerQueue)
    }

    private func accept(_ accepted: NWConnection, server serverIndex: Int, pageGeneration: Int) {
        let connection = TcpConnection(accepted: accepted)
        // Ready at once in practice; the limit only drops a peer that never finishes its handshake.
        connection.start(timeout: 10) { [weak self] result in
            guard case .ready = result, let self = self else {
                connection.close()
                return
            }
            self.clientsLock.lock()
            defer { self.clientsLock.unlock() }
            guard let clientIndex = self.addClientLocked(connection, pageGeneration: pageGeneration) else {
                // Accepted just as the page reloaded: closeAll() closes the server too.
                return
            }
            // Retained: a peer may connect before JS has attached its listener, and the client
            // would otherwise be unreachable from JS. Under the lock, so closeAll() cannot run
            // between the generation check and the event being retained.
            self.notifyListeners("connection", data: [
                "server": serverIndex,
                "client": clientIndex,
                "address": connection.remoteAddress
            ], retainUntilConsumed: true)
        }
    }

    @objc func stopListening(_ call: CAPPluginCall) {
        let serverIndex = call.getInt("server", -1)
        if serverIndex == -1 {
            call.reject("No server specified", ErrorCode.invalidArgument)
            return
        }

        serversLock.lock()
        let found = serverIndex >= 0 && serverIndex < servers.count ? servers[serverIndex] : nil
        serversLock.unlock()
        guard let server = found else {
            call.reject("Invalid server index", ErrorCode.invalidArgument)
            return
        }
        // Idempotent; connections it accepted stay open. Resolved once the port is free, so a
        // listen on it right after does not find it busy.
        server.stop {
            call.resolve()
        }
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? NWError {
            return TcpConnection.describe(error)
        }
        return error.localizedDescription
    }

    /// iOS has no API to request local network access or to query it up front: the system asks
    /// the user by itself on the first local connection (given `NSLocalNetworkUsageDescription`).
    /// So there is nothing for the app to do here, and `localNetwork` is reported as granted, as
    /// on Android before 17. It means "nothing to request", not that the user allowed it.
    @objc override public func checkPermissions(_ call: CAPPluginCall) {
        call.resolve(["localNetwork": "granted"])
    }

    @objc override public func requestPermissions(_ call: CAPPluginCall) {
        call.resolve(["localNetwork": "granted"])
    }

    /// Address of this device in the local network: the Wi-Fi interface (en0) first, IPv4 first.
    /// Peers reach the device at this address without internet; the app sends it with heartbeats.
    @objc func getLocalAddress(_ call: CAPPluginCall) {
        var candidates: [(name: String, ip: String, isV4: Bool)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else {
            call.resolve([:])
            return
        }
        defer { freeifaddrs(ifaddr) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr else { continue }
            let family = addr.pointee.sa_family
            guard family == UInt8(AF_INET) || family == UInt8(AF_INET6) else { continue }
            let flags = Int32(current.pointee.ifa_flags)
            // RUNNING too: an interface that is up without a link keeps its stale address.
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            let name = String(cString: current.pointee.ifa_name)
            // Wi-Fi is en0; other en*/bridge interfaces come next, cellular (pdp_ip*) is useless to peers.
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                var ip = String(cString: host)
                if let zone = ip.firstIndex(of: "%") { ip = String(ip[..<zone]) }
                let isV4 = family == UInt8(AF_INET)
                if !isV4 && ip.hasPrefix("fe80") { continue }
                candidates.append((name: name, ip: ip, isV4: isV4))
            }
        }
        let best = candidates.sorted { left, right in
            if left.name == "en0" && right.name != "en0" { return true }
            if left.name != "en0" && right.name == "en0" { return false }
            if left.isV4 != right.isV4 { return left.isV4 }
            return left.name < right.name
        }.first
        guard let found = best else {
            call.resolve([:])
            return
        }
        call.resolve(["ip": found.ip, "interfaceName": found.name])
    }
}
