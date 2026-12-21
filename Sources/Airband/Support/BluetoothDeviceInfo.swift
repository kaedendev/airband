import Foundation
import IOKit
import IOKit.hid

/// The IORegistry properties of one `IOHIDDevice` service that matter for `'shal'` blocking.
struct HIDDeviceRecord: Equatable, Sendable {
    var product: String?
    var transport: String?
    var primaryUsagePage: Int?
    var primaryUsage: Int?
}

enum BluetoothHID {
    static let genericDesktopPage = kHIDPage_GenericDesktop
    static let digitizerPage = kHIDPage_Digitizer
    /// Pointer, Mouse, Joystick, GamePad, Keyboard, Keypad.
    static let genericDesktopUsages: Set<Int> = [
        kHIDUsage_GD_Pointer, kHIDUsage_GD_Mouse, kHIDUsage_GD_Joystick,
        kHIDUsage_GD_GamePad, kHIDUsage_GD_Keyboard, kHIDUsage_GD_Keypad
    ]

    /// Keyboards, mice, trackpads and game controllers on a Bluetooth transport: the devices
    /// BTAudioHALPlugin clears `'shal'` for. Names are deduplicated (one keyboard publishes several
    /// `IOHIDDevice` services) in registry order.
    static func connectedDeviceNames(from records: [HIDDeviceRecord]) -> [String] {
        var seen: Set<String> = []
        var names: [String] = []
        for record in records where isBluetoothInputDevice(record) {
            guard let name = record.product?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                continue
            }
            if seen.insert(name).inserted {
                names.append(name)
            }
        }
        return names
    }

    /// Whether any blocking device is on Bluetooth LE. bluetoothd flags an LE device only when it keeps it
    /// on a 7.5 ms interval (mice and trackpads), which the `move3PPLEMSToLegacyMode` setting changes (LE
    /// keyboards and gamepads already get 15 ms). The IORegistry doesn't expose the Bluetooth appearance and
    /// Logitech keyboards publish mouse usages too, so any LE device counts.
    static func hasLowEnergyInputDevice(in records: [HIDDeviceRecord]) -> Bool {
        records.contains { record in
            isBluetoothInputDevice(record)
                && (record.transport ?? "").lowercased().replacingOccurrences(of: " ", with: "").contains("lowenergy")
        }
    }

    static func isBluetoothInputDevice(_ record: HIDDeviceRecord) -> Bool {
        guard let transport = record.transport, transport.lowercased().contains("bluetooth"),
              let page = record.primaryUsagePage else {
            return false
        }
        if page == digitizerPage { return true }
        guard page == genericDesktopPage, let usage = record.primaryUsage else { return false }
        return genericDesktopUsages.contains(usage)
    }
}

/// Connected Bluetooth keyboards, mice, trackpads and controllers.
struct BluetoothHIDScan: Equatable, Sendable {
    var names: [String]
    /// At least one of them is on Bluetooth LE (see `BluetoothHID.hasLowEnergyInputDevice`).
    var hasLowEnergyDevice = false
}

protocol BluetoothHIDDeviceListing: AnyObject, Sendable {
    /// `nil` when the lookup itself failed.
    func connectedHIDDevices() -> BluetoothHIDScan?
}

/// Lists connected Bluetooth HID devices from the IORegistry. No subprocess, no Bluetooth
/// permission prompt, and it works inside the App Sandbox.
final class IORegistryBluetoothHIDLister: BluetoothHIDDeviceListing {
    func connectedHIDDevices() -> BluetoothHIDScan? {
        guard let records = Self.hidDeviceRecords() else { return nil }
        return BluetoothHIDScan(
            names: BluetoothHID.connectedDeviceNames(from: records),
            hasLowEnergyDevice: BluetoothHID.hasLowEnergyInputDevice(in: records)
        )
    }

    static func hidDeviceRecords() -> [HIDDeviceRecord]? {
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOHIDDeviceKey), &iterator)
        guard result == KERN_SUCCESS else {
            EventLog.shared.log("IOHIDDevice lookup failed: \(result)")
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var records: [HIDDeviceRecord] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            records.append(HIDDeviceRecord(
                product: property(service, kIOHIDProductKey) as? String,
                transport: property(service, kIOHIDTransportKey) as? String,
                primaryUsagePage: (property(service, kIOHIDPrimaryUsagePageKey) as? NSNumber)?.intValue,
                primaryUsage: (property(service, kIOHIDPrimaryUsageKey) as? NSNumber)?.intValue
            ))
        }
        return records
    }

    private static func property(_ service: io_service_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
