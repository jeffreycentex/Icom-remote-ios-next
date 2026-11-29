// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import IcomAudio

private final class MockWAVOutput: WAVOutput, @unchecked Sendable {
    private let lock = NSLock()
    var storage = Data()
    var cursor: Int = 0
    var synchronizeCount = 0
    var closed = false

    private let failAfterCommittedPayloadBytes: Int?
    private let partialBytesBeforeFailure: Int
    private let writeDelay: Duration?

    init(
        failAfterCommittedPayloadBytes: Int? = nil,
        partialBytesBeforeFailure: Int = 0,
        writeDelay: Duration? = nil
    ) {
        self.failAfterCommittedPayloadBytes = failAfterCommittedPayloadBytes
        self.partialBytesBeforeFailure = partialBytesBeforeFailure
        self.writeDelay = writeDelay
    }

    func write(_ data: Data) throws -> Int {
        if let writeDelay {
            Thread.sleep(forTimeInterval: TimeInterval(writeDelay.components.seconds) + Double(writeDelay.components.attoseconds) / 1e18)
        }

        lock.lock()
        defer { lock.unlock() }

        let payloadBytesWrittenSoFar = max(0, storage.count - 44)
        if let failThreshold = failAfterCommittedPayloadBytes,
           cursor >= 44,
           payloadBytesWrittenSoFar >= failThreshold {
            if partialBytesBeforeFailure > 0 {
                let partialCount = min(partialBytesBeforeFailure, data.count)
                let slice = data.prefix(partialCount)
                writeBytesLocked(slice)
            }
            throw WAVRecordingError.fileIO("Simulated disk full")
        }

        writeBytesLocked(data)
        return data.count
    }

    private func writeBytesLocked(_ data: Data) {
        let end = cursor + data.count
        if end > storage.count {
            storage.append(Data(repeating: 0, count: end - storage.count))
        }
        storage.replaceSubrange(cursor..<end, with: data)
        cursor = end
    }

    func seek(toOffset offset: UInt64) throws {
        lock.lock()
        defer { lock.unlock() }
        cursor = Int(offset)
    }

    func truncate(atOffset offset: UInt64) throws {
        lock.lock()
        defer { lock.unlock() }
        let target = Int(offset)
        if target < storage.count {
            storage.removeSubrange(target..<storage.count)
        }
        if cursor > target {
            cursor = target
        }
    }

    func synchronize() throws {
        lock.lock()
        defer { lock.unlock() }
        synchronizeCount += 1
    }

    func close() throws {
        lock.lock()
        defer { lock.unlock() }
        closed = true
    }
}

private func readLE32(_ data: Data, offset: Int) -> UInt32 {
    let b0 = UInt32(data[offset])
    let b1 = UInt32(data[offset + 1]) << 8
    let b2 = UInt32(data[offset + 2]) << 16
    let b3 = UInt32(data[offset + 3]) << 24
    return b0 | b1 | b2 | b3
}

private func readLE16(_ data: Data, offset: Int) -> UInt16 {
    UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
}

@Suite("WAVRecorder")
struct WAVRecorderTests {
    @Test("Records valid 44-byte RIFF header, exact payload, and 96,000 bytes/sec duration")
    func validRecordingHeaderPayloadAndDuration() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("capture.wav")
        let recorder = WAVRecorder()

        try await recorder.start(at: fileURL)

        // 50 frames * 1920 bytes = 96,000 bytes = exactly 1.0 second at 48 kHz mono PCM16.
        var expectedPayload = Data()
        for index in 0..<50 {
            var frame = Data(capacity: 1920)
            let fill = UInt8(index & 0xFF)
            frame.append(contentsOf: repeatElement(fill, count: 1920))
            expectedPayload.append(frame)
            recorder.enqueue(frame)
        }

        let result = try await recorder.stop()
        #expect(result == WAVRecordingResult(url: fileURL, duration: 1.0, bytes: 96_000))

        let fileData = try Data(contentsOf: fileURL)
        #expect(fileData.count == 44 + 96_000)
        #expect(String(data: fileData[0..<4], encoding: .ascii) == "RIFF")
        #expect(readLE32(fileData, offset: 4) == 36 + 96_000)
        #expect(String(data: fileData[8..<12], encoding: .ascii) == "WAVE")
        #expect(String(data: fileData[12..<16], encoding: .ascii) == "fmt ")
        #expect(readLE32(fileData, offset: 16) == 16)
        #expect(readLE16(fileData, offset: 20) == 1)
        #expect(readLE16(fileData, offset: 22) == 1)
        #expect(readLE32(fileData, offset: 24) == 48_000)
        #expect(readLE32(fileData, offset: 28) == 96_000)
        #expect(readLE16(fileData, offset: 32) == 2)
        #expect(readLE16(fileData, offset: 34) == 16)
        #expect(String(data: fileData[36..<40], encoding: .ascii) == "data")
        #expect(readLE32(fileData, offset: 40) == 96_000)
        #expect(fileData[44...] == expectedPayload)
    }

    @Test("Refuses to overwrite an existing file on start")
    func exclusiveCreationRefusal() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let existingURL = tempDir.appendingPathComponent("existing.wav")
        try Data("keep".utf8).write(to: existingURL)

        let recorder = WAVRecorder()
        await #expect(throws: WAVRecordingError.self) {
            try await recorder.start(at: existingURL)
        }
        #expect(try Data(contentsOf: existingURL) == Data("keep".utf8))
    }

    @Test("Rejects odd-byte and oversized frames with invalidFrame")
    func oddByteAndOversizedFrameRejection() async throws {
        let mock = MockWAVOutput()
        let url = URL(fileURLWithPath: "/tmp/invalid-frame-test.wav")
        let recorder = WAVRecorder(outputFactory: { _ in mock })

        try await recorder.start(at: url)
        recorder.enqueue(Data([0x01, 0x02, 0x03]))

        await #expect(throws: WAVRecordingError.invalidFrame) {
            _ = try await recorder.stop()
        }

        // Oversized > 19,200 bytes is also rejected.
        let mock2 = MockWAVOutput()
        let recorder2 = WAVRecorder(outputFactory: { _ in mock2 })
        try await recorder2.start(at: url)
        recorder2.enqueue(Data(repeating: 0xAA, count: 19_202))

        await #expect(throws: WAVRecordingError.invalidFrame) {
            _ = try await recorder2.stop()
        }
    }

    @Test("Reports bufferOverflow when queued bytes exceed maxBufferedBytes")
    func boundedBufferOverflow() async throws {
        let mock = MockWAVOutput(writeDelay: .milliseconds(50))
        let url = URL(fileURLWithPath: "/tmp/overflow-test.wav")
        let recorder = WAVRecorder(maxBufferedBytes: 3_840, outputFactory: { _ in mock })

        try await recorder.start(at: url)
        let frame = Data(repeating: 0x11, count: 1_920)
        // Enqueue 4 frames synchronously (7,680 bytes > 3,840 bytes).
        for _ in 0..<4 {
            recorder.enqueue(frame)
        }

        await #expect(throws: WAVRecordingError.bufferOverflow) {
            _ = try await recorder.stop()
        }
    }

    @Test("Enforces classic 4 GiB RIFF payload size limit")
    func classicFileSizeLimit() async throws {
        #expect(WAVRecorder.maxPayloadBytes == (UInt64(UInt32.max) - 36) & ~1)

        let mock = MockWAVOutput()
        let url = URL(fileURLWithPath: "/tmp/limit-test.wav")
        let recorder = WAVRecorder(maxFilePayloadBytes: 3_840, outputFactory: { _ in mock })

        try await recorder.start(at: url)
        let frame = Data(repeating: 0x22, count: 1_920)
        recorder.enqueue(frame)
        recorder.enqueue(frame)
        recorder.enqueue(frame) // Exceeds 3,840-byte limit.

        await #expect(throws: WAVRecordingError.fileSizeLimit) {
            _ = try await recorder.stop()
        }
    }

    @Test("Truncates partial writes, patches RIFF header, and synchronizes on failing WAVOutput")
    func partialWriteTruncationAndHeaderRecovery() async throws {
        let mock = MockWAVOutput(
            failAfterCommittedPayloadBytes: 1_920,
            partialBytesBeforeFailure: 5
        )
        let url = URL(fileURLWithPath: "/tmp/partial-write-test.wav")
        let recorder = WAVRecorder(outputFactory: { _ in mock })

        try await recorder.start(at: url)
        let frame1 = Data(repeating: 0x33, count: 1_920)
        let frame2 = Data(repeating: 0x44, count: 1_920)
        recorder.enqueue(frame1)
        recorder.enqueue(frame2)

        var iterator = recorder.failures.makeAsyncIterator()
        let failure = await iterator.next()
        #expect(failure?.url == url)

        await #expect(throws: WAVRecordingError.fileIO("Simulated disk full")) {
            _ = try await recorder.stop()
        }

        // Partial 5-byte write of frame2 must be truncated back to 44 + 1920 = 1964 bytes.
        #expect(mock.storage.count == 44 + 1_920)
        #expect(readLE32(mock.storage, offset: 4) == 36 + 1_920)
        #expect(readLE32(mock.storage, offset: 40) == 1_920)
        #expect(mock.storage[44...] == frame1)
        #expect(mock.synchronizeCount >= 2)
        #expect(mock.closed)
    }
}
