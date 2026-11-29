// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
@testable import IcomProtocol

/// Deterministic in-memory UDP socket mock for protocol and stream state-machine tests.
public actor MockDatagramSocket: UDPDatagramSocket {
    public private(set) var localPort: UInt16
    public private(set) var localIPv4: UInt32
    public private(set) var connectedHost: String?
    public private(set) var connectedRemotePort: UInt16?
    public private(set) var isClosed = false
    public private(set) var sentDatagrams: [Data] = []

    public nonisolated let incoming: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var onSendHook: (@Sendable (Data) async throws -> Void)?
    private var sendWaiters: [CheckedContinuation<Data, Never>] = []
    private static let nextEphemeralPort = PortCounter()

    public init(localIPv4: UInt32 = 0xC0A8_0164, initialPort: UInt16 = 0) {
        self.localIPv4 = localIPv4
        self.localPort = initialPort
        let stream = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        self.incoming = stream.stream
        self.continuation = stream.continuation
    }

    public func setOnSend(_ hook: (@Sendable (Data) async throws -> Void)?) {
        self.onSendHook = hook
    }

    public func bind(localPort: UInt16) async throws {
        guard !isClosed else { throw RadioClientError.disconnected("Socket closed") }
        if localPort != 0 {
            self.localPort = localPort
        } else if self.localPort == 0 {
            self.localPort = Self.nextEphemeralPort.next()
        }
    }

    public func connect(host: String, remotePort: UInt16) async throws {
        guard !isClosed else { throw RadioClientError.disconnected("Socket closed") }
        if self.localPort == 0 {
            self.localPort = Self.nextEphemeralPort.next()
        }
        self.connectedHost = host
        self.connectedRemotePort = remotePort
    }

    public func send(_ data: Data) async throws {
        guard !isClosed else { throw RadioClientError.disconnected("Socket closed") }
        sentDatagrams.append(data)
        if !sendWaiters.isEmpty {
            let waiter = sendWaiters.removeFirst()
            waiter.resume(returning: data)
        }
        if let hook = onSendHook {
            try await hook(data)
        }
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        continuation.finish()
    }

    /// Simulates a datagram arriving from the remote radio.
    public func injectIncoming(_ data: Data) {
        guard !isClosed else { return }
        continuation.yield(data)
    }

    public func clearSent() {
        sentDatagrams.removeAll()
    }

    public func waitForNextSent() async -> Data {
        await withCheckedContinuation { cont in
            sendWaiters.append(cont)
        }
    }
}

private final class PortCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt16 = 54_000
    func next() -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        current &+= 1
        return current
    }
}
