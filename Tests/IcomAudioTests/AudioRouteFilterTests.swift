// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import IcomAudio

@Suite("AudioRouteChangeFilter")
struct AudioRouteFilterTests {
    private let speakerWithMic = AudioRouteSignature(
        inputPortUIDs: ["Built-In Microphone"],
        outputPortUIDs: ["Speaker"],
        outputPortTypes: ["Speaker"]
    )

    private let speakerWithoutMic = AudioRouteSignature(
        inputPortUIDs: [],
        outputPortUIDs: ["Speaker"],
        outputPortTypes: ["Speaker"]
    )

    private let receiverWithMic = AudioRouteSignature(
        inputPortUIDs: ["Built-In Microphone"],
        outputPortUIDs: ["Receiver"],
        outputPortTypes: ["Receiver"]
    )

    private let airPodsHFP = AudioRouteSignature(
        inputPortUIDs: ["00-11-22:input"],
        outputPortUIDs: ["00-11-22:output"],
        outputPortTypes: ["BluetoothHFP"]
    )

    private let homePodAirPlay = AudioRouteSignature(
        inputPortUIDs: [],
        outputPortUIDs: ["AirPlay-LivingRoom"],
        outputPortTypes: ["AirPlay"]
    )

    @Test("Suppresses self-triggered categoryChange and same-route routeConfigurationChange on session start")
    func suppressesStartupCategoryAndConfigurationSettlements() {
        var filter = AudioRouteChangeFilter()
        filter.recordActiveRoute(speakerWithoutMic)

        // 1. Trailing async .categoryChange from setCategory(.playAndRecord) must be suppressed.
        let notifyCategory = filter.shouldNotifyRouteChange(
            kind: .categoryChange,
            newSignature: speakerWithMic,
            isRunning: true,
            isConfiguring: false
        )
        #expect(notifyCategory == false)

        // 2. Trailing async .routeConfigurationChange from sample-rate / IO-buffer settlement must be suppressed.
        let notifyConfig = filter.shouldNotifyRouteChange(
            kind: .routeConfigurationChange,
            newSignature: speakerWithMic,
            isRunning: true,
            isConfiguring: false
        )
        #expect(notifyConfig == false)
    }

    @Test("Suppresses async mic bus attach/detach during routeConfigurationChange when output ports are unchanged")
    func suppressesInputBusSettlementOnRouteConfigurationChange() {
        var filter = AudioRouteChangeFilter()
        filter.recordActiveRoute(speakerWithoutMic)

        let notifyAttach = filter.shouldNotifyRouteChange(
            kind: .routeConfigurationChange,
            newSignature: speakerWithMic,
            isRunning: true,
            isConfiguring: false
        )
        #expect(notifyAttach == false)

        let notifyDetach = filter.shouldNotifyRouteChange(
            kind: .routeConfigurationChange,
            newSignature: speakerWithoutMic,
            isRunning: true,
            isConfiguring: false
        )
        #expect(notifyDetach == false)
    }

    @Test("Suppresses all notifications while isConfiguring or not running")
    func suppressesWhileConfiguringOrStopped() {
        var filter = AudioRouteChangeFilter(initialSignature: speakerWithMic)

        #expect(
            filter.shouldNotifyRouteChange(
                kind: .override,
                newSignature: receiverWithMic,
                isRunning: true,
                isConfiguring: true
            ) == false
        )

        #expect(
            filter.shouldNotifyRouteChange(
                kind: .newDeviceAvailable,
                newSignature: airPodsHFP,
                isRunning: false,
                isConfiguring: false
            ) == false
        )
    }

    @Test("Notifies on real output route changes, device plug/unplug, AirPlay switch, and active mic swap")
    func notifiesOnRealHardwareAndPickerRouteChanges() {
        var filter = AudioRouteChangeFilter(initialSignature: speakerWithMic)

        // User picks Receiver in AVRoutePickerView (.override)
        #expect(
            filter.shouldNotifyRouteChange(
                kind: .override,
                newSignature: receiverWithMic,
                isRunning: true,
                isConfiguring: false
            ) == true
        )

        // Duplicate .override for same Receiver signature is suppressed
        #expect(
            filter.shouldNotifyRouteChange(
                kind: .override,
                newSignature: receiverWithMic,
                isRunning: true,
                isConfiguring: false
            ) == false
        )

        // AirPods connected (.newDeviceAvailable)
        #expect(
            filter.shouldNotifyRouteChange(
                kind: .newDeviceAvailable,
                newSignature: airPodsHFP,
                isRunning: true,
                isConfiguring: false
            ) == true
        )

        // User selects AirPlay speaker which iOS reports via .routeConfigurationChange
        #expect(
            filter.shouldNotifyRouteChange(
                kind: .routeConfigurationChange,
                newSignature: homePodAirPlay,
                isRunning: true,
                isConfiguring: false
            ) == true
        )

        // AirPlay disconnected back to Speaker (.oldDeviceUnavailable)
        #expect(
            filter.shouldNotifyRouteChange(
                kind: .oldDeviceUnavailable,
                newSignature: speakerWithMic,
                isRunning: true,
                isConfiguring: false
            ) == true
        )

        // External USB microphone swapped while output remains Speaker
        let speakerWithUSBMic = AudioRouteSignature(
            inputPortUIDs: ["USB-Audio-Mic"],
            outputPortUIDs: ["Speaker"],
            outputPortTypes: ["Speaker"]
        )
        #expect(
            filter.shouldNotifyRouteChange(
                kind: .routeConfigurationChange,
                newSignature: speakerWithUSBMic,
                isRunning: true,
                isConfiguring: false
            ) == true
        )
    }
}
