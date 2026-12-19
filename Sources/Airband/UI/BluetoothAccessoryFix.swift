import AppKit

/// Guided fix for High Stereo blocked by a Bluetooth LE mouse or trackpad.
///
/// bluetoothd keeps LE mice and trackpads (appearance 0x3C2 / 0x3C9, plus Logitech PID 0xBB00/0xBB01)
/// on a 7.5 ms link and reports them to BTAudioHALPlugin as an
/// incompatible HID, which clears `'shal'`. With `move3PPLEMSToLegacyMode` off, it moves them to 15 ms
/// (like LE keyboards) and stops reporting them. The setting is root-owned, bluetoothd reads it only at
/// launch, and a direct plist write leaves cfprefsd serving the old value until it restarts, so the
/// sandboxed app hands the user these commands instead of running anything itself.
enum BluetoothAccessoryFix {
    static let commands = """
        sudo defaults write /Library/Preferences/com.apple.Bluetooth move3PPLEMSToLegacyMode -bool false
        sudo killall cfprefsd
        sudo pkill bluetoothd
        """

    @MainActor
    static func present() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.text("Use High Stereo with Bluetooth Accessories")
        alert.informativeText = L10n.text(
            "macOS gives Bluetooth LE mice and trackpads a fast 7.5 ms link that leaves no room for the stereo microphone, so it turns High Stereo off. These Terminal commands move them to the 15 ms link keyboards already use, so High Stereo works with them connected.\n\nThey report half as often, and Bluetooth devices disconnect for a few seconds while Bluetooth restarts. Run the commands once; the setting survives restarts. To undo, run them again with true instead of false."
        )

        let commandText = NSTextField(wrappingLabelWithString: commands)
        commandText.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        commandText.isSelectable = true
        commandText.preferredMaxLayoutWidth = 460
        commandText.frame = NSRect(origin: .zero, size: commandText.fittingSize)
        alert.accessoryView = commandText

        alert.addButton(withTitle: L10n.text("Copy Commands & Open Terminal"))
        alert.addButton(withTitle: L10n.text("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(commands + "\n", forType: .string)
        NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"),
            configuration: NSWorkspace.OpenConfiguration()
        )
        EventLog.shared.log("Copied Bluetooth accessory fix commands")
    }
}
