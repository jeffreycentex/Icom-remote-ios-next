// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum UDPStreamKind: String, Sendable {
    case control
    case civ
    case audio
}

public struct UDPStreamConfig: Sendable {
    public var kind: UDPStreamKind
    public var sendsPeriodicIdle: Bool
    public var includesIdleInRxSequence: Bool
    public var pingInterval: Duration
    public var activeIdleInterval: Duration
    public var quietIdleInterval: Duration
    public var retransmitTickInterval: Duration
    public var handshakeRetryInterval: Duration
    public var maxHandshakeAttempts: Int

    public init(
        kind: UDPStreamKind,
        sendsPeriodicIdle: Bool,
        includesIdleInRxSequence: Bool,
        pingInterval: Duration = .milliseconds(500),
        activeIdleInterval: Duration = .milliseconds(100),
        quietIdleInterval: Duration = .seconds(1),
        retransmitTickInterval: Duration = .milliseconds(100),
        handshakeRetryInterval: Duration = .milliseconds(500),
        maxHandshakeAttempts: Int = 6
    ) {
        self.kind = kind
        self.sendsPeriodicIdle = sendsPeriodicIdle
        self.includesIdleInRxSequence = includesIdleInRxSequence
        self.pingInterval = pingInterval
        self.activeIdleInterval = activeIdleInterval
        self.quietIdleInterval = quietIdleInterval
        self.retransmitTickInterval = retransmitTickInterval
        self.handshakeRetryInterval = handshakeRetryInterval
        self.maxHandshakeAttempts = maxHandshakeAttempts
    }

    public static func standard(for kind: UDPStreamKind) -> UDPStreamConfig {
        switch kind {
        case .control, .civ:
            UDPStreamConfig(
                kind: kind,
                sendsPeriodicIdle: true,
                includesIdleInRxSequence: true,
                pingInterval: .milliseconds(500),
                activeIdleInterval: .milliseconds(100),
                quietIdleInterval: .seconds(1),
                retransmitTickInterval: .milliseconds(100),
                handshakeRetryInterval: .milliseconds(500),
                maxHandshakeAttempts: 6
            )
        case .audio:
            UDPStreamConfig(
                kind: .audio,
                sendsPeriodicIdle: false,
                includesIdleInRxSequence: false,
                pingInterval: .milliseconds(500),
                activeIdleInterval: .seconds(1),
                quietIdleInterval: .seconds(1),
                retransmitTickInterval: .milliseconds(100),
                handshakeRetryInterval: .milliseconds(500),
                maxHandshakeAttempts: 6
            )
        }
    }
}

public enum UDPStreamEvent: Equatable, Sendable {
    case payload(Data)
    case remoteDisconnected
    case rttUpdated(milliseconds: Int)
    case socketClosed
}

/// Manages the RS-BA1 UDP stream lifecycle: 0x03/0x04/0x06 handshake, ping/RTT,
/// tracked TX history, RX sequence reordering, and retransmit serving/requests.
public actor UDPStreamActor {
    public nonisolated let events: AsyncStream<UDPStreamEvent>
    public private(set) var localSID: UInt32 = 0
    public private(set) var remoteSID: UInt32 = 0
    public private(set) var boundLocalPort: UInt16 = 0
    public private(set) var rttSeconds: Double = 0
    public private(set) var lastReceivedAt: ContinuousClock.Instant = .now

    private let config: UDPStreamConfig
    private let socket: any UDPDatagramSocket
    private let eventContinuation: AsyncStream<UDPStreamEvent>.Continuation
    private let streamOrigin: ContinuousClock.Instant = .now

    private var sendSeq: UInt16 = 1
    private var pingSendSeq: UInt16 = 0
    private var lastPingSentAt: ContinuousClock.Instant?
    private var lastTrackedSendAt: ContinuousClock.Instant = .now
    private var lastNonIdleActivityAt: ContinuousClock.Instant = .now

    private var txHistory = TxHistoryBuffer()
    private var rxTracker = RxSequenceTracker()

    private var receiveTask: Task<Void, Never>?
    private var handshakeTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var retransmitTask: Task<Void, Never>?

    private struct HandshakeWaiter {
        let id: UInt64
        let expectedType: UInt16
        let continuation: CheckedContinuation<Data, Error>
    }

    private var nextHandshakeID: UInt64 = 0
    private var cancelledHandshakeID: UInt64 = 0
    private var handshakeWaiter: HandshakeWaiter?
    private var isStopped = false
    private var eventsFinished = false

    public init(config: UDPStreamConfig, socket: any UDPDatagramSocket) {
        self.config = config
        self.socket = socket
        let stream = AsyncStream<UDPStreamEvent>.makeStream(bufferingPolicy: .unbounded)
        self.events = stream.stream
        self.eventContinuation = stream.continuation
    }

    public func bindLocal(port: UInt16 = 0) async throws -> UInt16 {
        try await socket.bind(localPort: port)
        let portNow = await socket.localPort
        let ipv4Now = await socket.localIPv4
        boundLocalPort = portNow
        localSID = RSBA1Constants.makeLocalSID(ipv4: ipv4Now, port: portNow)
        return portNow
    }

    public func start(host: String, remotePort: UInt16) async throws {
        if boundLocalPort == 0 {
            _ = try await bindLocal(port: 0)
        }
        try await socket.connect(host: host, remotePort: remotePort)

        // Refresh local endpoint identity in case connect populated localIPv4/localPort.
        let connectedPort = await socket.localPort
        let connectedIPv4 = await socket.localIPv4
        if connectedPort != 0 {
            boundLocalPort = connectedPort
            localSID = RSBA1Constants.makeLocalSID(ipv4: connectedIPv4, port: connectedPort)
        }

        startReceiveLoop()

        do {
            // Step 1: Are You There (0x03) -> I Am Here (0x04)
            let areYouThere = Self.makeControlPacket(
                type: RSBA1Constants.pktTypeAreYouThere,
                seq: 0,
                sentID: localSID,
                rcvdID: 0
            )
            let iAmHere = try await performHandshakeStep(
                expectedType: RSBA1Constants.pktTypeIAmHere,
                timeoutMessage: "\(config.kind.rawValue) stream did not answer Are You There",
                packet: areYouThere
            )
            remoteSID = iAmHere.readU32BE(at: 8)

            // Step 2: Are You Ready (0x06) -> I Am Ready (0x06)
            let areYouReady = Self.makeControlPacket(
                type: RSBA1Constants.pktTypeAreYouReady,
                seq: 1,
                sentID: localSID,
                rcvdID: remoteSID
            )
            let iAmReady = try await performHandshakeStep(
                expectedType: RSBA1Constants.pktTypeAreYouReady,
                timeoutMessage: "\(config.kind.rawValue) stream did not answer Are You Ready",
                packet: areYouReady
            )
            let updatedRemoteSID = iAmReady.readU32BE(at: 8)
            if updatedRemoteSID != 0 {
                remoteSID = updatedRemoteSID
            }

            // Stream ready.
            sendSeq = 1
            pingSendSeq = 0
            let now = ContinuousClock.now
            lastReceivedAt = now
            lastTrackedSendAt = now
            lastNonIdleActivityAt = now

            startMaintenanceTasks()
        } catch {
            await stop(sendDisconnect: false)
            throw error
        }
    }

    public func updateSessionIDs(localSID: UInt32, remoteSID: UInt32) {
        self.localSID = localSID
        self.remoteSID = remoteSID
    }

    public func resetRxSequence() {
        rxTracker.reset()
    }

    /// Re-runs the `0x03 -> 0x04 -> 0x06` stream handshake in-place on the already-connected UDP socket
    /// to self-heal if the radio timed out this stream during a transient OS/network stall.
    public func rehandshake() async throws {
        guard !isStopped else {
            throw RadioClientError.disconnected("\(config.kind.rawValue) stream is stopped")
        }

        let areYouThere = Self.makeControlPacket(
            type: RSBA1Constants.pktTypeAreYouThere,
            seq: 0,
            sentID: localSID,
            rcvdID: 0
        )
        let iAmHere = try await performHandshakeStep(
            expectedType: RSBA1Constants.pktTypeIAmHere,
            timeoutMessage: "\(config.kind.rawValue) stream did not answer Are You There",
            packet: areYouThere
        )
        remoteSID = iAmHere.readU32BE(at: 8)

        let areYouReady = Self.makeControlPacket(
            type: RSBA1Constants.pktTypeAreYouReady,
            seq: 1,
            sentID: localSID,
            rcvdID: remoteSID
        )
        let iAmReady = try await performHandshakeStep(
            expectedType: RSBA1Constants.pktTypeAreYouReady,
            timeoutMessage: "\(config.kind.rawValue) stream did not answer Are You Ready",
            packet: areYouReady
        )
        let updatedRemoteSID = iAmReady.readU32BE(at: 8)
        if updatedRemoteSID != 0 {
            remoteSID = updatedRemoteSID
        }

        txHistory.clear()
        rxTracker.reset()
        sendSeq = 1
        let now = ContinuousClock.now
        lastReceivedAt = now
        lastTrackedSendAt = now
        lastNonIdleActivityAt = now
    }

    public func sendTracked(_ packet: Data) async throws {
        guard !isStopped else {
            throw RadioClientError.disconnected("\(config.kind.rawValue) stream is stopped")
        }
        guard packet.count >= RSBA1Constants.controlSize else {
            throw RadioClientError.protocolError("Tracked packet shorter than 16 bytes")
        }

        var stamped = packet
        let seq = sendSeq
        stamped.writeU16LE(seq, at: 6)
        stamped.writeU32BE(localSID, at: 8)
        stamped.writeU32BE(remoteSID, at: 12)

        let now = ContinuousClock.now
        txHistory.record(sequence: seq, packet: stamped, now: now)
        sendSeq &+= 1
        lastTrackedSendAt = now
        if stamped.count > RSBA1Constants.controlSize {
            lastNonIdleActivityAt = now
        }

        try await socket.send(stamped)
    }

    public func sendUntracked(_ packet: Data) async throws {
        guard !isStopped else {
            throw RadioClientError.disconnected("\(config.kind.rawValue) stream is stopped")
        }
        guard packet.count >= RSBA1Constants.controlSize else {
            throw RadioClientError.protocolError("Untracked packet shorter than 16 bytes")
        }

        var stamped = packet
        stamped.writeU32BE(localSID, at: 8)
        stamped.writeU32BE(remoteSID, at: 12)
        try await socket.send(stamped)
    }

    public func stop(sendDisconnect: Bool = true) async {
        guard !isStopped else { return }
        isStopped = true

        cancelBackgroundTasks()
        failHandshake(with: RadioClientError.cancelled)

        if sendDisconnect && (localSID != 0 || remoteSID != 0) {
            let disconnect = Self.makeControlPacket(
                type: RSBA1Constants.pktTypeDisconnect,
                seq: 0,
                sentID: localSID,
                rcvdID: remoteSID
            )
            try? await socket.send(disconnect)
        }

        txHistory.clear()
        await socket.close()
        finishEvents()
    }

    // MARK: - Handshake

    private func performHandshakeStep(
        expectedType: UInt16,
        timeoutMessage: String,
        packet: Data
    ) async throws -> Data {
        try Task.checkCancellation()
        nextHandshakeID &+= 1
        let waiterID = nextHandshakeID
        let retryInterval = config.handshakeRetryInterval
        let maxAttempts = max(1, config.maxHandshakeAttempts)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled || self.cancelledHandshakeID == waiterID || self.isStopped {
                    continuation.resume(throwing: RadioClientError.cancelled)
                    return
                }

                self.handshakeWaiter = HandshakeWaiter(
                    id: waiterID,
                    expectedType: expectedType,
                    continuation: continuation
                )

                self.handshakeTask?.cancel()
                self.handshakeTask = Task { [weak self] in
                    guard let self else { return }
                    for _ in 0..<maxAttempts {
                        if Task.isCancelled { return }
                        do {
                            try await self.sendRaw(packet)
                        } catch {
                            await self.failHandshake(id: waiterID, with: error)
                            return
                        }
                        try? await Task.sleep(for: retryInterval)
                    }
                    if !Task.isCancelled {
                        await self.failHandshake(
                            id: waiterID,
                            with: RadioClientError.handshakeTimeout(timeoutMessage)
                        )
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelHandshake(id: waiterID)
            }
        }
    }

    private func sendRaw(_ data: Data) async throws {
        try await socket.send(data)
    }

    private func cancelHandshake(id: UInt64) {
        cancelledHandshakeID = id
        failHandshake(id: id, with: RadioClientError.cancelled)
    }

    private func failHandshake(id: UInt64? = nil, with error: Error) {
        guard let waiter = handshakeWaiter else { return }
        if let id, waiter.id != id { return }
        handshakeWaiter = nil
        handshakeTask?.cancel()
        handshakeTask = nil
        waiter.continuation.resume(throwing: error)
    }

    // MARK: - Receive & Maintenance Loops

    private func startReceiveLoop() {
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            guard let self else { return }
            for await datagram in socket.incoming {
                if Task.isCancelled { break }
                await self.handleIncoming(datagram)
            }
            await self.handleSocketEOF()
        }
    }

    private func startMaintenanceTasks() {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            guard let self else { return }
            await self.runPingLoop()
        }

        if config.sendsPeriodicIdle {
            idleTask?.cancel()
            idleTask = Task { [weak self] in
                guard let self else { return }
                await self.runIdleLoop()
            }
        }

        retransmitTask?.cancel()
        retransmitTask = Task { [weak self] in
            guard let self else { return }
            await self.runRetransmitLoop()
        }
    }

    private func runPingLoop() async {
        while !Task.isCancelled && !isStopped {
            try? await Task.sleep(for: config.pingInterval)
            if Task.isCancelled || isStopped { break }
            await sendPing()
        }
    }

    private func runIdleLoop() async {
        while !Task.isCancelled && !isStopped {
            let now = ContinuousClock.now
            let isActive = lastNonIdleActivityAt.duration(to: now) < .seconds(2)
            let interval = isActive ? config.activeIdleInterval : config.quietIdleInterval
            let elapsedSinceTx = lastTrackedSendAt.duration(to: now)

            if elapsedSinceTx >= interval {
                let idle = Self.makeControlPacket(
                    type: RSBA1Constants.pktTypeData,
                    seq: 0,
                    sentID: localSID,
                    rcvdID: remoteSID
                )
                try? await sendTracked(idle)
                try? await Task.sleep(for: interval)
            } else {
                let remaining = interval - elapsedSinceTx
                try? await Task.sleep(for: remaining)
            }
        }
    }

    private func runRetransmitLoop() async {
        while !Task.isCancelled && !isStopped {
            try? await Task.sleep(for: config.retransmitTickInterval)
            if Task.isCancelled || isStopped { break }
            await pollRetransmitTick()
        }
    }

    private func sendPing() async {
        let now = ContinuousClock.now
        let uptimeMs = UInt32(truncatingIfNeeded: max(0, Self.milliseconds(from: streamOrigin.duration(to: now))))
        var packet = Data(count: RSBA1Constants.pingSize)
        packet.writeU32LE(UInt32(RSBA1Constants.pingSize), at: 0)
        packet.writeU16LE(RSBA1Constants.pktTypePing, at: 4)
        packet.writeU16LE(pingSendSeq, at: 6)
        packet.writeU32BE(localSID, at: 8)
        packet.writeU32BE(remoteSID, at: 12)
        packet.writeU8(0x00, at: 16)
        packet.writeU32LE(uptimeMs, at: 17)
        lastPingSentAt = now
        try? await socket.send(packet)
    }

    private func pollRetransmitTick() async {
        let now = ContinuousClock.now
        let currentRTT: Duration = rttSeconds > 0
            ? .milliseconds(Int64((rttSeconds * 1000.0).rounded()))
            : .zero
        let (ready, missingToRequest) = rxTracker.pollRetransmit(now: now, rtt: currentRTT)
        yieldNonIdlePayloads(ready)

        guard !missingToRequest.isEmpty else { return }

        if missingToRequest.count == 1 {
            let request = Self.makeControlPacket(
                type: RSBA1Constants.pktTypeRetransmit,
                seq: missingToRequest[0],
                sentID: localSID,
                rcvdID: remoteSID
            )
            try? await socket.send(request)
        } else {
            // Multi-packet retransmit request: 16-byte header + 4 bytes [seqLE, seqLE] per missing seq (>= 24 bytes).
            let totalSize = RSBA1Constants.controlSize + (4 * missingToRequest.count)
            var request = Data(count: totalSize)
            request.writeU32LE(UInt32(totalSize), at: 0)
            request.writeU16LE(RSBA1Constants.pktTypeRetransmit, at: 4)
            request.writeU16LE(0, at: 6)
            request.writeU32BE(localSID, at: 8)
            request.writeU32BE(remoteSID, at: 12)
            var offset = RSBA1Constants.controlSize
            for seq in missingToRequest {
                request.writeU16LE(seq, at: offset)
                request.writeU16LE(seq, at: offset + 2)
                offset += 4
            }
            try? await socket.send(request)
        }
    }

    // MARK: - Inbound Handling

    private func handleIncoming(_ pkt: Data) async {
        guard pkt.count >= RSBA1Constants.controlSize else { return }

        let now = ContinuousClock.now
        let pktType = pkt.readU16LE(at: 4)
        let pktSeq = pkt.readU16LE(at: 6)

        if let waiter = handshakeWaiter, waiter.expectedType == pktType {
            lastReceivedAt = now
            handshakeWaiter = nil
            handshakeTask?.cancel()
            handshakeTask = nil
            waiter.continuation.resume(returning: pkt)
            return
        }

        // Defense-in-depth: once a remoteSID is negotiated, ignore packets from mismatched senders.
        // Control-stream TokenResponse (0x40) and ConnInfoNotice (0x90) are exempt because the radio
        // can legitimately supply updated session IDs during reclaim or token renewal.
        let pktSenderID = pkt.readU32BE(at: 8)
        let isControlSessionUpdate = config.kind == .control
            && pktType == RSBA1Constants.pktTypeData
            && (pkt.count == RSBA1Constants.tokenSize || pkt.count == RSBA1Constants.connInfoSize)
        if remoteSID != 0 && pktSenderID != remoteSID && !isControlSessionUpdate {
            return
        }

        lastReceivedAt = now

        switch pktType {
        case RSBA1Constants.pktTypePing:
            await handlePingPacket(pkt, seq: pktSeq, now: now)

        case RSBA1Constants.pktTypeRetransmit:
            await handleRetransmitRequest(pkt, seq: pktSeq, now: now)

        case RSBA1Constants.pktTypeDisconnect:
            eventContinuation.yield(.remoteDisconnected)

        case RSBA1Constants.pktTypeData:
            let isIdle = (pkt.count == RSBA1Constants.controlSize)
            if isIdle && !config.includesIdleInRxSequence {
                return
            }
            if !isIdle {
                lastNonIdleActivityAt = now
            }
            let ready = rxTracker.ingest(sequence: pktSeq, data: pkt, now: now)
            yieldNonIdlePayloads(ready)

        default:
            break
        }
    }

    private func handlePingPacket(_ pkt: Data, seq: UInt16, now: ContinuousClock.Instant) async {
        guard pkt.count == RSBA1Constants.pingSize else { return }
        let outerLen = pkt.readU32LE(at: 0)
        guard outerLen == UInt32(RSBA1Constants.pingSize) || outerLen == 0 else { return }

        let replyFlag = pkt.readU8(at: 16)
        if replyFlag == 0x00 {
            var reply = Data(count: RSBA1Constants.pingSize)
            reply.writeU32LE(UInt32(RSBA1Constants.pingSize), at: 0)
            reply.writeU16LE(RSBA1Constants.pktTypePing, at: 4)
            reply.writeU16LE(seq, at: 6)
            reply.writeU32BE(localSID, at: 8)
            reply.writeU32BE(remoteSID, at: 12)
            reply.writeU8(0x01, at: 16)
            reply.writeBytes(pkt[(pkt.startIndex + 17)..<(pkt.startIndex + 21)], at: 17)
            try? await socket.send(reply)
        } else if replyFlag == 0x01, seq == pingSendSeq {
            if let sentAt = lastPingSentAt {
                let rtt = sentAt.duration(to: now)
                let (seconds, attoseconds) = rtt.components
                rttSeconds = max(0, Double(seconds) + Double(attoseconds) / 1e18)
                let ms = max(0, Int((rttSeconds * 1000.0).rounded()))
                eventContinuation.yield(.rttUpdated(milliseconds: ms))
            }
            pingSendSeq &+= 1
        }
    }

    private func handleRetransmitRequest(_ pkt: Data, seq: UInt16, now: ContinuousClock.Instant) async {
        let requestedSeqs = RSBA1Packet.parseRetransmitRequests(pkt)
        for requestedSeq in requestedSeqs {
            if let storedPacket = txHistory.packet(for: requestedSeq, now: now) {
                try? await socket.send(storedPacket)
            } else {
                // CRITICAL: Always answer missing TX history with an untracked 16-byte idle packet
                // so the radio's RX sequence buffer never stalls waiting on an expired seq.
                let fallbackIdle = Self.makeControlPacket(
                    type: RSBA1Constants.pktTypeData,
                    seq: requestedSeq,
                    sentID: localSID,
                    rcvdID: remoteSID
                )
                try? await socket.send(fallbackIdle)
            }
        }
    }

    private func yieldNonIdlePayloads(_ packets: [Data]) {
        for packet in packets where packet.count > RSBA1Constants.controlSize {
            eventContinuation.yield(.payload(packet))
        }
    }

    private func handleSocketEOF() {
        cancelBackgroundTasks()
        failHandshake(with: RadioClientError.disconnected("\(config.kind.rawValue) socket closed"))
        finishEvents()
    }

    private func cancelBackgroundTasks() {
        handshakeTask?.cancel()
        handshakeTask = nil
        pingTask?.cancel()
        pingTask = nil
        idleTask?.cancel()
        idleTask = nil
        retransmitTask?.cancel()
        retransmitTask = nil
        receiveTask?.cancel()
        receiveTask = nil
    }

    private func finishEvents() {
        guard !eventsFinished else { return }
        eventsFinished = true
        eventContinuation.yield(.socketClosed)
        eventContinuation.finish()
    }

    private static func makeControlPacket(
        type: UInt16,
        seq: UInt16,
        sentID: UInt32,
        rcvdID: UInt32
    ) -> Data {
        var data = Data(count: RSBA1Constants.controlSize)
        data.writeU32LE(UInt32(RSBA1Constants.controlSize), at: 0)
        data.writeU16LE(type, at: 4)
        data.writeU16LE(seq, at: 6)
        data.writeU32BE(sentID, at: 8)
        data.writeU32BE(rcvdID, at: 12)
        return data
    }

    private static func milliseconds(from duration: Duration) -> Int64 {
        let (seconds, attoseconds) = duration.components
        return seconds * 1_000 + attoseconds / 1_000_000_000_000_000
    }
}
