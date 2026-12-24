// SPDX-License-Identifier: GPL-3.0-or-later
#if os(iOS)
@preconcurrency import AVFAudio
import Foundation
import IcomAudio
import Observation
import Synchronization
import UIKit

enum AudioSessionEvent: Equatable, Sendable {
    case activated(playbackOnly: Bool, isAirPlay: Bool, microphoneAvailable: Bool)
    case interrupted(reason: String, appWasSuspended: Bool)
    case resumptionRecommended(shouldResume: Bool)
    case routeChanged(reason: String, routeDescription: String, isAirPlay: Bool, microphoneAvailable: Bool)
    case configurationChanged
    case mediaServicesReset
    case error(String)
}

/// Manages iOS 27.2 AVAudioSession activation, routing, and real-time AVAudioEngine 48 kHz conversion.
@Observable
@MainActor
final class AudioSessionController {
    let microphoneFrames: AsyncStream<(generation: UUID, data: Data)>
    let microphoneLevels: AsyncStream<(generation: UUID, peak: Float, clipped: Bool)>
    let events: AsyncStream<AudioSessionEvent>

    private(set) var isRunning: Bool = false
    private(set) var isAirPlayOutput: Bool = false
    private(set) var microphoneAvailable: Bool = false
    private(set) var isPlaybackOnly: Bool = true
    private(set) var currentRouteDescription: String = "Speaker"

    var isReceiveMuted: Bool = false {
        didSet { syncReceiveMute() }
    }

    /// Silences the radio while a recording plays, leaving the user's own mute setting alone.
    var isPlayingRecording: Bool = false {
        didSet { syncReceiveMute() }
    }

    private func syncReceiveMute() {
        worker.setReceiveMuted(isReceiveMuted || isPlayingRecording)
    }

    /// 0...1. Affects only what is heard, not recordings.
    var receiveVolume: Double = 1 {
        didSet { worker.setReceiveVolume(receiveVolume) }
    }

    /// Audio queued before playback starts, absorbing network jitter.
    var receiveBufferMilliseconds: Int = 250 {
        didSet { worker.setReceiveBuffer(milliseconds: receiveBufferMilliseconds) }
    }

    var transmitGainDB: Double = 0.0 {
        didSet {
            let clamped = min(max(transmitGainDB, TransmitAudioGain.minDecibels), TransmitAudioGain.maxDecibels)
            if clamped != transmitGainDB {
                transmitGainDB = clamped
            }
            worker.setTransmitGainDB(clamped)
        }
    }

    @ObservationIgnored private let worker: AudioWorker
    @ObservationIgnored private let eventContinuation: AsyncStream<AudioSessionEvent>.Continuation
    @ObservationIgnored nonisolated private let observerBag = ObserverTokenBag()
    @ObservationIgnored private var routeFilter = AudioRouteChangeFilter()
    @ObservationIgnored private var configurationDepth: Int = 0
    @ObservationIgnored private var activeTransitionTask: Task<Void, Never>?

    init() {
        var frameCont: AsyncStream<(generation: UUID, data: Data)>.Continuation!
        self.microphoneFrames = AsyncStream(bufferingPolicy: .bufferingNewest(32)) { frameCont = $0 }

        var levelCont: AsyncStream<(generation: UUID, peak: Float, clipped: Bool)>.Continuation!
        self.microphoneLevels = AsyncStream(bufferingPolicy: .bufferingNewest(16)) { levelCont = $0 }

        var eventCont: AsyncStream<AudioSessionEvent>.Continuation!
        self.events = AsyncStream(bufferingPolicy: .bufferingNewest(32)) { eventCont = $0 }
        self.eventContinuation = eventCont

        let cont = eventCont!
        self.worker = AudioWorker(
            frameContinuation: frameCont,
            levelContinuation: levelCont
        )
        self.worker.setConfigurationChangeHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.configurationDepth == 0 else { return }
                cont.yield(.configurationChanged)
            }
        }
        installNotifications()
    }

    deinit {
        observerBag.removeAll()
    }

    func start(playbackOnly requestedPlaybackOnly: Bool = true) async {
        await serializeTransition {
            await self.performStart(playbackOnly: requestedPlaybackOnly)
        }
    }

    private func performStart(playbackOnly requestedPlaybackOnly: Bool) async {
        let isBackground = UIApplication.shared.applicationState == .background
        let session = AVAudioSession.sharedInstance()

        // Never attempt to switch into .playAndRecord or re-activate from background
        // if playback audio is already running — iOS rejects background activation with !pri (561017449).
        if isBackground && isRunning && isPlaybackOnly {
            return
        }

        configurationDepth += 1
        defer { configurationDepth -= 1 }

        do {
            let initialRouteAirPlay = Self.routeIsAirPlay(session.currentRoute)
            let playbackOnly = requestedPlaybackOnly || isBackground || initialRouteAirPlay

            // Tear down any running engine (and its input tap + config-change observer) BEFORE
            // changing AVAudioSession category or awaiting activation. Otherwise CoreAudio fires
            // AVAudioEngineConfigurationChange on the old engine during `await session.activate()`,
            // which races with arming and can also fail `.playAndRecord -> .playback` transitions.
            worker.stopCapture()
            worker.stopEngine()

            let categoryChanged = try Self.applyCategoryIfNeeded(session: session, playbackOnly: playbackOnly)
            try? session.setPreferredSampleRate(48_000)
            try? session.setPreferredIOBufferDuration(0.02)
            if !isRunning || categoryChanged || !isBackground {
                _ = try await session.activate(options: [])
            }

            // Re-evaluate after activation in case the route settled on AirPlay.
            var routeSnapshot = Self.inspectRoute(session: session, requestedPlaybackOnly: playbackOnly)
            if routeSnapshot.isAirPlay && !playbackOnly {
                _ = try Self.applyCategoryIfNeeded(session: session, playbackOnly: true)
                routeSnapshot = Self.inspectRoute(session: session, requestedPlaybackOnly: true)
            }

            try worker.startEngine(playbackOnly: routeSnapshot.playbackOnly)

            // Re-snapshot once the engine (and any input tap) is live so port UIDs reflect the settled route.
            let finalSnapshot = Self.inspectRoute(session: session, requestedPlaybackOnly: routeSnapshot.playbackOnly)
            routeFilter.recordActiveRoute(finalSnapshot.signature)

            isRunning = true
            isAirPlayOutput = finalSnapshot.isAirPlay
            microphoneAvailable = finalSnapshot.microphoneAvailable
            isPlaybackOnly = finalSnapshot.playbackOnly
            currentRouteDescription = finalSnapshot.description

            eventContinuation.yield(
                .activated(
                    playbackOnly: finalSnapshot.playbackOnly,
                    isAirPlay: finalSnapshot.isAirPlay,
                    microphoneAvailable: finalSnapshot.microphoneAvailable
                )
            )
        } catch {
            worker.stopCapture()
            worker.stopEngine()
            isRunning = false
            microphoneAvailable = false
            routeFilter.reset()
            eventContinuation.yield(.error("Audio start failed: \(error.localizedDescription)"))
        }
    }

    func stop() async {
        await serializeTransition {
            await self.performStop()
        }
    }

    private func performStop() async {
        configurationDepth += 1
        defer { configurationDepth -= 1 }

        worker.stopCapture()
        worker.stopEngine()
        isRunning = false
        microphoneAvailable = false
        isPlaybackOnly = true
        routeFilter.reset()
        let session = AVAudioSession.sharedInstance()
        _ = try? await session.deactivate(options: [.notifyOthersOnDeactivation])
    }

    /// Lets a recording play while no radio session is using the audio session.
    func activateForRecordingPlayback() async {
        await serializeTransition {
            guard !self.isRunning else { return }
            let session = AVAudioSession.sharedInstance()
            _ = try? Self.applyCategoryIfNeeded(session: session, playbackOnly: true)
            _ = try? await session.activate(options: [])
        }
    }

    func stopForTermination() {
        worker.stopCapture()
        worker.stopEngine()
        isRunning = false
        microphoneAvailable = false
        isPlaybackOnly = true
        routeFilter.reset()
    }

    private func serializeTransition(_ operation: @escaping @MainActor () async -> Void) async {
        let previous = activeTransitionTask
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        activeTransitionTask = task
        await task.value
    }

    func startCapture() -> UUID {
        worker.startCapture()
    }

    func stopCapture() {
        worker.stopCapture()
    }

    nonisolated func enqueueReceive(_ pcm48kMono16: Data) {
        worker.enqueueReceive(pcm48kMono16)
    }

    func discardReceiveBuffer() {
        worker.discardReceiveBuffer()
    }

    @discardableResult
    private static func applyCategoryIfNeeded(session: AVAudioSession, playbackOnly: Bool) throws -> Bool {
        let targetCategory: AVAudioSession.Category = playbackOnly ? .playback : .playAndRecord
        let targetOptions: AVAudioSession.CategoryOptions = playbackOnly
            ? []
            : [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP, .allowAirPlay]

        guard session.category != targetCategory
            || session.mode != .default
            || session.categoryOptions != targetOptions
        else {
            return false
        }
        try session.setCategory(targetCategory, mode: .default, options: targetOptions)
        return true
    }

    private func installNotifications() {
        let center = NotificationCenter.default

        observerBag.add(
            center.addObserver(
                forName: AVAudioSession.didBecomeInactiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let context = notification.userInfo?[AVAudioSession.deactivationContextKey]
                    as? AVAudioSession.DeactivationContext
                let reason = Self.describeDeactivation(context)
                let appWasSuspended = context?.interruptionContext?.reason == .appWasSuspended
                MainActor.assumeIsolated {
                    guard let self, self.configurationDepth == 0 else { return }
                    self.worker.stopCapture()
                    self.isRunning = false
                    self.routeFilter.reset()
                    self.eventContinuation.yield(.interrupted(reason: reason, appWasSuspended: appWasSuspended))
                }
            }
        )

        observerBag.add(
            center.addObserver(
                forName: AVAudioSession.resumptionRecommendationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let context = notification.userInfo?[AVAudioSession.resumptionContextKey]
                    as? AVAudioSession.ResumptionContext
                let shouldResume = context?.recommendation == .shouldResume
                Task { @MainActor [weak self] in
                    self?.eventContinuation.yield(.resumptionRecommended(shouldResume: shouldResume))
                }
            }
        )

        observerBag.add(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let rawReason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue ?? 0
                let kind = Self.mapRouteChangeKind(AVAudioSession.RouteChangeReason(rawValue: rawReason))
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let session = AVAudioSession.sharedInstance()
                    let snapshot = Self.inspectRoute(session: session, requestedPlaybackOnly: self.isPlaybackOnly)
                    self.isAirPlayOutput = snapshot.isAirPlay
                    self.microphoneAvailable = snapshot.microphoneAvailable
                    self.currentRouteDescription = snapshot.description

                    let shouldNotify = self.routeFilter.shouldNotifyRouteChange(
                        kind: kind,
                        newSignature: snapshot.signature,
                        isRunning: self.isRunning,
                        isConfiguring: self.configurationDepth > 0
                    )
                    guard shouldNotify else { return }

                    self.eventContinuation.yield(
                        .routeChanged(
                            reason: kind.displayReason,
                            routeDescription: snapshot.description,
                            isAirPlay: snapshot.isAirPlay,
                            microphoneAvailable: snapshot.microphoneAvailable
                        )
                    )
                }
            }
        )

        observerBag.add(
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.worker.stopCapture()
                    self.worker.stopEngine()
                    self.isRunning = false
                    self.routeFilter.reset()
                    self.eventContinuation.yield(.mediaServicesReset)
                }
            }
        )
    }

    private struct RouteSnapshot {
        let signature: AudioRouteSignature
        let isAirPlay: Bool
        let playbackOnly: Bool
        let microphoneAvailable: Bool
        let description: String
    }

    private static func routeIsAirPlay(_ route: AVAudioSessionRouteDescription) -> Bool {
        route.outputs.contains { $0.portType == .airPlay }
    }

    private static func inspectRoute(session: AVAudioSession, requestedPlaybackOnly: Bool) -> RouteSnapshot {
        let route = session.currentRoute
        let isAirPlay = routeIsAirPlay(route)
        let playbackOnly = requestedPlaybackOnly || isAirPlay
        let hasHardwareInput = session.isInputAvailable
            || !(session.availableInputs ?? []).isEmpty
            || !route.inputs.isEmpty
        let micAvailable = !isAirPlay && hasHardwareInput
        let outputName = route.outputs.first?.portName ?? "Default"
        let signature = AudioRouteSignature(
            inputPortUIDs: route.inputs.map(\.uid),
            outputPortUIDs: route.outputs.map(\.uid),
            outputPortTypes: route.outputs.map(\.portType.rawValue)
        )
        return RouteSnapshot(
            signature: signature,
            isAirPlay: isAirPlay,
            playbackOnly: playbackOnly,
            microphoneAvailable: micAvailable,
            description: outputName
        )
    }

    private nonisolated static func describeDeactivation(_ context: AVAudioSession.DeactivationContext?) -> String {
        guard let context else { return "Session deactivated" }
        if let interruption = context.interruptionContext {
            switch interruption.reason {
            case .appWasSuspended:
                return "App suspended"
            case .builtInMicMuted:
                return "Built-in mic muted"
            case .routeDisconnected:
                return "Audio route disconnected"
            default:
                return "Interrupted by another audio session"
            }
        }
        return "Audio session deactivated"
    }

    private nonisolated static func mapRouteChangeKind(
        _ reason: AVAudioSession.RouteChangeReason?
    ) -> AudioRouteChangeKind {
        switch reason {
        case .newDeviceAvailable: .newDeviceAvailable
        case .oldDeviceUnavailable: .oldDeviceUnavailable
        case .categoryChange: .categoryChange
        case .override: .override
        case .wakeFromSleep: .wakeFromSleep
        case .noSuitableRouteForCategory: .noSuitableRouteForCategory
        case .routeConfigurationChange: .routeConfigurationChange
        default: .unknown
        }
    }
}

private final class ObserverTokenBag: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [NSObjectProtocol] = []

    func add(_ token: NSObjectProtocol) {
        lock.withLock { tokens.append(token) }
    }

    func removeAll() {
        let current = lock.withLock {
            let copy = tokens
            tokens.removeAll()
            return copy
        }
        let center = NotificationCenter.default
        for token in current {
            center.removeObserver(token)
        }
    }
}

/// Thread-safe AVAudioEngine worker converting between hardware sample rates and 48 kHz mono PCM16LE.
private final class AudioWorker: @unchecked Sendable {
    private let format48kMono: AVAudioFormat
    private let rxRing = SampleRing(capacity: 96_000)
    private let captureToken = Atomic<UInt64>(0)
    private let receiveMutedFlag = Atomic<Bool>(false)

    private let frameContinuation: AsyncStream<(generation: UUID, data: Data)>.Continuation
    private let levelContinuation: AsyncStream<(generation: UUID, peak: Float, clipped: Bool)>.Continuation

    private let engineLock = NSLock()
    private let rxLock = NSLock()
    private let txLock = NSLock()

    private var onActiveEngineConfigurationChanged: (@Sendable () -> Void)?
    private var engine: AVAudioEngine?
    private var engineHasInputTap = false
    private var receiveGain: Float = 1
    private var engineConfigObserver: NSObjectProtocol?
    private var rxConverter: AVAudioConverter?
    private var rxTargetFormat: AVAudioFormat?
    private var rxBufferMilliseconds = 250

    private var nextGenerationCounter: UInt64 = 0
    private var activeCaptureUUID: UUID?
    private var framer = PCM16Framer(samplesPerFrame: 960)
    private var gain = TransmitAudioGain(decibels: 0.0)

    init(
        frameContinuation: AsyncStream<(generation: UUID, data: Data)>.Continuation,
        levelContinuation: AsyncStream<(generation: UUID, peak: Float, clipped: Bool)>.Continuation
    ) {
        self.format48kMono = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        )!
        self.frameContinuation = frameContinuation
        self.levelContinuation = levelContinuation
    }

    func setConfigurationChangeHandler(_ handler: @escaping @Sendable () -> Void) {
        engineLock.withLock {
            onActiveEngineConfigurationChanged = handler
        }
    }

    deinit {
        stopCapture()
        stopEngine()
    }

    func setTransmitGainDB(_ db: Double) {
        txLock.withLock {
            gain = TransmitAudioGain(decibels: db)
        }
    }

    func setReceiveBuffer(milliseconds: Int) {
        let rate = rxLock.withLock {
            rxBufferMilliseconds = milliseconds
            return rxTargetFormat?.sampleRate ?? 48_000
        }
        configureJitterBuffer(milliseconds: milliseconds, sampleRate: rate)
    }

    private func configureJitterBuffer(milliseconds: Int, sampleRate: Double) {
        let target = Int(Double(milliseconds) / 1000 * sampleRate)
        rxRing.setJitterBuffer(target: target, maximum: target + Int(0.4 * sampleRate))
    }

    func setReceiveMuted(_ muted: Bool) {
        receiveMutedFlag.store(muted, ordering: .releasing)
        if muted {
            rxRing.discardPending()
        }
    }

    func setReceiveVolume(_ volume: Double) {
        // Squared, so the slider's steps sound roughly even.
        let gain = Float(volume * volume)
        engineLock.withLock {
            receiveGain = gain
            engine?.mainMixerNode.outputVolume = gain
        }
    }

    func startCapture() -> UUID {
        let uuid = UUID()
        txLock.withLock {
            nextGenerationCounter &+= 1
            if nextGenerationCounter == 0 { nextGenerationCounter = 1 }
            activeCaptureUUID = uuid
            framer.reset()
            captureToken.store(nextGenerationCounter, ordering: .releasing)
        }
        rxRing.discardPending()
        return uuid
    }

    func stopCapture() {
        captureToken.store(0, ordering: .releasing)
        txLock.withLock {
            activeCaptureUUID = nil
            framer.reset()
        }
    }

    func discardReceiveBuffer() {
        rxRing.discardPending()
    }

    func startEngine(playbackOnly: Bool) throws {
        stopEngine()

        let newEngine = AVAudioEngine()
        let hwOutFormat = newEngine.outputNode.outputFormat(forBus: 0)
        let outRate = hwOutFormat.sampleRate > 0 ? hwOutFormat.sampleRate : 48_000
        let renderFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: outRate,
            channels: 1,
            interleaved: false
        )!

        let converter: AVAudioConverter?
        if abs(outRate - 48_000) > 0.5 {
            converter = AVAudioConverter(from: format48kMono, to: renderFormat)
        } else {
            converter = nil
        }

        let bufferMilliseconds = rxLock.withLock {
            rxTargetFormat = renderFormat
            rxConverter = converter
            return rxBufferMilliseconds
        }
        configureJitterBuffer(milliseconds: bufferMilliseconds, sampleRate: outRate)
        rxRing.discardPending()

        let ring = rxRing
        let sourceNode = AVAudioSourceNode(format: renderFormat) { _, _, frameCount, audioBufferList -> OSStatus in
            let list = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard !list.isEmpty, let mData = list[0].mData else {
                return noErr
            }
            let ptr = mData.assumingMemoryBound(to: Float.self)
            let count = Int(frameCount)
            ring.readBuffered(into: ptr, count: count)
            list[0].mDataByteSize = UInt32(count * MemoryLayout<Float>.size)
            return noErr
        }

        newEngine.attach(sourceNode)
        try newEngine.connectNode(sourceNode, to: newEngine.mainMixerNode, format: renderFormat)
        try newEngine.connectNode(newEngine.mainMixerNode, to: newEngine.outputNode, format: nil)

        var installedInputTap = false
        if !playbackOnly {
            let inputNode = newEngine.inputNode
            let hwInFormat = inputNode.inputFormat(forBus: 0)
            if hwInFormat.sampleRate > 0 && hwInFormat.channelCount > 0,
               let txConverter = AVAudioConverter(from: hwInFormat, to: format48kMono) {
                try inputNode.installAudioTap(onBus: 0, bufferSize: 1024, format: hwInFormat) { [weak self] readOnlyBuffer, _ in
                    self?.handleInputBuffer(
                        AVAudioPCMBuffer(copying: readOnlyBuffer),
                        inputFormat: hwInFormat,
                        converter: txConverter
                    )
                }
                installedInputTap = true
            }
        }

        newEngine.mainMixerNode.outputVolume = engineLock.withLock { receiveGain }
        newEngine.prepare()
        try newEngine.start()

        // Subscribe to configuration changes only AFTER startup succeeds, scoped strictly to `newEngine`.
        let token = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: .main
        ) { [weak self] notification in
            guard let self, let sender = notification.object as? AVAudioEngine else { return }
            let callback: (@Sendable () -> Void)? = self.engineLock.withLock {
                self.engine === sender ? self.onActiveEngineConfigurationChanged : nil
            }
            callback?()
        }

        engineLock.withLock {
            engine = newEngine
            newEngine.mainMixerNode.outputVolume = receiveGain
            engineHasInputTap = installedInputTap
            engineConfigObserver = token
        }
    }

    func stopEngine() {
        let (existing, hadInputTap, observer) = engineLock.withLock { () -> (AVAudioEngine?, Bool, NSObjectProtocol?) in
            let current = engine
            let hadTap = engineHasInputTap
            let token = engineConfigObserver
            engine = nil
            engineHasInputTap = false
            engineConfigObserver = nil
            return (current, hadTap, token)
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        if let existing {
            if hadInputTap {
                existing.inputNode.removeTap(onBus: 0)
            }
            existing.stop()
        }
        rxRing.discardPending()
    }

    func enqueueReceive(_ pcm48kMono16: Data) {
        guard !receiveMutedFlag.load(ordering: .acquiring) else { return }
        let samples48k = PCM16Framer.decode(pcm48kMono16)
        guard !samples48k.isEmpty else { return }

        let (converter, targetFormat) = rxLock.withLock { (rxConverter, rxTargetFormat) }
        if let converter, let targetFormat {
            let ratio = targetFormat.sampleRate / 48_000.0
            let outCapacity = AVAudioFrameCount(max(16, Int((Double(samples48k.count) * ratio).rounded(.up)) + 16))
            guard let inBuffer = AVAudioPCMBuffer(
                pcmFormat: format48kMono,
                frameCapacity: AVAudioFrameCount(samples48k.count)
            ),
            let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
                return
            }

            inBuffer.frameLength = AVAudioFrameCount(samples48k.count)
            if let ch0 = inBuffer.floatChannelData?[0] {
                samples48k.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        ch0.update(from: base, count: samples48k.count)
                    }
                }
            }

            var error: NSError?
            var didProvide = false
            let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if didProvide {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                didProvide = true
                outStatus.pointee = .haveData
                return inBuffer
            }

            guard error == nil, status != .error, let outCh0 = outBuffer.floatChannelData?[0] else {
                return
            }
            for i in 0..<Int(outBuffer.frameLength) {
                rxRing.write(outCh0[i])
            }
        } else {
            for sample in samples48k {
                rxRing.write(sample)
            }
        }
    }

    private func handleInputBuffer(
        _ buffer: AVAudioPCMBuffer,
        inputFormat: AVAudioFormat,
        converter: AVAudioConverter
    ) {
        let token = captureToken.load(ordering: .acquiring)
        guard token != 0 else { return }

        let ratio = 48_000.0 / max(1.0, inputFormat.sampleRate)
        let outCapacity = AVAudioFrameCount(max(16, Int((Double(buffer.frameLength) * ratio).rounded(.up)) + 16))
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: format48kMono, frameCapacity: outCapacity) else {
            return
        }

        var error: NSError?
        var didProvide = false
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if didProvide {
                outStatus.pointee = .noDataNow
                return nil
            }
            didProvide = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard error == nil, status != .error,
              outBuffer.frameLength > 0,
              let ch0 = outBuffer.floatChannelData?[0] else {
            return
        }

        let count = Int(outBuffer.frameLength)
        let rawSamples = Array(UnsafeBufferPointer(start: ch0, count: count))

        let result: (uuid: UUID, gainResult: TransmitAudioGainResult, frames: [Data])? = txLock.withLock {
            guard captureToken.load(ordering: .relaxed) == token, let uuid = activeCaptureUUID else {
                return nil
            }
            let gainResult = gain.process(rawSamples)
            let frames = framer.append(gainResult.samples)
            return (uuid, gainResult, frames)
        }

        guard let result else { return }
        levelContinuation.yield((generation: result.uuid, peak: result.gainResult.peak, clipped: result.gainResult.clipped))
        for frame in result.frames {
            frameContinuation.yield((generation: result.uuid, data: frame))
        }
    }
}
#endif
