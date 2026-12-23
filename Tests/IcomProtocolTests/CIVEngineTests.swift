// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import IcomProtocol

@Suite("CI-V Codec, Engine, RestoreStore & Scaling")
struct CIVEngineTests {

    // MARK: - Defragmenter & Codec

    @Test("Defragmenter handles fragmented and concatenated CI-V frames")
    func defragmenterFragmentedAndConcatenated() {
        var defrag = CIVStreamDefragmenter(radioAddress: 0xB6)

        let ack = Data([0xFE, 0xFE, 0xE0, 0xB6, 0xFB, 0xFD])
        let freq = Data([0xFE, 0xFE, 0x00, 0xB6, 0x00, 0x00, 0x40, 0x07, 0x07, 0x00, 0xFD])
        let combined = ack + freq

        // Split right across the middle of the 0xFE 0xFE preamble of frame 2
        let part1 = Data(combined.prefix(7))
        let part2 = Data(combined.dropFirst(7).prefix(3))
        let part3 = Data(combined.dropFirst(10))

        let out1 = defrag.feed(part1)
        #expect(out1.count == 1)
        #expect(out1[0].isAck)
        #expect(out1[0].destination == 0xE0)
        #expect(out1[0].source == 0xB6)

        #expect(defrag.feed(part2).isEmpty)

        let out3 = defrag.feed(part3)
        #expect(out3.count == 1)
        #expect(out3[0].destination == 0x00)
        #expect(out3[0].command == 0x00)
        #expect(CIVCodec.decodeFrequencyHz(Data(out3[0].payload.dropFirst())) == 7_074_000)
    }

    @Test("Defragmenter resyncs immediately on nested FE FE before FD")
    func defragmenterNestedPreambleResync() {
        var defrag = CIVStreamDefragmenter(radioAddress: 0xB6)

        // Unterminated garbage/truncated frame followed immediately by a valid ACK
        let stream = Data([
            0xFE, 0xFE, 0xE0, 0xB6, 0x03, 0x12, 0x34,
            0xFE, 0xFE, 0xE0, 0xB6, 0xFB, 0xFD
        ])

        let frames = defrag.feed(stream)
        #expect(frames.count == 1)
        #expect(frames[0].isAck)
    }

    @Test("Defragmenter filters spectrum 0x27 frames > 255 bytes and wrong addresses")
    func defragmenterFiltering() {
        var defrag = CIVStreamDefragmenter(radioAddress: 0xB6)

        var spectrum = Data([0xFE, 0xFE, 0xE0, 0xB6, 0x27, 0x00, 0x01])
        spectrum.append(Data(repeating: 0x42, count: 300))
        spectrum.append(0xFD)

        let wrongSource = Data([0xFE, 0xFE, 0xE0, 0xA4, 0xFB, 0xFD])
        let wrongDest = Data([0xFE, 0xFE, 0xB6, 0xE0, 0xFB, 0xFD])
        let validAck = Data([0xFE, 0xFE, 0xE0, 0xB6, 0xFB, 0xFD])

        let frames = defrag.feed(spectrum + wrongSource + wrongDest + validAck)
        #expect(frames.count == 1)
        #expect(frames[0].isAck)
        #expect(frames[0].source == 0xB6)
    }

    @Test("BCD frequency and level round-trips and malformed input handling")
    func bcdRoundTripsAndValidation() {
        let frequencies: [UInt64] = [30_000, 7_074_000, 14_074_125, 144_390_000, 446_000_000]
        for hz in frequencies {
            let encoded = CIVCodec.encodeFrequencyHz(hz)
            #expect(encoded.count == 5)
            #expect(CIVCodec.decodeFrequencyHz(Data(encoded)) == hz)
        }

        // Malformed BCD nibbles or wrong length
        #expect(CIVCodec.decodeBCDByte(0xFF) == nil)
        #expect(CIVCodec.decodeBCDByte(0x1A) == nil)
        #expect(CIVCodec.decodeBCDByte(0xA1) == nil)
        #expect(CIVCodec.decodeFrequencyHz(Data([0x00, 0x00, 0x00, 0xFF, 0x00])) == nil)
        #expect(CIVCodec.decodeFrequencyHz(Data([0x00, 0x00, 0x00, 0x00])) == nil)

        for level in UInt8.min...UInt8.max {
            let encoded = CIVCodec.encodeLevel0To255(level)
            #expect(encoded.count == 2)
            #expect(CIVCodec.decodeLevel0To255(Data(encoded)) == level)
        }

        // > 255 and invalid BCD must return nil without trapping
        #expect(CIVCodec.decodeLevel0To255(Data([0x03, 0x00])) == nil)
        #expect(CIVCodec.decodeLevel0To255(Data([0x02, 0x56])) == nil)
        #expect(CIVCodec.decodeLevel0To255(Data([0xFF, 0x00])) == nil)
        #expect(CIVCodec.decodeLevel0To255(Data([0x01])) == nil)
    }

    // MARK: - CIVCommandEngine

    @Test("Engine returns immediate matching reply")
    func engineImmediateReply() async throws {
        let engine = CIVCommandEngine(
            retryInterval: .milliseconds(200),
            maxAttempts: 3,
            minimumPace: .milliseconds(0)
        )

        let replyFrame = CIVFrame(
            destination: 0xE0,
            source: 0xB6,
            payload: Data([0x03, 0x00, 0x40, 0x07, 0x07, 0x00])
        )
        let unrelatedFrame = CIVFrame(
            destination: 0xE0,
            source: 0xB6,
            payload: Data([0x15, 0x02, 0x00, 0x50])
        )

        let reply = try await engine.execute(
            command: [0x03],
            radioAddress: 0xB6,
            send: { data in
                #expect(data == CIVCodec.encode(command: [0x03], radioAddress: 0xB6))
                Task {
                    await engine.ingest(unrelatedFrame)
                    await engine.ingest(replyFrame)
                }
            },
            matchReply: { $0.command == 0x03 }
        )

        #expect(reply == replyFrame)
        #expect(await engine.hasPendingTransaction == false)
    }

    @Test("Engine captures matching reply that arrives before send returns")
    func engineCapturesReplyDuringSend() async throws {
        let engine = CIVCommandEngine(
            retryInterval: .milliseconds(100),
            maxAttempts: 1,
            minimumPace: .milliseconds(0)
        )

        let replyFrame = CIVFrame(
            destination: 0xE0,
            source: 0xB6,
            payload: Data([0x03, 0x00, 0x40, 0x07, 0x07, 0x00])
        )

        let reply = try await engine.execute(
            command: [0x03],
            radioAddress: 0xB6,
            send: { _ in
                // Simulate a fast LAN reply arriving before NWConnection.send's completion unwinds.
                await engine.ingest(replyFrame)
            },
            matchReply: { $0.command == 0x03 }
        )

        #expect(reply == replyFrame)
        #expect(await engine.hasPendingTransaction == false)
    }

    @Test("Engine retries after dropped first attempt and succeeds on second")
    func engineRetryOnDroppedAttempt() async throws {
        let engine = CIVCommandEngine(
            retryInterval: .milliseconds(50),
            maxAttempts: 3,
            minimumPace: .milliseconds(0)
        )

        actor AttemptCounter {
            var count = 0
            func next() -> Int {
                count += 1
                return count
            }
        }
        let counter = AttemptCounter()
        let expectedReply = CIVFrame(destination: 0xE0, source: 0xB6, payload: Data([0xFB]))

        let reply = try await engine.execute(
            command: [0x05, 0x00, 0x40, 0x07, 0x07, 0x00],
            radioAddress: 0xB6,
            send: { _ in
                let attempt = await counter.next()
                if attempt == 2 {
                    Task {
                        await engine.ingest(expectedReply)
                    }
                }
            },
            matchReply: { $0.isAck }
        )

        #expect(reply.isAck)
        #expect(await counter.count == 2)
    }

    @Test("Engine throws protocolError immediately on 0xFA NAK")
    func engineNakThrowsProtocolError() async throws {
        let engine = CIVCommandEngine(
            retryInterval: .milliseconds(200),
            maxAttempts: 3,
            minimumPace: .milliseconds(0)
        )

        do {
            _ = try await engine.execute(
                command: [0x1C, 0x00, 0x01],
                radioAddress: 0xB6,
                send: { _ in
                    Task {
                        await engine.ingest(CIVFrame(destination: 0xE0, source: 0xB6, payload: Data([0xFA])))
                    }
                },
                matchReply: { $0.isAck }
            )
            Issue.record("Expected protocolError on NAK")
        } catch let error as RadioClientError {
            #expect(error == .protocolError("Radio rejected CI-V command 0x1C"))
        }
    }

    @Test("Engine times out after maxAttempts")
    func engineTimeoutAfterMaxAttempts() async throws {
        let engine = CIVCommandEngine(
            retryInterval: .milliseconds(30),
            maxAttempts: 3,
            minimumPace: .milliseconds(0)
        )

        actor Counter {
            var sends = 0
            func increment() { sends += 1 }
        }
        let counter = Counter()

        do {
            _ = try await engine.execute(
                command: [0x04],
                radioAddress: 0xB6,
                send: { _ in
                    await counter.increment()
                },
                matchReply: { $0.command == 0x04 }
            )
            Issue.record("Expected commandTimeout")
        } catch let error as RadioClientError {
            #expect(error == .commandTimeout("Timed out waiting for CI-V reply to 0x04"))
        }

        #expect(await counter.sends == 3)
        #expect(await engine.hasPendingTransaction == false)
    }

    @Test("Engine serializes concurrent callers in FIFO order")
    func engineFIFOSerialization() async throws {
        let engine = CIVCommandEngine(
            retryInterval: .milliseconds(250),
            maxAttempts: 2,
            minimumPace: .milliseconds(0)
        )

        actor EventLog {
            var order: [String] = []
            func append(_ entry: String) { order.append(entry) }
        }
        let log = EventLog()

        let task1 = Task {
            try await engine.execute(
                command: [0x03],
                radioAddress: 0xB6,
                send: { _ in
                    await log.append("send-1")
                    Task {
                        try? await Task.sleep(for: .milliseconds(40))
                        await engine.ingest(CIVFrame(destination: 0xE0, source: 0xB6, payload: Data([0x03, 0x01])))
                    }
                },
                matchReply: { $0.command == 0x03 }
            )
        }

        // Yield briefly so task1 enters execute first before task2 and task3 queue
        try await Task.sleep(for: .milliseconds(10))

        let task2 = Task {
            try await engine.execute(
                command: [0x04],
                radioAddress: 0xB6,
                send: { _ in
                    await log.append("send-2")
                    Task {
                        try? await Task.sleep(for: .milliseconds(15))
                        await engine.ingest(CIVFrame(destination: 0xE0, source: 0xB6, payload: Data([0x04, 0x01])))
                    }
                },
                matchReply: { $0.command == 0x04 }
            )
        }

        try await Task.sleep(for: .milliseconds(5))

        let task3 = Task {
            try await engine.execute(
                command: [0x07],
                radioAddress: 0xB6,
                send: { _ in
                    await log.append("send-3")
                    Task {
                        await engine.ingest(CIVFrame(destination: 0xE0, source: 0xB6, payload: Data([0x07, 0x00])))
                    }
                },
                matchReply: { $0.command == 0x07 }
            )
        }

        let r1 = try await task1.value
        let r2 = try await task2.value
        let r3 = try await task3.value

        #expect(r1.command == 0x03)
        #expect(r2.command == 0x04)
        #expect(r3.command == 0x07)
        #expect(await log.order == ["send-1", "send-2", "send-3"])
    }

    @Test("Engine cancelAll cancels active and queued transactions")
    func engineCancelAll() async throws {
        let engine = CIVCommandEngine(
            retryInterval: .seconds(5),
            maxAttempts: 3,
            minimumPace: .milliseconds(0)
        )

        let task1 = Task {
            try await engine.execute(
                command: [0x03],
                radioAddress: 0xB6,
                send: { _ in },
                matchReply: { $0.command == 0x03 }
            )
        }

        try await Task.sleep(for: .milliseconds(15))

        let task2 = Task {
            try await engine.execute(
                command: [0x04],
                radioAddress: 0xB6,
                send: { _ in },
                matchReply: { $0.command == 0x04 }
            )
        }

        try await Task.sleep(for: .milliseconds(15))
        #expect(await engine.hasPendingTransaction == true)

        await engine.cancelAll()

        do {
            _ = try await task1.value
            Issue.record("Expected task1 to fail with cancelled")
        } catch let error as RadioClientError {
            #expect(error == .cancelled)
        }

        do {
            _ = try await task2.value
            Issue.record("Expected task2 to fail with cancelled")
        } catch let error as RadioClientError {
            #expect(error == .cancelled)
        }

        #expect(await engine.hasPendingTransaction == false)
    }

    // MARK: - RestoreStore

    @Test("RestoreStore performs atomic write, update, remove, and reload")
    func restoreStoreLifecycle() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RestoreStoreTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("nested/restore.json")
        let store = RestoreStore(url: fileURL)

        #expect(try store.load().isEmpty)
        #expect(try store.originalUInt8(for: "DATA_MOD") == nil)

        try store.record(0x01, for: "DATA_MOD")
        try store.update(["DATA_OFF_MOD": 0, "RF_POWER": 128])

        let reloaded = RestoreStore(url: fileURL)
        #expect(try reloaded.originalUInt8(for: "DATA_MOD") == 0x01)
        #expect(try reloaded.originalUInt8(for: "DATA_OFF_MOD") == 0x00)
        #expect(try reloaded.originalUInt8(for: "RF_POWER") == 128)

        try reloaded.record(nil, for: "DATA_MOD")
        try reloaded.update(["RF_POWER": 64], removing: ["DATA_OFF_MOD"])

        let finalMap = try RestoreStore(url: fileURL).load()
        #expect(finalMap == ["RF_POWER": 64])

        // Verify no leftover temp files remain alongside restore.json
        let contents = try FileManager.default.contentsOfDirectory(atPath: fileURL.deletingLastPathComponent().path)
        #expect(contents == ["restore.json"])
    }

    @Test("Defragmenter caps runaway buffer > 8192 bytes and handles split FE FE")
    func defragmenterBufferCapAndSplitPreamble() {
        var defrag = CIVStreamDefragmenter(radioAddress: 0xA4)

        // Feed > 8192 bytes of noise without 0xFD, followed by a valid frame
        let noise = Data(repeating: 0x55, count: 9000)
        #expect(defrag.feed(noise).isEmpty)

        // Split 0xFE | 0xFE across feeds
        #expect(defrag.feed(Data([0xFE])).isEmpty)
        let tail = Data([0xFE, 0xE0, 0xA4, 0xFB, 0xFD])
        let frames = defrag.feed(tail)
        #expect(frames.count == 1)
        #expect(frames[0].isAck)
        #expect(frames[0].source == 0xA4)
    }

    @Test("Engine enforces minimumPace, supports sendFireAndForget, and handles Task cancellation")
    func enginePaceFireAndForgetAndTaskCancel() async throws {
        let engine = CIVCommandEngine(
            retryInterval: .seconds(5),
            maxAttempts: 2,
            minimumPace: .milliseconds(40)
        )

        actor SentLog {
            var times: [ContinuousClock.Instant] = []
            var payloads: [Data] = []
            func record(_ data: Data) {
                times.append(.now)
                payloads.append(data)
            }
        }
        let sentLog = SentLog()

        try await engine.sendFireAndForget(command: [0x1C, 0x00, 0x00], radioAddress: 0xB6) { data in
            await sentLog.record(data)
        }
        try await engine.sendFireAndForget(command: [0x1C, 0x00, 0x01], radioAddress: 0xB6) { data in
            await sentLog.record(data)
        }

        let times = await sentLog.times
        #expect(times.count == 2)
        #expect(times[1] - times[0] >= .milliseconds(35))

        let pendingTask = Task {
            try await engine.execute(
                command: [0x03],
                radioAddress: 0xB6,
                send: { _ in },
                matchReply: { $0.command == 0x03 }
            )
        }
        try await Task.sleep(for: .milliseconds(20))
        pendingTask.cancel()

        do {
            _ = try await pendingTask.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        #expect(await engine.hasPendingTransaction == false)
    }

    // MARK: - DisplayScaling

    @Test("MeterReadout scales S-meter, output power percent, and SWR")
    func meterReadoutScaling() {
        #expect(MeterReadout.signal(0) == "S0")
        #expect(MeterReadout.signal(120) == "S9")
        #expect(MeterReadout.signal(241) == "S9+60")
        #expect(MeterReadout.signal(140) == "S9+10")

        #expect(MeterReadout.outputPercent(0) == 0)
        #expect(abs(MeterReadout.outputPercent(143) - 50.0) < 0.001)
        #expect(abs(MeterReadout.outputPercent(213) - 100.0) < 0.001)
        #expect(MeterReadout.outputPercent(255) == 100.0)

        #expect(MeterReadout.swr(0) == 1.0)
        #expect(abs(MeterReadout.swr(48) - 1.5) < 0.001)
        #expect(abs(MeterReadout.swr(80) - 2.0) < 0.001)
        #expect(abs(MeterReadout.swr(120) - 3.0) < 0.001)

        #expect(MeterReadout.swrText(0) == "≈1.0:1")
        #expect(MeterReadout.swrText(80) == "≈2.0:1")
        #expect(MeterReadout.swrText(120) == "≈3.0:1")
        #expect(MeterReadout.swrText(121) == ">3.0:1")
    }

    @Test("PowerReadout scales watts for IC-7300MK2 and IC-705 power sources")
    func powerReadoutScaling() {
        #expect(PowerReadout.maximumWatts(profile: .ic7300mk2, mode: .usb) == 100.0)
        #expect(PowerReadout.maximumWatts(profile: .ic7300mk2, mode: .am) == 25.0)

        #expect(PowerReadout.maximumWatts(profile: .ic705, mode: .usb, source: .external) == 10.0)
        #expect(PowerReadout.maximumWatts(profile: .ic705, mode: .am, source: .external) == 2.5)
        #expect(PowerReadout.maximumWatts(profile: .ic705, mode: .usb, source: .battery) == 5.0)
        #expect(PowerReadout.maximumWatts(profile: .ic705, mode: .am, source: .battery) == 1.25)

        #expect(IC705PowerSource.external.title == "External 13.8 V")
        #expect(IC705PowerSource.battery.title == "Battery")

        #expect(PowerReadout.watts(percent: 50, maximum: 100) == 50.0)
        #expect(PowerReadout.text(50.0) == "50 W")
        #expect(PowerReadout.text(2.5) == "2.5 W")
    }

    @Test("FrequencyInput parses dot/comma kHz and MHz inputs and formats trimmed outputs")
    func frequencyInputParsingAndFormatting() {
        #expect(FrequencyInput.hertz(fromKHz: "7303") == 7_303_000)
        #expect(FrequencyInput.hertz(fromKHz: "7303.125") == 7_303_125)
        #expect(FrequencyInput.hertz(fromKHz: "7303,125") == 7_303_125)
        #expect(FrequencyInput.hertz(fromKHz: " 14074.5 ") == 14_074_500)
        #expect(FrequencyInput.hertz(fromKHz: "1300000") == 1_300_000_000)

        #expect(FrequencyInput.hertz(fromMHz: "7.074") == 7_074_000)
        #expect(FrequencyInput.hertz(fromMHz: "14,074125") == 14_074_125)
        #expect(FrequencyInput.hertz(fromMHz: "1300") == 1_300_000_000)

        // Invalid inputs
        #expect(FrequencyInput.hertz(fromKHz: "0") == nil)
        #expect(FrequencyInput.hertz(fromKHz: "1300000.001") == nil)
        #expect(FrequencyInput.hertz(fromKHz: "7.303,125") == nil)
        #expect(FrequencyInput.hertz(fromKHz: "7.303.125") == nil)
        #expect(FrequencyInput.hertz(fromKHz: "-7074") == nil)
        #expect(FrequencyInput.hertz(fromKHz: "7303.1234") == nil)
        #expect(FrequencyInput.hertz(fromKHz: "") == nil)
        #expect(FrequencyInput.hertz(fromKHz: ".") == nil)

        // Formatting
        #expect(FrequencyInput.kilohertz(7_303_000) == "7303")
        #expect(FrequencyInput.kilohertz(7_303_125) == "7303.125")
        #expect(FrequencyInput.kilohertz(7_303_100) == "7303.1")
        #expect(FrequencyInput.megahertz(7_074_000) == "7.074")
        #expect(FrequencyInput.megahertz(14_000_000) == "14")
    }

    @Test("FrequencyInput displayKHz, rangeText, parseUserInput, and grid-aligned stepping")
    func frequencyDisplayParseAndStep() {
        // Fixed-format display with thousands grouping and 3 decimals
        #expect(FrequencyInput.displayKHz(0) == "0.000")
        #expect(FrequencyInput.displayKHz(500_000) == "500.000")
        #expect(FrequencyInput.displayKHz(7_074_500) == "7,074.500")
        #expect(FrequencyInput.displayKHz(10_000_000) == "10,000.000")
        #expect(FrequencyInput.displayKHz(144_200_125) == "144,200.125")

        // Radio-profile range text
        #expect(
            FrequencyInput.rangeText(
                minHz: RadioProfile.ic7300mk2.minFrequencyHz,
                maxHz: RadioProfile.ic7300mk2.maxFrequencyHz
            ) == "30–74800 kHz"
        )
        #expect(
            FrequencyInput.rangeText(
                minHz: RadioProfile.ic705.minFrequencyHz,
                maxHz: RadioProfile.ic705.maxFrequencyHz
            ) == "30–470000 kHz"
        )

        // Flexible user input parsing with radio-specific bounds
        let ic7300Min = RadioProfile.ic7300mk2.minFrequencyHz
        let ic7300Max = RadioProfile.ic7300mk2.maxFrequencyHz
        let ic705Min = RadioProfile.ic705.minFrequencyHz
        let ic705Max = RadioProfile.ic705.maxFrequencyHz

        #expect(FrequencyInput.parseUserInput("7074", minHz: ic7300Min, maxHz: ic7300Max, decimalSeparator: ".") == 7_074_000)
        #expect(FrequencyInput.parseUserInput("7074.5", minHz: ic7300Min, maxHz: ic7300Max, decimalSeparator: ".") == 7_074_500)
        #expect(FrequencyInput.parseUserInput("7,074.5", minHz: ic7300Min, maxHz: ic7300Max, decimalSeparator: ".") == 7_074_500)
        #expect(FrequencyInput.parseUserInput("7.074 MHz", minHz: ic7300Min, maxHz: ic7300Max, decimalSeparator: ".") == 7_074_000)
        #expect(FrequencyInput.parseUserInput("7.074mhz", minHz: ic7300Min, maxHz: ic7300Max, decimalSeparator: ".") == 7_074_000)
        #expect(FrequencyInput.parseUserInput("7074 kHz", minHz: ic7300Min, maxHz: ic7300Max, decimalSeparator: ".") == 7_074_000)
        #expect(FrequencyInput.parseUserInput("7074000 Hz", minHz: ic7300Min, maxHz: ic7300Max, decimalSeparator: ".") == 7_074_000)
        #expect(FrequencyInput.parseUserInput("7074,5", minHz: ic7300Min, maxHz: ic7300Max, decimalSeparator: ",") == 7_074_500)

        // 2m frequency rejected on IC-7300MK2, accepted on IC-705
        #expect(FrequencyInput.parseUserInput("144.2 MHz", minHz: ic7300Min, maxHz: ic7300Max, decimalSeparator: ".") == nil)
        #expect(FrequencyInput.parseUserInput("144.2 MHz", minHz: ic705Min, maxHz: ic705Max, decimalSeparator: ".") == 144_200_000)

        // Below minimum or malformed
        #expect(FrequencyInput.parseUserInput("29.9", minHz: ic7300Min, maxHz: ic7300Max, decimalSeparator: ".") == nil)
        #expect(FrequencyInput.parseUserInput("", minHz: ic7300Min, maxHz: ic7300Max, decimalSeparator: ".") == nil)
        #expect(FrequencyInput.parseUserInput("-7074", minHz: ic7300Min, maxHz: ic7300Max, decimalSeparator: ".") == nil)
        #expect(FrequencyInput.parseUserInput("7,07.5", minHz: ic7300Min, maxHz: ic7300Max, decimalSeparator: ".") == nil)

        // Grid-aligned stepping
        #expect(FrequencyInput.step(7_074_030, by: .hz100, direction: 1, minHz: ic7300Min, maxHz: ic7300Max) == 7_074_100)
        #expect(FrequencyInput.step(7_074_030, by: .hz100, direction: -1, minHz: ic7300Min, maxHz: ic7300Max) == 7_074_000)
        #expect(FrequencyInput.step(7_074_100, by: .hz100, direction: 1, minHz: ic7300Min, maxHz: ic7300Max) == 7_074_200)
        #expect(FrequencyInput.step(7_074_100, by: .hz100, direction: -1, minHz: ic7300Min, maxHz: ic7300Max) == 7_074_000)
        #expect(FrequencyInput.step(7_074_030, by: .khz1, direction: 0, minHz: ic7300Min, maxHz: ic7300Max) == 7_074_030)
        // Clamping at radio limits
        #expect(FrequencyInput.step(ic7300Min, by: .khz25, direction: -1, minHz: ic7300Min, maxHz: ic7300Max) == ic7300Min)
        #expect(FrequencyInput.step(ic7300Max, by: .khz25, direction: 1, minHz: ic7300Min, maxHz: ic7300Max) == ic7300Max)
    }

    @Test("CTCSS 3-byte BCD tone encoding and decoding matches the Icom wire format")
    func ctcssToneRoundTrip() {
        let pl88_5 = CIVCodec.encodeCTCSSTenths(885)
        #expect(pl88_5 == [0x00, 0x08, 0x85])
        #expect(CIVCodec.decodeCTCSSTenths(Data(pl88_5)) == 885)

        let pl127_3 = CIVCodec.encodeCTCSSTenths(1273)
        #expect(pl127_3 == [0x00, 0x12, 0x73])
        #expect(CIVCodec.decodeCTCSSTenths(Data(pl127_3)) == 1273)

        let pl254_1 = CIVCodec.encodeCTCSSTenths(2541)
        #expect(pl254_1 == [0x00, 0x25, 0x41])
        #expect(CIVCodec.decodeCTCSSTenths(Data(pl254_1)) == 2541)
        #expect(CTCSSTone.format(885) == "88.5 Hz")
        #expect(CTCSSTone.format(1000, includeUnit: false) == "100.0")
    }
}
