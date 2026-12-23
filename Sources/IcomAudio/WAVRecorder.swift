// SPDX-License-Identifier: GPL-3.0-or-later
import Dispatch
import Foundation

/// Summary returned when a WAV recording stops cleanly.
public struct WAVRecordingResult: Sendable, Equatable {
    public let url: URL
    public let duration: TimeInterval
    public let bytes: Int

    public init(url: URL, duration: TimeInterval, bytes: Int) {
        self.url = url
        self.duration = duration
        self.bytes = bytes
    }
}

/// Asynchronous failure event emitted when recording encounters a background or enqueue error.
public struct WAVRecordingFailure: Sendable, Equatable {
    public let url: URL
    public let message: String

    public init(url: URL, message: String) {
        self.url = url
        self.message = message
    }
}

/// Errors surfaced by `WAVRecorder`.
public enum WAVRecordingError: Error, LocalizedError, Sendable, Equatable {
    case alreadyRecording
    case invalidFrame
    case bufferOverflow
    case fileSizeLimit
    case fileIO(String)

    public var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            return "A WAV recording is already in progress."
        case .invalidFrame:
            return "PCM frame must have an even byte count up to 19,200 bytes."
        case .bufferOverflow:
            return "WAV recording buffer overflowed before disk flush completed."
        case .fileSizeLimit:
            return "WAV recording reached the 4 GiB RIFF size limit."
        case .fileIO(let message):
            return "WAV file I/O error: \(message)"
        }
    }
}

/// Internal file-output seam enabling deterministic testing of partial writes and failures.
protocol WAVOutput: AnyObject, Sendable {
    func write(_ data: Data) throws -> Int
    func seek(toOffset offset: UInt64) throws
    func truncate(atOffset offset: UInt64) throws
    func synchronize() throws
    func close() throws
}

private final class FileWAVOutput: WAVOutput, @unchecked Sendable {
    private let handle: FileHandle

    init(creatingAt url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        if fd < 0 {
            let message = String(cString: strerror(errno))
            throw WAVRecordingError.fileIO("Unable to create \(url.lastPathComponent): \(message)")
        }
        self.handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func write(_ data: Data) throws -> Int {
        try handle.write(contentsOf: data)
        return data.count
    }

    func seek(toOffset offset: UInt64) throws {
        try handle.seek(toOffset: offset)
    }

    func truncate(atOffset offset: UInt64) throws {
        try handle.truncate(atOffset: offset)
    }

    func synchronize() throws {
        try handle.synchronize()
    }

    func close() throws {
        try handle.close()
    }
}

/// Asynchronous 48 kHz mono 16-bit little-endian RIFF/WAVE recorder with a non-blocking enqueue mailbox.
public final class WAVRecorder: @unchecked Sendable {
    static let sampleRateHz: UInt32 = 48_000
    static let bytesPerSecond: Double = 96_000.0
    static let headerByteCount: UInt64 = 44
    static let maxFrameBytes: Int = 19_200
    /// Audio written between header updates (5 s), so a killed app leaves a playable file.
    static let headerRefreshBytes: UInt64 = 480_000
    static let maxPayloadBytes: UInt64 = (UInt64(UInt32.max) - 36) & ~1

    public let failures: AsyncStream<WAVRecordingFailure>

    private enum Phase {
        case idle
        case starting
        case recording
        case stopping
    }

    private let maxBufferedBytes: Int
    private let maxFilePayloadBytes: UInt64
    private let outputFactory: @Sendable (URL) throws -> any WAVOutput
    private let failureContinuation: AsyncStream<WAVRecordingFailure>.Continuation
    private let ioQueue = DispatchQueue(label: "com.icom.audio.wav-recorder", qos: .utility)
    private let lock = NSLock()

    private var phase: Phase = .idle
    private var activeURL: URL?
    private var output: (any WAVOutput)?
    private var queuedFrames: [Data] = []
    private var queuedBytes: Int = 0
    private var scheduledDrain: Bool = false
    private var ioInFlight: Bool = false
    private var committedPayloadBytes: UInt64 = 0
    private var projectedPayloadBytes: UInt64 = 0
    /// Payload size in the on-disk header. Touched only on `ioQueue`.
    private var headerPayloadBytes: UInt64 = 0
    private var sessionError: WAVRecordingError?
    private var stopDrainContinuation: CheckedContinuation<Void, Never>?

    public convenience init(maxBufferedBytes: Int = 192_000) {
        self.init(maxBufferedBytes: maxBufferedBytes, maxFilePayloadBytes: Self.maxPayloadBytes) { url in
            try FileWAVOutput(creatingAt: url)
        }
    }

    init(
        maxBufferedBytes: Int = 192_000,
        maxFilePayloadBytes: UInt64 = WAVRecorder.maxPayloadBytes,
        outputFactory: @escaping @Sendable (URL) throws -> any WAVOutput
    ) {
        self.maxBufferedBytes = max(0, maxBufferedBytes)
        self.maxFilePayloadBytes = maxFilePayloadBytes & ~1
        self.outputFactory = outputFactory

        var continuation: AsyncStream<WAVRecordingFailure>.Continuation!
        self.failures = AsyncStream { continuation = $0 }
        self.failureContinuation = continuation
    }

    deinit {
        failureContinuation.finish()
    }

    /// Exclusively creates a new WAV file at `url` and writes the initial 44-byte RIFF header.
    public func start(at url: URL) async throws {
        let canStart = lock.withLock { () -> Bool in
            guard phase == .idle else { return false }
            phase = .starting
            return true
        }
        guard canStart else {
            throw WAVRecordingError.alreadyRecording
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            ioQueue.async { [self] in
                do {
                    let createdOutput = try outputFactory(url)
                    do {
                        let initialHeader = Self.makeRIFFHeader(payloadBytes: 0)
                        try Self.writeAll(initialHeader, to: createdOutput)
                        try createdOutput.synchronize()
                        headerPayloadBytes = 0
                    } catch {
                        try? createdOutput.close()
                        throw Self.asWAVError(error)
                    }

                    lock.withLock {
                        activeURL = url
                        output = createdOutput
                        queuedFrames.removeAll(keepingCapacity: true)
                        queuedBytes = 0
                        scheduledDrain = false
                        ioInFlight = false
                        committedPayloadBytes = 0
                        projectedPayloadBytes = 0
                        sessionError = nil
                        stopDrainContinuation = nil
                        phase = .recording
                    }

                    continuation.resume()
                } catch {
                    lock.withLock {
                        phase = .idle
                    }
                    continuation.resume(throwing: Self.asWAVError(error))
                }
            }
        }
    }

    /// Non-blocking synchronous enqueue for PCM16 LE audio frames (even byte count, <= 19,200 bytes).
    public func enqueue(_ pcm: Data) {
        lock.lock()
        guard phase == .recording, sessionError == nil else {
            lock.unlock()
            return
        }

        if pcm.count % 2 != 0 || pcm.count > Self.maxFrameBytes {
            let url = activeURL
            sessionError = .invalidFrame
            lock.unlock()
            if let url {
                failureContinuation.yield(
                    WAVRecordingFailure(url: url, message: WAVRecordingError.invalidFrame.localizedDescription)
                )
            }
            return
        }

        if pcm.isEmpty {
            lock.unlock()
            return
        }

        if queuedBytes + pcm.count > maxBufferedBytes {
            let url = activeURL
            sessionError = .bufferOverflow
            lock.unlock()
            if let url {
                failureContinuation.yield(
                    WAVRecordingFailure(url: url, message: WAVRecordingError.bufferOverflow.localizedDescription)
                )
            }
            return
        }

        if projectedPayloadBytes + UInt64(pcm.count) > maxFilePayloadBytes {
            let url = activeURL
            sessionError = .fileSizeLimit
            lock.unlock()
            if let url {
                failureContinuation.yield(
                    WAVRecordingFailure(url: url, message: WAVRecordingError.fileSizeLimit.localizedDescription)
                )
            }
            return
        }

        queuedFrames.append(pcm)
        queuedBytes += pcm.count
        projectedPayloadBytes += UInt64(pcm.count)

        let shouldSchedule = !scheduledDrain
        if shouldSchedule {
            scheduledDrain = true
        }
        lock.unlock()

        if shouldSchedule {
            ioQueue.async { [self] in
                drainQueue()
            }
        }
    }

    /// Flushes pending frames, patches the RIFF header, synchronizes, closes the file, and returns summary metadata.
    public func stop() async throws -> WAVRecordingResult? {
        enum StopAction {
            case notRecording
            case waitForDrain
            case finalizeNow
        }

        let action: StopAction = lock.withLock {
            switch phase {
            case .idle, .starting, .stopping:
                return .notRecording
            case .recording:
                phase = .stopping
                if scheduledDrain || ioInFlight {
                    return .waitForDrain
                }
                return .finalizeNow
            }
        }

        switch action {
        case .notRecording:
            return nil
        case .waitForDrain:
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let shouldResumeNow = lock.withLock { () -> Bool in
                    if scheduledDrain || ioInFlight {
                        stopDrainContinuation = continuation
                        return false
                    }
                    return true
                }
                if shouldResumeNow {
                    continuation.resume()
                }
            }
        case .finalizeNow:
            break
        }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<WAVRecordingResult?, any Error>) in
            ioQueue.async { [self] in
                lock.lock()
                let finalOutput = output
                let finalURL = activeURL
                let finalPayloadBytes = committedPayloadBytes
                let recordedError = sessionError

                output = nil
                activeURL = nil
                queuedFrames.removeAll(keepingCapacity: false)
                queuedBytes = 0
                scheduledDrain = false
                ioInFlight = false
                committedPayloadBytes = 0
                projectedPayloadBytes = 0
                sessionError = nil
                stopDrainContinuation = nil
                phase = .idle
                lock.unlock()

                guard let finalOutput, let finalURL else {
                    if let recordedError {
                        continuation.resume(throwing: recordedError)
                    } else {
                        continuation.resume(returning: nil)
                    }
                    return
                }

                if let recordedError {
                    if case .fileIO = recordedError {
                        try? finalOutput.close()
                    } else {
                        Self.patchHeaderAndSync(finalOutput, payloadBytes: finalPayloadBytes)
                        try? finalOutput.close()
                    }
                    continuation.resume(throwing: recordedError)
                    return
                }

                do {
                    try finalOutput.seek(toOffset: 0)
                    try Self.writeAll(Self.makeRIFFHeader(payloadBytes: finalPayloadBytes), to: finalOutput)
                    try finalOutput.synchronize()
                    try finalOutput.close()

                    let result = WAVRecordingResult(
                        url: finalURL,
                        duration: Double(finalPayloadBytes) / Self.bytesPerSecond,
                        bytes: Int(finalPayloadBytes)
                    )
                    continuation.resume(returning: result)
                } catch {
                    try? finalOutput.close()
                    let wavError = Self.asWAVError(error)
                    failureContinuation.yield(WAVRecordingFailure(url: finalURL, message: wavError.localizedDescription))
                    continuation.resume(throwing: wavError)
                }
            }
        }
    }

    private func drainQueue() {
        while true {
            lock.lock()
            if phase == .idle || sessionError != nil || queuedFrames.isEmpty {
                scheduledDrain = false
                let stopCont = (phase == .stopping && !ioInFlight) ? stopDrainContinuation : nil
                if stopCont != nil { stopDrainContinuation = nil }
                lock.unlock()
                stopCont?.resume()
                return
            }

            let batch = queuedFrames
            queuedFrames.removeAll(keepingCapacity: true)
            queuedBytes = 0
            let currentOutput = output
            let currentURL = activeURL
            let baseCommittedBytes = committedPayloadBytes
            ioInFlight = true
            lock.unlock()

            guard let currentOutput, let currentURL else {
                lock.lock()
                ioInFlight = false
                scheduledDrain = false
                let stopCont = stopDrainContinuation
                stopDrainContinuation = nil
                lock.unlock()
                stopCont?.resume()
                return
            }

            var writtenInBatch: UInt64 = 0
            var writeFailure: WAVRecordingError?

            for frame in batch {
                do {
                    try Self.writeAll(frame, to: currentOutput)
                    writtenInBatch += UInt64(frame.count)
                } catch {
                    let safePayloadBytes = baseCommittedBytes + writtenInBatch
                    Self.recoverOutput(currentOutput, truncatePayloadBytes: safePayloadBytes)
                    writeFailure = Self.asWAVError(error)
                    break
                }
            }

            let totalPayloadBytes = baseCommittedBytes + writtenInBatch
            if writeFailure == nil, totalPayloadBytes - headerPayloadBytes >= Self.headerRefreshBytes {
                do {
                    try currentOutput.seek(toOffset: 0)
                    try Self.writeAll(Self.makeRIFFHeader(payloadBytes: totalPayloadBytes), to: currentOutput)
                    try currentOutput.seek(toOffset: Self.headerByteCount + totalPayloadBytes)
                    headerPayloadBytes = totalPayloadBytes
                } catch {
                    writeFailure = Self.asWAVError(error)
                }
            }

            lock.lock()
            committedPayloadBytes += writtenInBatch
            ioInFlight = false
            if let writeFailure, sessionError == nil {
                sessionError = writeFailure
                queuedFrames.removeAll(keepingCapacity: false)
                queuedBytes = 0
            }

            let hasMoreWork = (!queuedFrames.isEmpty && sessionError == nil && phase != .idle)
            if !hasMoreWork {
                scheduledDrain = false
            }
            let stopCont = (!hasMoreWork && phase == .stopping) ? stopDrainContinuation : nil
            if stopCont != nil { stopDrainContinuation = nil }
            lock.unlock()

            if let writeFailure {
                failureContinuation.yield(
                    WAVRecordingFailure(url: currentURL, message: writeFailure.localizedDescription)
                )
            }

            if let stopCont {
                stopCont.resume()
                return
            }

            if !hasMoreWork {
                return
            }
        }
    }

    private static func writeAll(_ data: Data, to output: any WAVOutput) throws {
        var offset = data.startIndex
        while offset < data.endIndex {
            let written = try output.write(data[offset..<data.endIndex])
            if written <= 0 {
                throw WAVRecordingError.fileIO("Short write returned \(written) bytes")
            }
            offset = data.index(offset, offsetBy: written)
        }
    }

    private static func recoverOutput(_ output: any WAVOutput, truncatePayloadBytes: UInt64) {
        try? output.truncate(atOffset: headerByteCount + truncatePayloadBytes)
        patchHeaderAndSync(output, payloadBytes: truncatePayloadBytes)
    }

    private static func patchHeaderAndSync(_ output: any WAVOutput, payloadBytes: UInt64) {
        try? output.seek(toOffset: 0)
        try? writeAll(makeRIFFHeader(payloadBytes: payloadBytes), to: output)
        try? output.synchronize()
    }

    private static func asWAVError(_ error: any Error) -> WAVRecordingError {
        if let wavError = error as? WAVRecordingError {
            return wavError
        }
        return .fileIO(error.localizedDescription)
    }

    static func makeRIFFHeader(payloadBytes: UInt64) -> Data {
        let clampedPayload = UInt32(min(payloadBytes, maxPayloadBytes))
        let riffSize = UInt32(36) &+ clampedPayload

        var header = Data(capacity: 44)
        header.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLittleEndian(riffSize, to: &header)
        header.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        header.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLittleEndian(UInt32(16), to: &header)          // PCM fmt chunk size
        appendLittleEndian(UInt16(1), to: &header)           // PCM format
        appendLittleEndian(UInt16(1), to: &header)           // Mono
        appendLittleEndian(sampleRateHz, to: &header)        // 48,000 Hz
        appendLittleEndian(sampleRateHz * 2, to: &header)    // 96,000 bytes/sec
        appendLittleEndian(UInt16(2), to: &header)           // Block align
        appendLittleEndian(UInt16(16), to: &header)          // Bits per sample
        header.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLittleEndian(clampedPayload, to: &header)
        return header
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { bytes in
            data.append(contentsOf: bytes)
        }
    }
}
