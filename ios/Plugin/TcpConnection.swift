import Foundation
import Network

/// One TCP connection on Network.framework: opened by `connect`, or accepted by a listener.
///
/// All state but `isOpen` lives on `queue`, the connection's own serial queue, where
/// Network.framework calls back as well: no locks around it, and a silent peer holds up nobody
/// else. Completions are called on that queue.
///
/// Bytes are received ahead of `read` calls, up to `readAheadLimit`: a `read` with timeout 0 then
/// gets what has arrived, as `recv` on a socket would. Past the limit the connection stops
/// receiving, and TCP flow control holds the peer back, as with a socket nobody reads.
final class TcpConnection {
    enum StartResult {
        case ready
        case failed(String)
    }

    enum ReadResult {
        /// At most the length asked for.
        case data(Data)
        /// Nothing arrived within the timeout.
        case nothing
        /// The peer closed the connection; nothing more will come.
        case ended
        /// Reset and the like: the peer is gone.
        case failed(String)
        /// Closed on this side.
        case closed
    }

    enum SendResult {
        case sent
        case closed
        case failed(String)
    }

    static let readAheadLimit = 1 << 20
    private static let receiveChunk = 65536

    let connection: NWConnection
    let queue = DispatchQueue(label: "tcp-socket.connection", qos: .userInitiated)

    /// Guards `closed`, which other threads read to answer "Socket closed" at once.
    private let lock = NSLock()
    private var closed = false

    // Confined to `queue`.
    private var onStart: ((StartResult) -> Void)?
    private var startTimer: DispatchWorkItem?
    /// Why the connect is waiting, for the timeout's message.
    private var waitingFor: NWError?
    /// Received bytes; the first `head` of them are read already. Not `removeFirst`: Data keeps
    /// the storage of the removed bytes and appends behind them, so a peer that streams to a
    /// reader that never quite catches up would grow it without end.
    private var buffer = Data()
    private var head = 0
    /// Waiting for the user's answer to the local network prompt.
    private var waitingForPrompt = false
    private var receiving = false
    private var ended = false
    private var failure: NWError?
    /// Reads go one at a time, in call order: two at once would split one message between them.
    private var reads: [PendingRead] = []

    private final class PendingRead {
        let maxLength: Int
        let timeout: Int
        let completion: (ReadResult) -> Void
        var timer: DispatchWorkItem?

        init(maxLength: Int, timeout: Int, completion: @escaping (ReadResult) -> Void) {
            self.maxLength = maxLength
            self.timeout = timeout
            self.completion = completion
        }
    }

    init(host: String, port: NWEndpoint.Port) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
    }

    init(accepted: NWConnection) {
        connection = accepted
    }

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !closed
    }

    /// The peer's address, without port or IPv6 zone; an IPv4-mapped IPv6 address as plain IPv4.
    var remoteAddress: String {
        guard case .hostPort(let host, _) = connection.endpoint else { return "" }
        let text: String
        switch host {
        case .ipv4(let address):
            text = "\(address)"
        case .ipv6(let address):
            text = address.asIPv4.map { "\($0)" } ?? "\(address)"
        case .name(let name, _):
            text = name
        @unknown default:
            text = "\(host)"
        }
        return text.split(separator: "%", maxSplits: 1).first.map(String.init) ?? text
    }

    /// Opens the connection (or, for an accepted one, waits until it is usable). With `timeout` 0
    /// there is no limit.
    func start(timeout: Int, completion: @escaping (StartResult) -> Void) {
        queue.async { [self] in
            onStart = completion
            connection.stateUpdateHandler = { [weak self] state in
                self?.stateChanged(state)
            }
            if timeout > 0 {
                let timer = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    var message = "Connection timed out after \(timeout) s"
                    if let reason = self.waitingFor {
                        message += " (\(TcpConnection.describe(reason)))"
                    }
                    self.settleStart(.failed(message))
                }
                startTimer = timer
                queue.asyncAfter(deadline: .now() + .seconds(timeout), execute: timer)
            }
            connection.start(queue: queue)
        }
    }

    private func stateChanged(_ state: NWConnection.State) {
        switch state {
        case .ready:
            settleStart(.ready)
        case .waiting(let error):
            guard onStart != nil else { return }
            // NWConnection waits for a better network instead of failing; a socket would have
            // failed here (refused, unreachable, unknown host), and so does this connect. Except
            // while iOS asks the user for local network access: allowed in time, it goes through.
            waitingFor = error
            if isLocalNetworkDenied(error) && startTimer != nil
                && (waitingForPrompt || TcpConnection.mayWaitForLocalNetworkPrompt()) {
                waitingForPrompt = true
                return
            }
            settleStart(.failed(TcpConnection.describe(error)))
        case .failed(let error):
            if onStart != nil {
                settleStart(.failed(TcpConnection.describe(error)))
            } else if failure == nil {
                // Reported by the next read or send, as with a socket.
                failure = error
                deliver()
            }
        case .cancelled:
            settleStart(.failed("Socket closed"))
        default:
            break
        }
    }

    private func settleStart(_ result: StartResult) {
        guard let completion = onStart else { return }
        onStart = nil
        startTimer?.cancel()
        startTimer = nil
        switch result {
        case .ready:
            receive()
        case .failed:
            markClosed()
            connection.cancel()
        }
        completion(result)
    }

    /// iOS asks once per install, while connections wait; past that, access refused looks just the
    /// same to them, and each connect to the LAN would sit out its whole timeout. So only the
    /// connects of the first minute after the first wait for the answer.
    private static let promptLock = NSLock()
    private static var promptWaitEnds: Date?
    private static let promptWaitWindow: TimeInterval = 60

    private static func mayWaitForLocalNetworkPrompt() -> Bool {
        promptLock.lock()
        defer { promptLock.unlock() }
        let now = Date()
        guard let ends = promptWaitEnds else {
            promptWaitEnds = now.addingTimeInterval(promptWaitWindow)
            return true
        }
        return now < ends
    }

    private func isLocalNetworkDenied(_ error: NWError) -> Bool {
        if connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
            return true
        }
        if case .dns(let code) = error, code == TcpConnection.dnsPolicyDenied {
            return true
        }
        return false
    }

    // MARK: - Reading

    func read(maxLength: Int, timeout: Int, completion: @escaping (ReadResult) -> Void) {
        queue.async { [self] in
            guard isOpen else {
                completion(.closed)
                return
            }
            reads.append(PendingRead(maxLength: maxLength, timeout: timeout, completion: completion))
            if reads.count == 1 {
                startRead()
            }
        }
    }

    private func startRead() {
        guard let read = reads.first else { return }
        guard isOpen else {
            // Closed by the completion of the read before this one (the peer's close, say).
            finishRead(.closed)
            return
        }
        if deliver() { return }
        if read.timeout == 0 {
            finishRead(.nothing)
            return
        }
        let timer = DispatchWorkItem { [weak self, weak read] in
            guard let self = self, let read = read, self.reads.first === read else { return }
            self.finishRead(.nothing)
        }
        read.timer = timer
        queue.asyncAfter(deadline: .now() + .seconds(read.timeout), execute: timer)
    }

    /// Settles the first pending read if there is something for it: data first, then the end.
    @discardableResult
    private func deliver() -> Bool {
        guard let read = reads.first else { return false }
        if buffered > 0 {
            let count = min(read.maxLength, buffered)
            let start = buffer.startIndex + head
            let chunk = buffer.subdata(in: start..<start + count)
            head += count
            compact()
            finishRead(.data(chunk))
            receive()
            return true
        }
        if ended {
            finishRead(.ended)
            return true
        }
        if let failure = failure {
            finishRead(.failed(TcpConnection.describe(failure)))
            return true
        }
        return false
    }

    private var buffered: Int { buffer.count - head }

    /// Drops the bytes read already: all of them once everything is read, else once they make up
    /// most of the buffer, so each byte is copied a bounded number of times.
    private func compact() {
        if head == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= TcpConnection.receiveChunk && head * 2 >= buffer.count {
            buffer = buffer.subdata(in: buffer.startIndex + head..<buffer.endIndex)
            head = 0
        }
    }

    private func finishRead(_ result: ReadResult) {
        let read = reads.removeFirst()
        read.timer?.cancel()
        read.completion(result)
        if !reads.isEmpty {
            startRead()
        }
    }

    private func receive() {
        guard !receiving, !ended, failure == nil, isOpen, buffered < TcpConnection.readAheadLimit else { return }
        receiving = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: TcpConnection.receiveChunk) {
            [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            self.receiving = false
            guard self.isOpen else { return }
            if let data = data, !data.isEmpty {
                self.buffer.append(data)
            }
            if let error = error {
                if self.failure == nil {
                    self.failure = error
                }
            } else if isComplete {
                self.ended = true
            }
            self.deliver()
            self.receive()
        }
    }

    // MARK: - Sending

    /// Sends go out in call order. A send completes once the data is in the system's send
    /// buffer: a peer that does not read keeps it waiting.
    func send(_ data: Data, completion: @escaping (SendResult) -> Void) {
        queue.async { [self] in
            guard isOpen else {
                completion(.closed)
                return
            }
            if let failure = failure {
                completion(.failed(TcpConnection.describe(failure)))
                return
            }
            if data.isEmpty {
                completion(.sent)
                return
            }
            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                guard let self = self, self.isOpen else {
                    completion(.closed)
                    return
                }
                if let error = error {
                    completion(.failed(TcpConnection.describe(error)))
                } else {
                    completion(.sent)
                }
            })
        }
    }

    // MARK: - Closing

    private func markClosed() {
        lock.lock()
        closed = true
        lock.unlock()
    }

    /// Closes the connection. True only for the call that closed it. Pending and later reads and
    /// sends get `.closed`.
    @discardableResult
    func close() -> Bool {
        lock.lock()
        let wasOpen = !closed
        closed = true
        lock.unlock()
        guard wasOpen else { return false }
        queue.async { [self] in
            connection.cancel()
            buffer.removeAll()
            head = 0
            let pending = reads
            reads.removeAll()
            for read in pending {
                read.timer?.cancel()
                read.completion(.closed)
            }
        }
        return true
    }

    // MARK: - Errors

    /// kDNSServiceErr_PolicyDenied: the user has not allowed local network access (yet).
    private static let dnsPolicyDenied: DNSServiceErrorType = -65570
    /// kDNSServiceErr_NoSuchName and kDNSServiceErr_NoSuchRecord.
    private static let dnsUnknownHost: Set<DNSServiceErrorType> = [-65538, -65554]

    static func describe(_ error: NWError) -> String {
        switch error {
        case .posix(let code):
            return String(cString: strerror(code.rawValue))
        case .dns(let code):
            if code == dnsPolicyDenied {
                return "Local network access denied (Settings → Privacy & Security → Local Network)"
            }
            if dnsUnknownHost.contains(code) {
                return "Unknown host"
            }
            return "DNS error \(code)"
        default:
            return error.debugDescription
        }
    }
}
