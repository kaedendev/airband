import CoreAudio
import XCTest
@testable import Airband

/// Canned IORegistry HID names, so tests never depend on what's connected to this Mac.
final class FakeHIDLister: BluetoothHIDDeviceListing, @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String]?
    private let lowEnergy: Bool
    private var fetches = 0

    init(names: [String]? = [], lowEnergy: Bool = false) {
        self.names = names
        self.lowEnergy = lowEnergy
    }

    var fetchCount: Int { lock.withLock { fetches } }

    func setNames(_ names: [String]?) {
        lock.withLock { self.names = names }
    }

    func connectedHIDDevices() -> BluetoothHIDScan? {
        lock.withLock {
            fetches += 1
            return names.map { BluetoothHIDScan(names: $0, hasLowEnergyDevice: lowEnergy) }
        }
    }

    static func hid(_ names: String...) -> FakeHIDLister {
        FakeHIDLister(names: names)
    }
}

final class BluetoothHeadsetFlagTests: XCTestCase {
    private func headset(
        name: String = "AirPods Pro 3",
        modelUID: String? = nil,
        shsp: Bool,
        shal: Bool?,
        shen: Bool,
        btfo: Bool = true,
        isDefault: Bool = false
    ) -> BluetoothHeadsetDevice {
        BluetoothHeadsetDevice(
            outputDeviceID: 1,
            inputDeviceID: 2,
            name: name,
            outputUID: "\(name):output",
            modelUID: modelUID,
            transportType: kAudioDeviceTransportTypeBluetooth,
            stereoHFPSupported: shsp,
            stereoHFPAllowed: shal,
            stereoHFPEnabled: shen,
            formatSettable: btfo,
            currentProfileRaw: BluetoothAudioProfile.a2dp.rawValue,
            nominalSampleRate: 48_000,
            isOutputRunning: false,
            isInputRunning: false,
            isDefaultOutput: isDefault
        )
    }

    // A Bluetooth keyboard/mouse is connected: BTAudioHALPlugin reports shsp=1, shal=0, shen=0.
    func testHIDBlockedHeadsetIsNotReportedAsUnsupported() {
        let d = headset(shsp: true, shal: false, shen: false)
        XCTAssertTrue(d.isBlockedByHID)
        XCTAssertFalse(d.canUseStereoHFP)
    }

    // shen=0 only means the current HFP codec isn't stereo (e.g. in A2DP); it must not block enabling.
    func testShenZeroDoesNotBlockWhenAllowed() {
        let d = headset(shsp: true, shal: true, shen: false)
        XCTAssertFalse(d.isBlockedByHID)
        XCTAssertTrue(d.canUseStereoHFP)
    }

    // AirPods Max 2 report shsp=1, shal=1 and, unlike AirPods Pro, shen=1 while still in A2DP.
    func testAirPodsMax2FlagsAreUsable() {
        let d = headset(name: "don’s AirPods Max 2", modelUID: "202d 4c", shsp: true, shal: true, shen: true)
        XCTAssertTrue(d.canUseStereoHFP)
        XCTAssertFalse(d.isBlockedByHID)
        XCTAssertTrue(d.isAirPodsMax)
    }

    func testAirPodsMaxDetectionUsesProductIDThenName() {
        // Renamed AirPods Max 2 are still recognized by product ID.
        XCTAssertTrue(headset(name: "Studio Cans", modelUID: "202D 4c", shsp: true, shal: true, shen: true).isAirPodsMax)
        // Unknown or missing model UID falls back to the name.
        XCTAssertTrue(headset(name: "AirPods Max", modelUID: nil, shsp: true, shal: true, shen: true).isAirPodsMax)
        XCTAssertFalse(headset(name: "AirPods Pro 3", modelUID: "2027 4c", shsp: true, shal: true, shen: false).isAirPodsMax)
        XCTAssertFalse(headset(name: "Studio Cans", modelUID: nil, shsp: true, shal: true, shen: false).isAirPodsMax)
    }

    func testHeadsetSymbolMatchesModel() {
        let max = headset(name: "AirPods Max 2", modelUID: "202d 4c", shsp: true, shal: true, shen: true)
        let pro = headset(name: "AirPods Pro 3", shsp: true, shal: true, shen: false)
        XCTAssertEqual(HeadsetSymbol.name(for: max), "airpodsmax")
        XCTAssertEqual(HeadsetSymbol.name(for: pro), "airpodspro")
        XCTAssertEqual(HeadsetSymbol.name(for: nil), "airpodspro")
    }

    func testMissingShalFallsBackToCapabilityFlags() {
        XCTAssertTrue(headset(shsp: true, shal: nil, shen: false).canUseStereoHFP)
        XCTAssertFalse(headset(shsp: true, shal: nil, shen: true).isBlockedByHID)
    }

    func testUnsupportedHeadsetIsNeitherUsableNorHIDBlocked() {
        let d = headset(shsp: false, shal: false, shen: false)
        XCTAssertFalse(d.isBlockedByHID)
        XCTAssertFalse(d.canUseStereoHFP)
        XCTAssertFalse(headset(shsp: true, shal: true, shen: true, btfo: false).canUseStereoHFP)
    }

    func testDiscoveryOrderPutsUsableThenHIDBlockedThenUnsupported() {
        let unsupportedDefault = headset(name: "Beats", shsp: false, shal: nil, shen: false, isDefault: true)
        let blocked = headset(name: "AirPods Max", shsp: true, shal: false, shen: false)
        let usableB = headset(name: "B AirPods", shsp: true, shal: true, shen: false)
        let usableADefault = headset(name: "Z AirPods", shsp: true, shal: true, shen: true, isDefault: true)
        let usableA = headset(name: "A AirPods", shsp: true, shal: true, shen: false)

        let sorted = [unsupportedDefault, blocked, usableB, usableADefault, usableA]
            .sorted(by: BluetoothHeadsetDevice.discoveryOrder)
        XCTAssertEqual(sorted.map(\.name), ["Z AirPods", "A AirPods", "B AirPods", "AirPods Max", "Beats"])
    }

    func testBlockedStateBadge() {
        let state = AirbandModeState.blockedByBluetoothHID(devices: ["Magic Keyboard"])
        XCTAssertEqual(state.badgeText, L10n.text("Blocked by BT HID"))
        XCTAssertFalse(state.isTransitioning)
        XCTAssertFalse(state.isActivelyEngaged)
    }
}

final class BluetoothHIDRecordTests: XCTestCase {
    private func record(_ product: String?, _ transport: String?, page: Int?, usage: Int?) -> HIDDeviceRecord {
        HIDDeviceRecord(product: product, transport: transport, primaryUsagePage: page, primaryUsage: usage)
    }

    func testKeepsConnectedBluetoothInputDevicesDedupedInOrder() {
        let records = [
            record("Kaeden’s Magic Keyboard", "Bluetooth", page: 1, usage: 6),
            record("Kaeden’s Magic Keyboard", "Bluetooth", page: 12, usage: 1), // consumer keys, same device
            record("Kaeden’s Magic Keyboard", "Bluetooth", page: 1, usage: 6),
            record("MX Master 3S", "BluetoothLowEnergy", page: 1, usage: 2),
            record("Magic Trackpad", "Bluetooth", page: 13, usage: 5),
            record("Xbox Wireless Controller", "BluetoothLowEnergy", page: 1, usage: 5),
            record("Arcade Stick", "bluetooth", page: 1, usage: 4),
            record("Pen Tablet", "Bluetooth", page: 1, usage: 1),
            record("Number Pad", "Bluetooth", page: 1, usage: 7),
        ]
        XCTAssertEqual(BluetoothHID.connectedDeviceNames(from: records), [
            "Kaeden’s Magic Keyboard",
            "MX Master 3S",
            "Magic Trackpad",
            "Xbox Wireless Controller",
            "Arcade Stick",
            "Pen Tablet",
            "Number Pad"
        ])
    }

    func testIgnoresNonBluetoothNonInputAndUnnamedDevices() {
        let records = [
            record("Apple Internal Keyboard / Trackpad", "SPI", page: 1, usage: 6),
            record("USB Keyboard", "USB", page: 1, usage: 6),
            record("Kaeden’s AirPods Pro 3", "Bluetooth", page: 12, usage: 1),
            record("Headset Controls", "BluetoothLowEnergy", page: 11, usage: 5),
            record("System Control", "Bluetooth", page: 1, usage: 0x80),
            record(nil, "Bluetooth", page: 1, usage: 6),
            record("  ", "Bluetooth", page: 1, usage: 2),
            record("No Transport", nil, page: 1, usage: 6),
            record("No Page", "Bluetooth", page: nil, usage: 6),
            record("No Usage", "Bluetooth", page: 1, usage: nil),
        ]
        XCTAssertEqual(BluetoothHID.connectedDeviceNames(from: records), [])
    }

    func testRealRegistryLookupSucceeds() {
        // Whatever is connected, the IORegistry query itself must work without a subprocess or prompt.
        XCTAssertNotNil(IORegistryBluetoothHIDLister().connectedHIDDevices())
    }

    // The IORegistry reports "Bluetooth Low Energy"; only an LE blocker can be lifted by the mouse fix.
    func testLowEnergyDetectionCountsOnlyBluetoothLEInputDevices() {
        let classic = [
            record("Magic Keyboard", "Bluetooth", page: 1, usage: 6),
            record("Xbox Wireless Controller", "Bluetooth", page: 1, usage: 5),
            record("Headset Controls", "Bluetooth Low Energy", page: 11, usage: 5), // not an input device
            record("USB Mouse", "USB", page: 1, usage: 2),
        ]
        XCTAssertFalse(BluetoothHID.hasLowEnergyInputDevice(in: classic))
        XCTAssertTrue(BluetoothHID.hasLowEnergyInputDevice(in: classic + [record("MX Master 3", "Bluetooth Low Energy", page: 1, usage: 6)]))
        XCTAssertTrue(BluetoothHID.hasLowEnergyInputDevice(in: [record("MX Master 3S", "BluetoothLowEnergy", page: 1, usage: 2)]))
    }
}

@MainActor
final class BluetoothHIDControllerTests: XCTestCase {
    private var hardware: ScriptedHeadsetHardware!
    private var keeper: RecordingInputKeeper!

    override func setUp() {
        super.setUp()
        hardware = ScriptedHeadsetHardware()
        keeper = RecordingInputKeeper(hardware: hardware)
    }

    private func makeController(
        hidLister: FakeHIDLister,
        hidRefreshInterval: TimeInterval = 60
    ) -> AirbandController {
        let suite = "AirbandHIDTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        var volume = StereoHFPTransitionConfig.default
        volume.fadeOutDuration = 0.01
        volume.fadeOutSteps = 2
        volume.fadeOutMaxDuration = 0.02
        volume.postFadeOutSettle = 0
        volume.entryFadeInDuration = 0.01
        volume.entryFadeInSteps = 2
        volume.entrySettleDelay = 0.05
        volume.volumeSyncInterval = 0.01
        volume.volumeSyncTimeout = 0.1
        volume.rebalanceCheckDelays = []
        var timing = HighStereoTimingConfig.default
        timing.audioPauseRecheckDelay = 0.03
        timing.postEngageRefreshDelays = []

        let controller = AirbandController(
            hardware: hardware,
            inputKeeper: keeper,
            defaults: defaults,
            timing: timing,
            volumeConfig: volume,
            micAuthorization: { .authorized },
            integratesWithSystem: false,
            hidLister: hidLister,
            hidRefreshInterval: hidRefreshInterval
        )
        waitUntil("first device scan") { controller.selectedHeadset != nil }
        return controller
    }

    func testBlockedByHIDThenRecoversAutomaticallyWhenShalReturns() {
        hardware.setStereoHFPAllowed(false)
        hardware.setStereoHFPEnabledFlag(false)
        let lister = FakeHIDLister.hid("Kaeden’s Magic Keyboard")
        let controller = makeController(hidLister: lister)

        controller.isEnabled = true
        waitUntil("reports HID block with device names") {
            controller.state == .blockedByBluetoothHID(devices: ["Kaeden’s Magic Keyboard"])
        }
        XCTAssertEqual(controller.connectedHIDDevices, ["Kaeden’s Magic Keyboard"])
        XCTAssertTrue(controller.selectedHeadset?.isBlockedByHID == true)
        XCTAssertEqual(hardware.btfoWrites, [], "btfo=1 must not be sent while shal=0")

        // Keyboard disconnects: BTAudioHALPlugin flips shal back to 1 and the 'shal' listener rescans.
        hardware.setStereoHFPAllowed(true)
        waitUntil("re-engages at 48 kHz") { controller.state == .activeHighStereo }
        XCTAssertEqual(hardware.btfoWrites, [1])
        XCTAssertEqual(controller.connectedHIDDevices, [])
        XCTAssertFalse(controller.hidBlockerIsLowEnergy)
        XCTAssertEqual(hardware.callsOnMainThread, [])
    }

    func testLowEnergyBlockerOffersAccessoryFixUntilShalReturns() {
        hardware.setStereoHFPAllowed(false)
        let controller = makeController(hidLister: FakeHIDLister(names: ["MX Master 3"], lowEnergy: true))
        waitUntil("LE blocker reported") {
            controller.connectedHIDDevices == ["MX Master 3"] && controller.hidBlockerIsLowEnergy
        }

        hardware.setStereoHFPAllowed(true)
        waitUntil("cleared once shal returns") { !controller.hidBlockerIsLowEnergy }
        XCTAssertEqual(controller.connectedHIDDevices, [])
    }

    func testKeyboardConnectingWhileEngagedReleasesThenReengages() {
        let lister = FakeHIDLister.hid("MX Keys")
        let controller = makeController(hidLister: lister)
        controller.isEnabled = true
        waitUntil("engaged") { controller.state == .activeHighStereo && controller.isKeeperHolding }

        hardware.setStereoHFPAllowed(false)
        waitUntil("blocked and released") {
            controller.state == .blockedByBluetoothHID(devices: ["MX Keys"]) && self.hardware.btfoWrites == [1, 0]
        }
        XCTAssertTrue(controller.isEnabled, "the user's toggle stays on so it can recover")
        XCTAssertFalse(controller.isKeeperHolding)

        // Let the release finish landing in 'tacl' before the keyboard goes away.
        waitUntil("back in A2DP") { self.hardware.profileName == "tacl" }
        hardware.setStereoHFPAllowed(true)
        waitUntil("re-engaged") { controller.state == .activeHighStereo && self.hardware.btfoWrites == [1, 0, 1] }
        XCTAssertFalse(hardware.recordedEvents.contains { $0.contains("ignored") }, "\(hardware.recordedEvents)")
    }

    func testShenZeroWithShalOneEngagesNormally() {
        hardware.setStereoHFPEnabledFlag(false)
        let lister = FakeHIDLister.hid()
        let controller = makeController(hidLister: lister)
        XCTAssertNotEqual(controller.state, .noSupportedDevice)

        controller.isEnabled = true
        waitUntil("engaged") { controller.state == .activeHighStereo }
        XCTAssertEqual(lister.fetchCount, 0, "no HID lookup when nothing is blocked")
    }

    func testBlockedWhileOffStillShowsBlockedState() {
        hardware.setStereoHFPAllowed(false)
        let controller = makeController(hidLister: FakeHIDLister(names: nil))
        waitUntil("blocked with unknown names") { controller.state == .blockedByBluetoothHID(devices: []) }
        XCTAssertFalse(controller.isEnabled)
    }

    func testHIDNameLookupIsCachedAcrossListenerStorms() {
        hardware.setStereoHFPAllowed(false)
        let lister = FakeHIDLister.hid("Magic Mouse")
        let controller = makeController(hidLister: lister, hidRefreshInterval: 60)
        waitUntil("names fetched") { controller.connectedHIDDevices == ["Magic Mouse"] }

        for _ in 0..<20 {
            hardware.fireListeners()
            controller.refreshDevices()
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(lister.fetchCount, 1)
    }
}
