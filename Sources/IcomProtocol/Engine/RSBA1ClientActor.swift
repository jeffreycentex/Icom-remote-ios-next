// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public struct RSBA1TimingConfig: Sendable {
    public var loginTimeout: Duration
    public var streamGrantTimeout: Duration
    public var tokenRenewalInterval: Duration
    public var civWatchdogInterval: Duration
    public var audioWatchdogInterval: Duration
    public var statusPollInterval: Duration
    public var txMeterPollInterval: Duration
    public var maxTransmitDuration: Duration
    public var civRetryInterval: Duration
    public var toneTuneDuration: Duration
    public var autoTuneTimeout: Duration
    public var streamConfigProvider: @Sendable (UDPStreamKind) -> UDPStreamConfig

    public init(
        loginTimeout: Duration = .seconds(5),
        streamGrantTimeout: Duration = .seconds(5),
        tokenRenewalInterval: Duration = .seconds(60),
        civWatchdogInterval: Duration = .seconds(2),
        audioWatchdogInterval: Duration = .seconds(30),
        statusPollInterval: Duration = .seconds(1),
        txMeterPollInterval: Duration = .milliseconds(250),
        maxTransmitDuration: Duration = .seconds(180),
        civRetryInterval: Duration = .milliseconds(500),
        toneTuneDuration: Duration = .seconds(5),
        autoTuneTimeout: Duration = .seconds(30),
        streamConfigProvider: @escaping @Sendable (UDPStreamKind) -> UDPStreamConfig = { UDPStreamConfig.standard(for: $0) }
    ) {
        self.loginTimeout = loginTimeout
        self.streamGrantTimeout = streamGrantTimeout
        self.tokenRenewalInterval = tokenRenewalInterval
        self.civWatchdogInterval = civWatchdogInterval
        self.audioWatchdogInterval = audioWatchdogInterval
        self.statusPollInterval = statusPollInterval
        self.txMeterPollInterval = txMeterPollInterval
        self.maxTransmitDuration = maxTransmitDuration
        self.civRetryInterval = civRetryInterval
        self.toneTuneDuration = toneTuneDuration
        self.autoTuneTimeout = autoTuneTimeout
        self.streamConfigProvider = streamConfigProvider
    }

    public static let standard = RSBA1TimingConfig()
}

public actor RSBA1ClientActor: RadioClientProtocol {
    public nonisolated let events: AsyncStream<RadioClientEvent>
    public nonisolated let rxAudioFrames: AsyncStream<Data>

    public init(
        socketFactory: @escaping UDPDatagramSocketFactory = { NWDatagramSocket() },
        restoreStore: RestoreStore = RestoreStore(),
        timing: RSBA1TimingConfig = .standard
    ) {
        let ev = AsyncStream<RadioClientEvent>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let rx = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(32))
        self.events = ev.stream
        self.rxAudioFrames = rx.stream
        _ = socketFactory
        _ = restoreStore
        _ = timing
    }

    public func connect(config: RadioConnectionConfig) async throws {}
    public func disconnect() async {}
    public func setFrequencyHz(_ hz: UInt64) async throws {}
    public func setOperatingMode(_ mode: RadioMode, dataMode: Bool, filter: Int) async throws {}
    public func setRFPowerPercent(_ percent: Int) async throws {}
    public func setModulationManagement(_ path: ModulationPath, enabled: Bool) async throws {}
    public func setPTTArmed(_ armed: Bool) async throws {}
    public func startPTT() async throws {}
    public func stopPTT(reason: String, forceRadioUnkey: Bool) async {}
    public func sendTxPCM48kMono16(_ pcmData: Data) async throws {}
    public func runTune(_ kind: TuneKind) async throws {}
    public func cancelTune() async {}
}
