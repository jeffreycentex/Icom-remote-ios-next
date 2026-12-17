// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import IcomProtocol

@Suite("UDPStreamTests")
struct UDPStreamTests {
    // MARK: - Helpers

    private func makeControlPacket(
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

    private func makePayloadPacket(
        seq: UInt16,
        sentID: UInt32,
        rcvdID: UInt32,
        tag: UInt8
    ) -> Data {
        var data = Data(count: RSBA1Constants.civHeaderSize + 1)
        data.writeU32LE(UInt32(data.count), at: 0)
        data.writeU16LE(RSBA1Constants.pktTypeData, at: 4)
        data.writeU16LE(seq, at: 6)
        data.writeU32BE(sentID, at: 8)
        data.writeU32BE(rcvdID, at: 12)
        data.writeU8(tag, at: RSBA1Constants.civHeaderSize)
        return data
    }

    private func makePingPacket(
        outerLen: UInt32 = UInt32(RSBA1Constants.pingSize),
        seq: UInt16,
        sentID: UInt32,
        rcvdID: UInt32,
        reply: UInt8,
        uptimeBytes: [UInt8] = [0x11, 0x22, 0x33, 0x44]
    ) -> Data {
        var data = Data(count: RSBA1Constants.pingSize)
        data.writeU32LE(outerLen, at: 0)
        data.writeU16LE(RSBA1Constants.pktTypePing, at: 4)
        data.writeU16LE(seq, at: 6)
        data.writeU32BE(sentID, at: 8)
        data.writeU32BE(rcvdID, at: 12)
        data.writeU8(reply, at: 16)
        data.writeBytes(uptimeBytes, at: 17)
        return data
    }

    private func fastConfig(
        kind: UDPStreamKind,
        sendsPeriodicIdle: Bool? = nil,
        includesIdleInRxSequence: Bool? = nil,
        pingInterval: Duration = .seconds(10),
        activeIdleInterval: Duration = .milliseconds(40),
        quietIdleInterval: Duration = .milliseconds(40),
        retransmitTickInterval: Duration = .milliseconds(30),
        handshakeRetryInterval: Duration = .milliseconds(25),
        maxHandshakeAttempts: Int = 4
    ) -> UDPStreamConfig {
        let base = UDPStreamConfig.standard(for: kind)
        return UDPStreamConfig(
            kind: kind,
            sendsPeriodicIdle: sendsPeriodicIdle ?? base.sendsPeriodicIdle,
            includesIdleInRxSequence: includesIdleInRxSequence ?? base.includesIdleInRxSequence,
            pingInterval: pingInterval,
            activeIdleInterval: activeIdleInterval,
            quietIdleInterval: quietIdleInterval,
            retransmitTickInterval: retransmitTickInterval,
            handshakeRetryInterval: handshakeRetryInterval,
            maxHandshakeAttempts: maxHandshakeAttempts
        )
    }

    private func installHandshakeResponder(
        on socket: MockDatagramSocket,
        radioSID: UInt32 = 0xAABB_CCDD,
        dropFirstAreYouThereCount: Int = 0
    ) async {
        actor Counter {
            var count = 0
            func next() -> Int {
                count += 1
                return count
            }
        }
        let counter = Counter()
        await socket.setOnSend { pkt in
            guard pkt.count >= RSBA1Constants.controlSize else { return }
            let type = pkt.readU16LE(at: 4)
            let clientSID = pkt.readU32BE(at: 8)
            if type == RSBA1Constants.pktTypeAreYouThere {
                let n = await counter.next()
                if n > dropFirstAreYouThereCount {
                    var reply = Data(count: RSBA1Constants.controlSize)
                    reply.writeU32LE(UInt32(RSBA1Constants.controlSize), at: 0)
                    reply.writeU16LE(RSBA1Constants.pktTypeIAmHere, at: 4)
                    reply.writeU16LE(0, at: 6)
                    reply.writeU32BE(radioSID, at: 8)
                    reply.writeU32BE(clientSID, at: 12)
                    await socket.injectIncoming(reply)
                }
            } else if type == RSBA1Constants.pktTypeAreYouReady {
                var reply = Data(count: RSBA1Constants.controlSize)
                reply.writeU32LE(UInt32(RSBA1Constants.controlSize), at: 0)
                reply.writeU16LE(RSBA1Constants.pktTypeAreYouReady, at: 4)
                reply.writeU16LE(1, at: 6)
                reply.writeU32BE(radioSID, at: 8)
                reply.writeU32BE(clientSID, at: 12)
                await socket.injectIncoming(reply)
            }
        }
    }

    private func capturePostHandshakeSends(on socket: MockDatagramSocket) async -> AsyncStream<Data> {
        await socket.clearSent()
        let stream = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        await socket.setOnSend { pkt in
            stream.continuation.yield(pkt)
        }
        return stream.stream
    }

    private func nextSentPacket(from iterator: inout AsyncStream<Data>.AsyncIterator) async throws -> Data {
        try #require(await iterator.next())
    }

    // MARK: - Primitives & Buffers

    @Test("makeLocalSID deterministically encodes low 16 bits of IPv4 and local port")
    func testMakeLocalSID() {
        let sid = RSBA1Constants.makeLocalSID(ipv4: 0xC0A8_0164, port: 0xD2F1)
        #expect(sid == 0x0164_D2F1)

        let sid2 = RSBA1Constants.makeLocalSID(ipv4: 0x0A00_0005, port: 50002)
        #expect(sid2 == ((0x0005 << 16) | 50002))
    }

    @Test("TxHistoryBuffer enforces maxEntries, maxAge TTL, and clear")
    func testTxHistoryBuffer() {
        var buffer = TxHistoryBuffer(maxEntries: 3, maxAge: .seconds(10))
        let t0 = ContinuousClock.now

        buffer.record(sequence: 1, packet: Data([1]), now: t0)
        buffer.record(sequence: 2, packet: Data([2]), now: t0.advanced(by: .seconds(1)))
        buffer.record(sequence: 3, packet: Data([3]), now: t0.advanced(by: .seconds(2)))
        buffer.record(sequence: 4, packet: Data([4]), now: t0.advanced(by: .seconds(3)))

        // Sequence 1 evicted due to maxEntries = 3.
        #expect(buffer.packet(for: 1, now: t0.advanced(by: .seconds(3))) == nil)
        #expect(buffer.packet(for: 2, now: t0.advanced(by: .seconds(3))) == Data([2]))
        #expect(buffer.packet(for: 3, now: t0.advanced(by: .seconds(3))) == Data([3]))
        #expect(buffer.packet(for: 4, now: t0.advanced(by: .seconds(3))) == Data([4]))

        // Sequence 2 expires after > 10s (at t0 + 11.5s, age is 10.5s > 10s), while 3 & 4 remain.
        let tExpire = t0.advanced(by: .seconds(11) + .milliseconds(500))
        #expect(buffer.packet(for: 2, now: tExpire) == nil)
        #expect(buffer.packet(for: 3, now: tExpire) == Data([3]))
        #expect(buffer.packet(for: 4, now: tExpire) == Data([4]))

        buffer.clear()
        #expect(buffer.packet(for: 3, now: tExpire) == nil)
        #expect(buffer.packet(for: 4, now: tExpire) == nil)
    }

    @Test("RxSequenceTracker reorders out-of-order packets, handles rollover to 0, and ignores duplicates")
    func testRxSequenceTrackerReorderAndRollover() {
        var tracker = RxSequenceTracker(holdDuration: .milliseconds(100), maxMissingJump: 50, maxRetries: 4)
        let t0 = ContinuousClock.now

        #expect(tracker.ingest(sequence: 0xFFFE, data: Data([0xFE]), now: t0) == [Data([0xFE])])
        // Duplicate old packet is ignored without resetting.
        #expect(tracker.ingest(sequence: 0xFFFD, data: Data([0xFD]), now: t0).isEmpty)

        // Skip 0xFFFF and 0x0000; 0x0001 is held.
        #expect(tracker.ingest(sequence: 0x0001, data: Data([0x01]), now: t0).isEmpty)
        // Duplicate already-buffered 0x0001 is ignored.
        #expect(tracker.ingest(sequence: 0x0001, data: Data([0x01]), now: t0).isEmpty)

        // Poll requests both 0xFFFF and 0x0000 (allowing 0!).
        let poll1 = tracker.pollRetransmit(now: t0.advanced(by: .milliseconds(100)), rtt: .milliseconds(10))
        #expect(poll1.ready.isEmpty)
        #expect(poll1.missingToRequest == [0xFFFF, 0x0000])

        // 0xFFFF arrives -> immediately deliverable, 0x0001 still waiting for 0x0000.
        #expect(tracker.ingest(sequence: 0xFFFF, data: Data([0xFF]), now: t0.advanced(by: .milliseconds(120))) == [Data([0xFF])])

        // 0x0000 arrives -> unblocks 0x0000 and buffered 0x0001 in order!
        #expect(tracker.ingest(sequence: 0x0000, data: Data([0x00]), now: t0.advanced(by: .milliseconds(130))) == [Data([0x00]), Data([0x01])])

        let poll2 = tracker.pollRetransmit(now: t0.advanced(by: .milliseconds(200)), rtt: .milliseconds(10))
        #expect(poll2.ready.isEmpty)
        #expect(poll2.missingToRequest.isEmpty)
    }

    @Test("RxSequenceTracker expires missing gap after maxRetries and drains contiguous buffered packets")
    func testRxSequenceTrackerGapExpiry() {
        var tracker = RxSequenceTracker(holdDuration: .milliseconds(100), maxMissingJump: 50, maxRetries: 4)
        let t0 = ContinuousClock.now

        #expect(tracker.ingest(sequence: 10, data: Data([10]), now: t0) == [Data([10])])
        // Seq 11 lost; 12 and 13 buffered.
        #expect(tracker.ingest(sequence: 12, data: Data([12]), now: t0).isEmpty)
        #expect(tracker.ingest(sequence: 13, data: Data([13]), now: t0).isEmpty)

        for tick in 1...4 {
            let poll = tracker.pollRetransmit(
                now: t0.advanced(by: .milliseconds(100 * tick)),
                rtt: .milliseconds(10)
            )
            #expect(poll.ready.isEmpty)
            #expect(poll.missingToRequest == [11])
        }

        // 5th tick after 4 retries and hold deadline expires gap 11 and drains 12, 13.
        let expired = tracker.pollRetransmit(
            now: t0.advanced(by: .milliseconds(500)),
            rtt: .milliseconds(10)
        )
        #expect(expired.missingToRequest.isEmpty)
        #expect(expired.ready == [Data([12]), Data([13])])
    }

    @Test("RxSequenceTracker resyncs on >50 forward/backward jumps and >=20 small backwards packets")
    func testRxSequenceTrackerResyncs() {
        var tracker = RxSequenceTracker()
        let t0 = ContinuousClock.now

        #expect(tracker.ingest(sequence: 100, data: Data([100]), now: t0) == [Data([100])])
        // Forward jump of 51 (> 50) flushes and resyncs.
        #expect(tracker.ingest(sequence: 152, data: Data([152]), now: t0) == [Data([152])])

        // Large backward jump (< -50, e.g. sender stream restart back to 1) resyncs immediately!
        #expect(tracker.ingest(sequence: 1, data: Data([1]), now: t0) == [Data([1])])
        #expect(tracker.ingest(sequence: 50, data: Data([50]), now: t0).isEmpty)
        let poll = tracker.pollRetransmit(now: t0.advanced(by: .milliseconds(500)), rtt: .milliseconds(10))
        _ = poll
        tracker.reset()

        #expect(tracker.ingest(sequence: 60, data: Data([60]), now: t0) == [Data([60])])
        // Small backwards packets (-20 ... -2 within [-50, -1]): 19 ignored, 20th triggers resync.
        for i in 0..<19 {
            let seq = UInt16(35 + i)
            #expect(tracker.ingest(sequence: seq, data: Data([UInt8(seq)]), now: t0).isEmpty)
        }
        #expect(tracker.ingest(sequence: 54, data: Data([54]), now: t0) == [Data([54])])
        #expect(tracker.ingest(sequence: 55, data: Data([55]), now: t0) == [Data([55])])
    }

    // MARK: - UDPStreamActor Handshake & Ping

    @Test("UDPStreamActor completes 0x03 -> 0x04 -> 0x06 handshake with lost-packet retry")
    func testHandshakeWithRetry() async throws {
        let socket = MockDatagramSocket(localIPv4: 0xC0A8_0164, initialPort: 50055)
        await installHandshakeResponder(on: socket, radioSID: 0xDEADBEEF, dropFirstAreYouThereCount: 1)

        let stream = UDPStreamActor(config: fastConfig(kind: .civ), socket: socket)
        try await stream.start(host: "192.168.1.10", remotePort: 50002)

        let localSID = await stream.localSID
        let remoteSID = await stream.remoteSID
        #expect(localSID == RSBA1Constants.makeLocalSID(ipv4: 0xC0A8_0164, port: 50055))
        #expect(remoteSID == 0xDEADBEEF)

        let sent = await socket.sentDatagrams
        let areYouTheres = sent.filter { $0.readU16LE(at: 4) == RSBA1Constants.pktTypeAreYouThere }
        let areYouReadys = sent.filter { $0.readU16LE(at: 4) == RSBA1Constants.pktTypeAreYouReady }
        #expect(areYouTheres.count == 2)
        #expect(areYouReadys.count == 1)
        #expect(areYouReadys[0].readU16LE(at: 6) == 1)
        #expect(areYouReadys[0].readU32BE(at: 12) == 0xDEADBEEF)

        await stream.stop(sendDisconnect: true)
        let afterStopSent = await socket.sentDatagrams
        let disconnects = afterStopSent.filter { $0.readU16LE(at: 4) == RSBA1Constants.pktTypeDisconnect }
        #expect(disconnects.count == 1)
    }

    @Test("UDPStreamActor throws handshakeTimeout when radio does not answer Are You There")
    func testHandshakeTimeout() async {
        let socket = MockDatagramSocket()
        let config = fastConfig(kind: .control, handshakeRetryInterval: .milliseconds(15), maxHandshakeAttempts: 3)
        let stream = UDPStreamActor(config: config, socket: socket)

        do {
            try await stream.start(host: "192.168.1.10", remotePort: 50001)
            Issue.record("Expected handshakeTimeout error")
        } catch let error as RadioClientError {
            #expect(error == .handshakeTimeout("control stream did not answer Are You There"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        let sent = await socket.sentDatagrams
        #expect(sent.count == 3)
    }

    @Test("UDPStreamActor echoes radio ping (including len == 0 quirk) and emits rttUpdated on ping reply")
    func testPingEchoAndRTT() async throws {
        let socket = MockDatagramSocket(localIPv4: 0xC0A8_0164, initialPort: 50056)
        await installHandshakeResponder(on: socket, radioSID: 0x1122_3344)

        let stream = UDPStreamActor(
            config: fastConfig(kind: .civ, sendsPeriodicIdle: false, pingInterval: .milliseconds(40)),
            socket: socket
        )
        try await stream.start(host: "192.168.1.10", remotePort: 50002)

        let sentStream = await capturePostHandshakeSends(on: socket)
        var sentIter = sentStream.makeAsyncIterator()

        let localSID = await stream.localSID
        let remoteSID = await stream.remoteSID

        // 1. Radio sends ping with outer len == 0 quirk (21 bytes total).
        let radioPing = makePingPacket(
            outerLen: 0,
            seq: 0x002A,
            sentID: remoteSID,
            rcvdID: localSID,
            reply: 0x00,
            uptimeBytes: [0xDE, 0xAD, 0xBE, 0xEF]
        )
        await socket.injectIncoming(radioPing)

        var echo: Data?
        var outboundPing: Data?
        for _ in 0..<8 {
            let pkt = try await nextSentPacket(from: &sentIter)
            guard pkt.count == RSBA1Constants.pingSize && pkt.readU16LE(at: 4) == RSBA1Constants.pktTypePing else {
                continue
            }
            if pkt.readU8(at: 16) == 0x01 && echo == nil {
                echo = pkt
            } else if pkt.readU8(at: 16) == 0x00 && outboundPing == nil {
                outboundPing = pkt
            }
            if echo != nil && outboundPing != nil {
                break
            }
        }

        let pingEcho = try #require(echo)
        #expect(pingEcho.readU32LE(at: 0) == UInt32(RSBA1Constants.pingSize))
        #expect(pingEcho.readU16LE(at: 6) == 0x002A)
        #expect(Array(pingEcho[17..<21]) == [0xDE, 0xAD, 0xBE, 0xEF])

        let sentPing = try #require(outboundPing)
        let pingReply = makePingPacket(
            outerLen: UInt32(RSBA1Constants.pingSize),
            seq: sentPing.readU16LE(at: 6),
            sentID: remoteSID,
            rcvdID: localSID,
            reply: 0x01,
            uptimeBytes: Array(sentPing[17..<21])
        )
        await socket.injectIncoming(pingReply)

        var gotRTT = false
        for await event in stream.events {
            if case .rttUpdated(let ms) = event {
                #expect(ms >= 0)
                gotRTT = true
                break
            }
        }
        #expect(gotRTT)
        await stream.stop(sendDisconnect: false)
    }

    // MARK: - Retransmit Serving & Idle Fallback

    @Test("sendTracked serves cached retransmit and falls back to untracked 0x10 idle when missing")
    func testOutboundRetransmitServingAndIdleFallback() async throws {
        let socket = MockDatagramSocket(localIPv4: 0xC0A8_0164, initialPort: 50057)
        await installHandshakeResponder(on: socket, radioSID: 0x2233_4455)

        let stream = UDPStreamActor(
            config: fastConfig(kind: .civ, sendsPeriodicIdle: false),
            socket: socket
        )
        try await stream.start(host: "192.168.1.10", remotePort: 50002)

        let sentStream = await capturePostHandshakeSends(on: socket)
        var sentIter = sentStream.makeAsyncIterator()

        let localSID = await stream.localSID
        let remoteSID = await stream.remoteSID

        // Send two tracked packets (seq 1 and seq 2).
        let pkt1 = makePayloadPacket(seq: 0, sentID: 0, rcvdID: 0, tag: 0xAA)
        let pkt2 = makePayloadPacket(seq: 0, sentID: 0, rcvdID: 0, tag: 0xBB)
        try await stream.sendTracked(pkt1)
        try await stream.sendTracked(pkt2)

        let sent1 = try await nextSentPacket(from: &sentIter)
        let sent2 = try await nextSentPacket(from: &sentIter)
        #expect(sent1.readU16LE(at: 6) == 1)
        #expect(sent2.readU16LE(at: 6) == 2)

        // 1. Radio sends single 0x10 retransmit request for seq 1 (cached) and seq 99 (missing).
        let singleCachedReq = makeControlPacket(type: RSBA1Constants.pktTypeRetransmit, seq: 1, sentID: remoteSID, rcvdID: localSID)
        await socket.injectIncoming(singleCachedReq)
        let resent1 = try await nextSentPacket(from: &sentIter)
        #expect(resent1.count == pkt1.count)
        #expect(resent1.readU16LE(at: 6) == 1)
        #expect(resent1[RSBA1Constants.civHeaderSize] == 0xAA)

        let singleMissingReq = makeControlPacket(type: RSBA1Constants.pktTypeRetransmit, seq: 99, sentID: remoteSID, rcvdID: localSID)
        await socket.injectIncoming(singleMissingReq)
        let fallback99 = try await nextSentPacket(from: &sentIter)
        #expect(fallback99.count == RSBA1Constants.controlSize)
        #expect(fallback99.readU32LE(at: 0) == UInt32(RSBA1Constants.controlSize))
        #expect(fallback99.readU16LE(at: 4) == RSBA1Constants.pktTypeData)
        #expect(fallback99.readU16LE(at: 6) == 99)
        #expect(fallback99.readU32BE(at: 8) == localSID)
        #expect(fallback99.readU32BE(at: 12) == remoteSID)

        // 2. Radio sends range 0x18 (24B) retransmit request covering (2, 2) and (3, 3) -> seq 2 cached, seq 3 missing idle fallback.
        var range24 = Data(count: RSBA1Constants.retransmitRangeSize)
        range24.writeU32LE(UInt32(RSBA1Constants.retransmitRangeSize), at: 0)
        range24.writeU16LE(RSBA1Constants.pktTypeRetransmit, at: 4)
        range24.writeU16LE(0, at: 6)
        range24.writeU32BE(remoteSID, at: 8)
        range24.writeU32BE(localSID, at: 12)
        range24.writeU16LE(2, at: 16)
        range24.writeU16LE(2, at: 18)
        range24.writeU16LE(3, at: 20)
        range24.writeU16LE(3, at: 22)
        await socket.injectIncoming(range24)

        let respA = try await nextSentPacket(from: &sentIter)
        let respB = try await nextSentPacket(from: &sentIter)
        #expect(respA.count == pkt2.count)
        #expect(respA.readU16LE(at: 6) == 2)
        #expect(respA[RSBA1Constants.civHeaderSize] == 0xBB)

        #expect(respB.count == RSBA1Constants.controlSize)
        #expect(respB.readU16LE(at: 4) == RSBA1Constants.pktTypeData)
        #expect(respB.readU16LE(at: 6) == 3)

        await stream.stop(sendDisconnect: false)
    }

    // MARK: - Inbound Reorder, Retransmit Wire Sizes & Idle Rules

    @Test("Inbound reorder emits 0x10 for 1 missing seq and 0x18+ (never 20B) for >=2 missing seqs, and handles idle pkt0")
    func testInboundRetransmitWireFormatAndIdleOnCIV() async throws {
        let socket = MockDatagramSocket(localIPv4: 0xC0A8_0164, initialPort: 50058)
        await installHandshakeResponder(on: socket, radioSID: 0x3344_5566)

        let stream = UDPStreamActor(
            config: fastConfig(kind: .civ, sendsPeriodicIdle: false, retransmitTickInterval: .milliseconds(25)),
            socket: socket
        )
        try await stream.start(host: "192.168.1.10", remotePort: 50002)

        let sentStream = await capturePostHandshakeSends(on: socket)
        var sentIter = sentStream.makeAsyncIterator()

        let localSID = await stream.localSID
        let remoteSID = await stream.remoteSID

        // Deliver seq 1, then seq 3 (1 missing: seq 2 -> 16-byte 0x10 retransmit request).
        await socket.injectIncoming(makePayloadPacket(seq: 1, sentID: remoteSID, rcvdID: localSID, tag: 0x01))
        await socket.injectIncoming(makePayloadPacket(seq: 3, sentID: remoteSID, rcvdID: localSID, tag: 0x03))

        let reqSingle = try await nextSentPacket(from: &sentIter)
        #expect(reqSingle.count == 16)
        #expect(reqSingle.readU32LE(at: 0) == 16)
        #expect(reqSingle.readU16LE(at: 4) == RSBA1Constants.pktTypeRetransmit)
        #expect(reqSingle.readU16LE(at: 6) == 2)

        // Fill seq 2 with a 16-byte idle pkt0 -> advances sequence and unblocks seq 3 WITHOUT yielding idle!
        await socket.injectIncoming(makeControlPacket(type: RSBA1Constants.pktTypeData, seq: 2, sentID: remoteSID, rcvdID: localSID))

        // Wait until seq 3 has been delivered so seq 4 and seq 5 gap starts cleanly from expectedSeq == 4.
        var tags: [UInt8] = []
        for await event in stream.events {
            if case .payload(let data) = event {
                tags.append(data[RSBA1Constants.civHeaderSize])
                if tags.count == 2 { break }
            }
        }
        #expect(tags == [0x01, 0x03])

        // Now skip seq 4 and seq 5 by delivering seq 6 -> multi request MUST be 24 bytes (0x18), NEVER 20 bytes!
        await socket.injectIncoming(makePayloadPacket(seq: 6, sentID: remoteSID, rcvdID: localSID, tag: 0x06))

        var reqMulti: Data?
        for _ in 0..<6 {
            let pkt = try await nextSentPacket(from: &sentIter)
            if pkt.readU16LE(at: 4) == RSBA1Constants.pktTypeRetransmit && pkt.count >= RSBA1Constants.retransmitRangeSize {
                reqMulti = pkt
                break
            }
        }
        let multi = try #require(reqMulti)
        #expect(multi.count == 24)
        #expect(multi.readU32LE(at: 0) == 24)
        #expect(multi.readU16LE(at: 6) == 0)
        #expect(multi.readU16LE(at: 16) == 4)
        #expect(multi.readU16LE(at: 18) == 4)
        #expect(multi.readU16LE(at: 20) == 5)
        #expect(multi.readU16LE(at: 22) == 5)

        // Deliver seq 4 and seq 5; verify emitted payloads are strictly [0x04, 0x05, 0x06].
        await socket.injectIncoming(makePayloadPacket(seq: 4, sentID: remoteSID, rcvdID: localSID, tag: 0x04))
        await socket.injectIncoming(makePayloadPacket(seq: 5, sentID: remoteSID, rcvdID: localSID, tag: 0x05))

        for await event in stream.events {
            if case .payload(let data) = event {
                tags.append(data[RSBA1Constants.civHeaderSize])
                if tags.count == 5 { break }
            }
        }
        #expect(tags == [0x01, 0x03, 0x04, 0x05, 0x06])

        await stream.stop(sendDisconnect: false)
    }

    @Test("Standard .civ sends periodic idle while .audio disables periodic idle and emits remoteDisconnected")
    func testCivVsAudioPeriodicIdleAndDisconnect() async throws {
        // 1. .civ sends periodic tracked idle packets.
        let civSocket = MockDatagramSocket(localIPv4: 0xC0A8_0164, initialPort: 50059)
        await installHandshakeResponder(on: civSocket, radioSID: 0x4455_6677)
        let civStream = UDPStreamActor(
            config: fastConfig(kind: .civ, activeIdleInterval: .milliseconds(25), quietIdleInterval: .milliseconds(25)),
            socket: civSocket
        )
        try await civStream.start(host: "192.168.1.10", remotePort: 50002)
        let civSent = await capturePostHandshakeSends(on: civSocket)
        var civIter = civSent.makeAsyncIterator()

        let idlePkt = try await nextSentPacket(from: &civIter)
        #expect(idlePkt.count == RSBA1Constants.controlSize)
        #expect(idlePkt.readU16LE(at: 4) == RSBA1Constants.pktTypeData)
        #expect(idlePkt.readU16LE(at: 6) == 1)
        await civStream.stop(sendDisconnect: false)

        // 2. .audio disables periodic idle.
        let audioConfig = UDPStreamConfig.standard(for: .audio)
        #expect(audioConfig.sendsPeriodicIdle == false)
        #expect(audioConfig.includesIdleInRxSequence == false)

        let audioSocket = MockDatagramSocket(localIPv4: 0xC0A8_0164, initialPort: 50060)
        await installHandshakeResponder(on: audioSocket, radioSID: 0x5566_7788)
        let audioStream = UDPStreamActor(
            config: fastConfig(kind: .audio, activeIdleInterval: .milliseconds(20), quietIdleInterval: .milliseconds(20)),
            socket: audioSocket
        )
        try await audioStream.start(host: "192.168.1.10", remotePort: 50003)
        await audioSocket.clearSent()

        try await Task.sleep(for: .milliseconds(90))
        let sentOnAudio = await audioSocket.sentDatagrams
        #expect(sentOnAudio.isEmpty)

        // Verify remote disconnect event propagation.
        let localSID = await audioStream.localSID
        let remoteSID = await audioStream.remoteSID
        await audioSocket.injectIncoming(makeControlPacket(type: RSBA1Constants.pktTypeDisconnect, seq: 0, sentID: remoteSID, rcvdID: localSID))

        var sawDisconnect = false
        for await event in audioStream.events {
            if event == .remoteDisconnected {
                sawDisconnect = true
                break
            }
        }
        #expect(sawDisconnect)
        await audioStream.stop(sendDisconnect: false)
    }

    @Test("UDPStreamActor drops post-handshake packets with mismatched senderID")
    func testDropsMismatchedSenderID() async throws {
        let socket = MockDatagramSocket(localIPv4: 0xC0A8_0164, initialPort: 50061)
        let expectedRemoteSID: UInt32 = 0x6677_8899
        let spoofedRemoteSID: UInt32 = 0xDEAD_BEEF
        await installHandshakeResponder(on: socket, radioSID: expectedRemoteSID)

        let stream = UDPStreamActor(
            config: fastConfig(kind: .civ, sendsPeriodicIdle: false),
            socket: socket
        )
        try await stream.start(host: "192.168.1.10", remotePort: 50002)
        let localSID = await stream.localSID

        // Spoofed disconnect and spoofed data packet must both be ignored.
        await socket.injectIncoming(
            makeControlPacket(type: RSBA1Constants.pktTypeDisconnect, seq: 0, sentID: spoofedRemoteSID, rcvdID: localSID)
        )
        await socket.injectIncoming(
            makePayloadPacket(seq: 1, sentID: spoofedRemoteSID, rcvdID: localSID, tag: 0xEE)
        )
        // Legitimate packet from negotiated remoteSID must still be delivered.
        await socket.injectIncoming(
            makePayloadPacket(seq: 1, sentID: expectedRemoteSID, rcvdID: localSID, tag: 0x42)
        )

        var receivedTag: UInt8?
        var sawDisconnect = false
        for await event in stream.events {
            switch event {
            case .remoteDisconnected:
                sawDisconnect = true
            case .payload(let data):
                receivedTag = data[RSBA1Constants.civHeaderSize]
            case .rttUpdated, .socketClosed:
                break
            }
            if receivedTag != nil { break }
        }

        #expect(!sawDisconnect)
        #expect(receivedTag == 0x42)
        await stream.stop(sendDisconnect: false)
    }
}
