import AppKit
import XCTest
@testable import Airband

@MainActor
final class StatusBarMenuTests: XCTestCase {
    private var hardware: ScriptedHeadsetHardware!
    private var driver: QuietUserDriver!

    override func setUp() async throws {
        _ = NSApplication.shared
        hardware = ScriptedHeadsetHardware()
        driver = QuietUserDriver()
    }

    func testRowsResizeWhenLinkWarmSubtitleComesAndGoesWhileOpen() {
        let controller = makeController()
        controller.isEnabled = true
        waitUntil("keeper holds the link") { controller.isKeeperHolding }
        let menu = makeMenu(controller)

        whileOpen(menu) { [self] in
            controller.isEnabled = false
            waitUntil("keeper released") { !controller.isKeeperHolding && controller.state == .off }
            runUntilMenuRelayout()
            assertRowsFit("after Link warm subtitle disappears")

            controller.isEnabled = true
            waitUntil("keeper holds again") { controller.isKeeperHolding }
            runUntilMenuRelayout()
            assertRowsFit("after Link warm subtitle returns")
        }
    }

    func testRemoteRouteHidesStaleMicActivityWhileDictationKeepsInputRunning() {
        hardware.setInputRunning(true)
        hardware.setRoutedElsewhere(true)
        let controller = makeController()
        controller.isEnabled = true
        waitUntil("waiting for the other device") { controller.state == .waitingForOtherDevice }
        let menu = makeMenu(controller)

        whileOpen(menu) {
            let labels = menu.items.compactMap(\.view)
                .flatMap { Self.descendants(of: NSTextField.self, in: $0) }.map(\.stringValue)
            XCTAssertTrue(labels.contains(L10n.text("In Use on Another Device")))
            XCTAssertTrue(labels.contains(L10n.text("Waiting for AirPods…")))
            XCTAssertFalse(labels.contains { $0.contains(L10n.text("Mic Active")) || $0.contains(L10n.text("Mic Ready")) })
            XCTAssertFalse(menu.items.contains { $0.subtitle == L10n.text("Link warm") })
        }
    }

    func testHeaderAndDeviceRowsFillMenuAtMinimumWidth() {
        let menu = makeMenu(makeController())

        whileOpen(menu) { [self] in
            assertCustomRowsFillMenu(menu)
            XCTAssertGreaterThanOrEqual(menuScrollView()?.bounds.width ?? 0, 340)
        }
    }

    func testHeaderAndDeviceRowsStretchWhenTheUpdateRowWidensTheMenu() {
        let menu = makeMenu(makeController())
        driver.handleUpdateFound(version: "1.2.0", stage: .notDownloaded, reply: { _ in })

        whileOpen(menu) { [self] in
            XCTAssertGreaterThan(menuScrollView()?.bounds.width ?? 0, 340, "the update row should widen the menu")
            assertCustomRowsFillMenu(menu)
        }
    }

    func testMenuBarIconFitsTheMenuBarInEveryState() throws {
        let controller = makeController()
        let updater = Updater(driver: driver, startSparkle: false)
        let ui = StatusBarMenuController(controller: controller, updater: updater)
        addTeardownBlock { NSStatusBar.system.removeStatusItem(ui.statusItem) }
        let button = try XCTUnwrap(ui.statusItem.button)

        assertIconFits(button, "off")

        controller.isEnabled = true
        waitUntil("48 kHz High Stereo") { controller.state == .activeHighStereo }
        runUntilMenuRelayout()
        assertIconFits(button, "active")

        driver.handleUpdateFound(version: "1.2.0", stage: .notDownloaded, reply: { _ in })
        runUntilMenuRelayout()
        assertIconFits(button, "active with update dot")
    }

    func testStatusBarButtonClearsHighlightAndCanReopenAfterClosing() throws {
        let controller = makeController()
        let ui = StatusBarMenuController(
            controller: controller,
            updater: Updater(driver: driver, startSparkle: false)
        )
        addTeardownBlock { NSStatusBar.system.removeStatusItem(ui.statusItem) }
        let button = try XCTUnwrap(ui.statusItem.button)

        button.highlight(true)
        whileOpen(ui.menu) {
            XCTAssertGreaterThan(ui.menu.items.count, 1)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        XCTAssertFalse(button.isHighlighted)
        XCTAssertEqual(button.state, .off)
        XCTAssertGreaterThanOrEqual(ui.menu.items.count, 1, "closed menu should remain non-empty for reopening")

        // Second open must rebuild cleanly via menuNeedsUpdate / menuWillOpen
        whileOpen(ui.menu) { [self] in
            self.assertCustomRowsFillMenu(ui.menu)
        }
        XCTAssertFalse(button.isHighlighted)
    }

    private func makeController() -> AirbandController {
        let suite = "AirbandMenuTests.\(UUID().uuidString)"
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
            inputKeeper: RecordingInputKeeper(hardware: hardware),
            defaults: defaults,
            timing: timing,
            volumeConfig: volume,
            micAuthorization: { .authorized },
            integratesWithSystem: false
        )
        waitUntil("first device scan") { controller.selectedHeadset != nil }
        return controller
    }

    private func makeMenu(_ controller: AirbandController) -> NSMenu {
        let ui = StatusBarMenuController(
            controller: controller,
            updater: Updater(driver: driver, startSparkle: false)
        )
        addTeardownBlock { NSStatusBar.system.removeStatusItem(ui.statusItem) }
        return ui.menu
    }

    private func whileOpen(_ menu: NSMenu, file: StaticString = #filePath, line: UInt = #line, _ body: @escaping () -> Void) {
        var ran = false
        nonisolated(unsafe) let trackedMenu = menu
        let timer = Timer(timeInterval: 0.2, repeats: false) { _ in
            MainActor.assumeIsolated {
                body()
                ran = true
                trackedMenu.cancelTracking()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        menu.popUp(positioning: nil, at: NSPoint(x: 200, y: 700), in: nil)
        XCTAssertTrue(ran, "menu never opened", file: file, line: line)
    }

    private func runUntilMenuRelayout() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    }

    private func menuScrollView() -> NSScrollView? {
        NSApp.windows.lazy
            .filter(\.isVisible)
            .compactMap { $0.contentView.flatMap { Self.firstDescendant(of: NSScrollView.self, in: $0) } }
            .first
    }

    private func assertRowsFit(_ message: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let scroll = menuScrollView(), let document = scroll.documentView else {
            return XCTFail("open menu not found \(message)", file: file, line: line)
        }
        let clip = scroll.contentView
        XCTAssertLessThanOrEqual(document.frame.height, clip.bounds.height, "rows overflow the menu \(message)", file: file, line: line)

        let labels = Self.descendants(of: NSTextField.self, in: document)
        for label in labels {
            XCTAssertGreaterThanOrEqual(
                label.frame.height, label.intrinsicContentSize.height,
                "\(label.stringValue.debugDescription) is cut off \(message)", file: file, line: line
            )
        }

        let quitTitle = L10n.text("Quit Airband")
        guard let quitLabel = labels.first(where: { $0.stringValue == quitTitle }) else {
            return XCTFail("Quit row not found \(message)", file: file, line: line)
        }
        let quitFrame = quitLabel.convert(quitLabel.bounds, to: clip)
        XCTAssertTrue(clip.bounds.contains(quitFrame), "Quit row clipped \(quitFrame) in \(clip.bounds) \(message)", file: file, line: line)
    }

    private func assertCustomRowsFillMenu(_ menu: NSMenu, file: StaticString = #filePath, line: UInt = #line) {
        let views = menu.items.compactMap(\.view)
        XCTAssertEqual(views.count, 2, "header and device row", file: file, line: line)
        for view in views {
            guard let row = view.superview else {
                XCTFail("\(type(of: view)) not in the open menu", file: file, line: line)
                continue
            }
            XCTAssertEqual(view.frame.width, row.bounds.width, "\(type(of: view)) leaves a gap", file: file, line: line)
        }

        guard let header = views.first, let toggle = Self.firstDescendant(of: NSSwitch.self, in: header), let row = header.superview else {
            return XCTFail("header switch not found", file: file, line: line)
        }
        let toggleFrame = toggle.convert(toggle.bounds, to: row)
        XCTAssertEqual(row.bounds.maxX - toggleFrame.maxX, 14, accuracy: 0.5, "switch hugs the trailing edge", file: file, line: line)
    }

    private func assertIconFits(_ button: NSStatusBarButton, _ state: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let image = button.image else {
            return XCTFail("no icon \(state)", file: file, line: line)
        }
        XCTAssertTrue(image.isTemplate, "icon is a template \(state)", file: file, line: line)
        XCTAssertEqual(image.alignmentRect, NSRect(origin: .zero, size: image.size), "icon aligns by its full canvas \(state)", file: file, line: line)
        button.superview?.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(button.frame.height, NSStatusBar.system.thickness, "button fits the menu bar \(state)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(button.frame.minY, 0, "button fits the menu bar \(state)", file: file, line: line)
    }

    private static func descendants<T: NSView>(of type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { ([$0 as? T].compactMap { $0 }) + descendants(of: type, in: $0) }
    }

    private static func firstDescendant<T: NSView>(of type: T.Type, in view: NSView) -> T? {
        descendants(of: type, in: view).first
    }
}
