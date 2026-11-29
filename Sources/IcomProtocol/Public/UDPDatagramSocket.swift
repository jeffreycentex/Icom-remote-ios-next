// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Minimal datagram socket abstraction supporting pre-bound local UDP ports (per wfview icomUdpHandler)
/// and deterministic mock injection for unit testing without hardware or network sockets.
public protocol UDPDatagramSocket: Sendable {
    var localPort: UInt16 { get async }
    var localIPv4: UInt32 { get async }
    nonisolated var incoming: AsyncStream<Data> { get }

    /// Reserves/binds a local UDP port (pass 0 for OS-assigned ephemeral port) before or during connection.
    func bind(localPort: UInt16) async throws
    /// Connects the datagram endpoint to the remote host and UDP port and begins receiving datagrams.
    func connect(host: String, remotePort: UInt16) async throws
    /// Sends a single UDP datagram preserving message boundaries.
    func send(_ data: Data) async throws
    /// Closes the socket and finishes `incoming`.
    func close() async
}

public typealias UDPDatagramSocketFactory = @Sendable () -> any UDPDatagramSocket
