// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
#if canImport(Network)
import Network
#endif
#if canImport(Darwin)
import Darwin
#endif

/// Network.framework UDP datagram socket with pre-bound ephemeral port reservation for RS-BA1 localSID generation.
public final class NWDatagramSocket: UDPDatagramSocket, @unchecked Sendable {
    public nonisolated let incoming: AsyncStream<Data>

    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.icomremote.nwdatagramsocket")

    private var _localPort: UInt16 = 0
    private var _localIPv4: UInt32 = 0
    private var _isClosed = false
    private var _consecutiveReceiveErrors = 0
    private var _isReceiving = false
    private var _waitingError: String?
    private static let connectTimeout: DispatchTimeInterval = .seconds(10)
    private var connectContinuation: CheckedContinuation<Void, Error>?

    #if canImport(Network)
    private var connection: NWConnection?
    #endif

    public var localPort: UInt16 {
        get async {
            lock.withLock { _localPort }
        }
    }

    public var localIPv4: UInt32 {
        get async {
            lock.withLock { _localIPv4 }
        }
    }

    public init() {
        let stream = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        self.incoming = stream.stream
        self.continuation = stream.continuation
    }

    deinit {
        #if canImport(Network)
        connection?.cancel()
        #endif
        continuation.finish()
    }

    public func bind(localPort: UInt16) async throws {
        let closed = lock.withLock { _isClosed }
        guard !closed else {
            throw RadioClientError.disconnected("UDP socket is closed")
        }

        #if canImport(Darwin)
        let chosenPort: UInt16
        if localPort != 0 {
            chosenPort = localPort
        } else {
            chosenPort = try Self.reserveEphemeralUDPPort()
        }
        let discoveredIP = Self.discoverLocalIPv4()
        lock.withLock {
            _localPort = chosenPort
            if _localIPv4 == 0 && discoveredIP != 0 {
                _localIPv4 = discoveredIP
            }
        }
        #else
        lock.withLock {
            _localPort = localPort
        }
        #endif
    }

    public func connect(host: String, remotePort: UInt16) async throws {
        #if canImport(Network)
        guard let nwRemotePort = NWEndpoint.Port(rawValue: remotePort) else {
            throw RadioClientError.invalidInput("Invalid UDP remote port: \(remotePort)")
        }

        let (alreadyClosed, reservedPort) = lock.withLock { (_isClosed, _localPort) }
        guard !alreadyClosed else {
            throw RadioClientError.disconnected("UDP socket is closed")
        }

        let params = NWParameters.udp
        if reservedPort != 0, let nwLocalPort = NWEndpoint.Port(rawValue: reservedPort) {
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host("0.0.0.0"), port: nwLocalPort)
        }

        let nwConnection = NWConnection(
            host: NWEndpoint.Host(host),
            port: nwRemotePort,
            using: params
        )

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let shouldCancelImmediately: Bool = lock.withLock {
                if _isClosed {
                    return true
                }
                self.connection = nwConnection
                self.connectContinuation = cont
                return false
            }

            if shouldCancelImmediately {
                cont.resume(throwing: RadioClientError.disconnected("UDP socket is closed"))
                return
            }

            nwConnection.stateUpdateHandler = { [weak self] state in
                self?.handleStateChange(state, on: nwConnection)
            }
            nwConnection.start(queue: queue)
            // Bad hostnames, no route and denied Local Network access park the connection in .waiting forever.
            queue.asyncAfter(deadline: .now() + Self.connectTimeout) { [weak self] in
                self?.failPendingConnect(on: nwConnection, host: host)
            }
        }
        #else
        throw RadioClientError.disconnected("Network.framework is unavailable on this platform")
        #endif
    }

    public func send(_ data: Data) async throws {
        #if canImport(Network)
        let activeConnection: NWConnection? = lock.withLock {
            _isClosed ? nil : connection
        }
        guard let activeConnection else {
            throw RadioClientError.disconnected("UDP socket is not connected")
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            activeConnection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: RadioClientError.disconnected("UDP send failed: \(error.localizedDescription)"))
                } else {
                    cont.resume()
                }
            })
        }
        #else
        throw RadioClientError.disconnected("Network.framework is unavailable on this platform")
        #endif
    }

    public func close() async {
        #if canImport(Network)
        let (pendingConnect, activeConnection): (CheckedContinuation<Void, Error>?, NWConnection?) = lock.withLock {
            if _isClosed {
                return (nil, nil)
            }
            _isClosed = true
            let pending = connectContinuation
            connectContinuation = nil
            let conn = connection
            connection = nil
            return (pending, conn)
        }
        pendingConnect?.resume(throwing: RadioClientError.cancelled)
        activeConnection?.stateUpdateHandler = nil
        activeConnection?.cancel()
        continuation.finish()
        #else
        lock.withLock { _isClosed = true }
        continuation.finish()
        #endif
    }

    #if canImport(Network)
    private func handleStateChange(_ state: NWConnection.State, on nwConnection: NWConnection) {
        switch state {
        case .ready:
            updateLocalEndpoint(from: nwConnection)
            let pending: CheckedContinuation<Void, Error>? = lock.withLock {
                let cont = connectContinuation
                connectContinuation = nil
                return cont
            }
            pending?.resume()
            // .ready can recur after .waiting; the first receive loop is still running.
            let shouldReceive = lock.withLock {
                defer { _isReceiving = true }
                return !_isReceiving
            }
            if shouldReceive { scheduleReceive(on: nwConnection) }

        case .waiting(let error):
            lock.withLock { _waitingError = error.localizedDescription }

        case .failed(let error):
            let pending: CheckedContinuation<Void, Error>? = lock.withLock {
                let cont = connectContinuation
                connectContinuation = nil
                return cont
            }
            pending?.resume(throwing: RadioClientError.disconnected("UDP connection failed: \(error.localizedDescription)"))
            handleConnectionTermination()

        case .cancelled:
            let pending: CheckedContinuation<Void, Error>? = lock.withLock {
                let cont = connectContinuation
                connectContinuation = nil
                return cont
            }
            pending?.resume(throwing: RadioClientError.cancelled)
            handleConnectionTermination()

        default:
            break
        }
    }

    private func failPendingConnect(on nwConnection: NWConnection, host: String) {
        let (pending, detail): (CheckedContinuation<Void, Error>?, String?) = lock.withLock {
            defer { connectContinuation = nil }
            return (connectContinuation, _waitingError)
        }
        guard let pending else { return }
        let message: String
        if nwConnection.currentPath?.unsatisfiedReason == .localNetworkDenied {
            message = "Local Network access is off. Allow it for this app in Settings › Privacy & Security › Local Network."
        } else {
            message = "Can't reach \(host). Check the address and your network or VPN." + (detail.map { " (\($0))" } ?? "")
        }
        pending.resume(throwing: RadioClientError.disconnected(message))
        nwConnection.cancel()
    }

    private func scheduleReceive(on nwConnection: NWConnection) {
        nwConnection.receiveMessage { [weak self] content, _, _, error in
            guard let self else { return }
            if let content, !content.isEmpty {
                self.continuation.yield(content)
            }
            let closed = self.lock.withLock { self._isClosed }
            if closed {
                return
            }
            if let error {
                // Only terminate on explicit cancellation; transient ICMP/network hiccups on UDP
                // (e.g. during iOS notifications or Wi-Fi power-save) must not kill the receive loop.
                if case .posix(let code) = error, code == .ECANCELED {
                    self.handleConnectionTermination()
                    return
                }
                let errorCount = self.lock.withLock { () -> Int in
                    self._consecutiveReceiveErrors += 1
                    return self._consecutiveReceiveErrors
                }
                // Back off on repeated receive errors to avoid spinning hot on a wedged path.
                let shift = min(errorCount - 1, 3)
                let delayMs = min(50 * (1 << shift), 500)
                self.queue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
                    guard let self else { return }
                    let stillActive = self.lock.withLock { !self._isClosed && self.connection === nwConnection }
                    if stillActive {
                        self.scheduleReceive(on: nwConnection)
                    }
                }
                return
            }
            self.lock.withLock { self._consecutiveReceiveErrors = 0 }
            self.scheduleReceive(on: nwConnection)
        }
    }

    private func updateLocalEndpoint(from nwConnection: NWConnection) {
        guard case .hostPort(let host, let port) = nwConnection.currentPath?.localEndpoint else {
            return
        }
        var extractedIPv4: UInt32?
        if case .ipv4(let ipv4Address) = host {
            let bytes = ipv4Address.rawValue
            if bytes.count == 4 {
                extractedIPv4 =
                    (UInt32(bytes[bytes.startIndex]) << 24) |
                    (UInt32(bytes[bytes.startIndex + 1]) << 16) |
                    (UInt32(bytes[bytes.startIndex + 2]) << 8) |
                    UInt32(bytes[bytes.startIndex + 3])
            }
        }
        lock.withLock {
            if port.rawValue != 0 {
                _localPort = port.rawValue
            }
            if let extractedIPv4, extractedIPv4 != 0 {
                _localIPv4 = extractedIPv4
            }
        }
    }

    private func handleConnectionTermination() {
        let shouldFinish = lock.withLock { () -> Bool in
            if _isClosed { return false }
            _isClosed = true
            connection = nil
            return true
        }
        if shouldFinish {
            continuation.finish()
        }
    }
    #endif

    #if canImport(Darwin)
    private static func reserveEphemeralUDPPort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            throw RadioClientError.disconnected("Failed to create UDP probe socket: errno \(errno)")
        }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw RadioClientError.disconnected("Failed to bind UDP probe socket: errno \(errno)")
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.getsockname(fd, saPtr, &len)
            }
        }
        guard nameResult == 0 else {
            throw RadioClientError.disconnected("Failed to query UDP probe port: errno \(errno)")
        }
        return UInt16(bigEndian: boundAddr.sin_port)
    }

    private static func discoverLocalIPv4() -> UInt32 {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let firstAddr = addrs else { return 0 }
        defer { freeifaddrs(addrs) }

        var fallbackLoopback: UInt32 = 0
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }
            guard let sa = ifa.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            let ip = UInt32(bigEndian: sin.sin_addr.s_addr)
            let flags = Int32(ifa.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            guard isUp else { continue }
            if isLoopback {
                if fallbackLoopback == 0 { fallbackLoopback = ip }
            } else {
                return ip
            }
        }
        return fallbackLoopback
    }
    #endif
}
