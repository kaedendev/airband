import AppKit
import AVFoundation
import Foundation
import QuartzCore

/// Visual-first native AppKit onboarding inspired by Rex.app:
/// - Airy 580x472 transparent-titlebar window (titlebar-only drag) with behind-window vibrancy
/// - Step 1: Hero icon + live animated Call Audio vs High Stereo waveform cards
/// - Step 2: Live Check Your AirPods hardware & Bluetooth HID conflict check (non-blocking)
/// - Step 3: 3 tactile preset tiles with animated Mic Speed / Idle Battery / Sound meters + live caption
/// - Step 4: Blue squircle mic hero + real-time <0.1 s vs ~1.2 s latency race + compact setup rows
/// - Physical CoreAnimation motion (cubic-bezier 0.32,0.72,0,1 + springs), fully gated by Reduce Motion
/// - Completely torn down on close so Airband's idle memory footprint stays ~13 MB.
@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    enum Step: Int, CaseIterable {
        case welcome = 0
        case device = 1
        case preset = 2
        case setup = 3
    }

    private let controller: AirbandController
    private var currentStep: Step = .welcome
    private var selectedPreset: AirbandPreset
    private var onDismiss: (() -> Void)?

    private let contentHost = NSView()
    private var activeStepView: NSView?

    private let backButton = NSButton()
    private let nextButton = NSButton()
    private let dotsView = StepDotsView(count: Step.allCases.count)

    private weak var deviceHeroView: DeviceHeroView?
    private weak var deviceCardView: DeviceCheckCardView?
    private var lastDeviceCheckStatus: DeviceCheckStatus?

    private var presetTiles: [AirbandPreset: PresetTileView] = [:]
    private weak var presetDetailBar: PresetDetailBarView?
    private weak var micBadgeContainer: NSView?
    private weak var launchSwitch: NSSwitch?
    private var keyMonitor: Any?
    private var appActiveObserver: NSObjectProtocol?
    private var controllerObserverID: UUID?

    private static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private static let enterCurve = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    private static let exitCurve = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)

    init(controller: AirbandController, onDismiss: (() -> Void)? = nil) {
        self.controller = controller
        self.selectedPreset = controller.activePreset ?? .balanced
        self.onDismiss = onDismiss

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 472),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Airband"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.level = .normal
        window.center()

        super.init(window: window)
        window.delegate = self

        buildChrome(in: window)
        showStep(.welcome, animated: false, direction: 1)
        installKeyboardHandler()
        installAppActiveObserver()
        controllerObserverID = controller.addStateObserver { [weak self] in
            self?.handleControllerStateChange()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present() {
        guard let window else { return }
        controller.refreshMicrophoneAuthorizationStatus()
        refreshSetupRowControls()
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func setStepForPreview(_ step: Step) {
        showStep(step, animated: false, direction: 1)
    }

    // MARK: - Window Chrome & Floating Footer

    private func buildChrome(in window: NSWindow) {
        let backdrop = NSVisualEffectView(frame: window.contentRect(forFrameRect: window.frame))
        backdrop.material = .underWindowBackground
        backdrop.blendingMode = .behindWindow
        backdrop.state = .followsWindowActiveState
        backdrop.autoresizingMask = [.width, .height]
        window.contentView = backdrop

        contentHost.translatesAutoresizingMaskIntoConstraints = false
        contentHost.wantsLayer = true
        contentHost.layer?.masksToBounds = true
        backdrop.addSubview(contentHost)

        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(footer)

        backButton.title = L10n.text("Back")
        backButton.bezelStyle = .push
        backButton.controlSize = .large
        backButton.target = self
        backButton.action = #selector(goBack)
        backButton.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(backButton)

        dotsView.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(dotsView)

        nextButton.bezelStyle = .push
        nextButton.bezelColor = .controlAccentColor
        nextButton.controlSize = .large
        nextButton.keyEquivalent = "\r"
        nextButton.target = self
        nextButton.action = #selector(goNext)
        nextButton.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(nextButton)

        NSLayoutConstraint.activate([
            contentHost.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: 28),
            contentHost.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
            contentHost.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
            contentHost.bottomAnchor.constraint(equalTo: footer.topAnchor),

            footer.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 66),

            backButton.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 28),
            backButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),

            dotsView.centerXAnchor.constraint(equalTo: footer.centerXAnchor),
            dotsView.centerYAnchor.constraint(equalTo: footer.centerYAnchor),

            nextButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -28),
            nextButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            nextButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 112)
        ])
    }

    // MARK: - Step Navigation & Physical Transitions

    private func showStep(_ step: Step, animated: Bool, direction: CGFloat) {
        currentStep = step
        deviceHeroView = nil
        deviceCardView = nil
        lastDeviceCheckStatus = nil
        presetTiles.removeAll()
        presetDetailBar = nil
        micBadgeContainer = nil
        launchSwitch = nil

        let shouldAnimate = animated && !Self.reduceMotion

        let nextView: NSView
        var onEntered: (() -> Void)?

        switch step {
        case .welcome:
            nextView = makeWelcomeStepView()
        case .device:
            controller.refreshDevices()
            let built = makeDeviceStepView(animated: shouldAnimate)
            nextView = built.root
            onEntered = built.startAmbient
        case .preset:
            nextView = makePresetStepView()
        case .setup:
            let built = makeSetupStepView()
            nextView = built.root
            onEntered = built.animateLatencyRace
        }

        nextView.translatesAutoresizingMaskIntoConstraints = false
        nextView.wantsLayer = true

        let previousView = activeStepView
        contentHost.addSubview(nextView)
        NSLayoutConstraint.activate([
            nextView.topAnchor.constraint(equalTo: contentHost.topAnchor),
            nextView.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            nextView.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            nextView.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor)
        ])
        contentHost.layoutSubtreeIfNeeded()
        activeStepView = nextView

        if shouldAnimate, let previousView {
            previousView.wantsLayer = true

            if let prevLayer = previousView.layer {
                let exitTx = CABasicAnimation(keyPath: "transform.translation.x")
                exitTx.fromValue = 0
                exitTx.toValue = -direction * 28
                exitTx.duration = 0.22
                exitTx.timingFunction = Self.enterCurve

                let exitOpacity = CABasicAnimation(keyPath: "opacity")
                exitOpacity.fromValue = 1
                exitOpacity.toValue = 0
                exitOpacity.duration = 0.16
                exitOpacity.timingFunction = Self.exitCurve

                prevLayer.opacity = 0
                prevLayer.add(exitTx, forKey: "stepExitTx")
                prevLayer.add(exitOpacity, forKey: "stepExitOpacity")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.23) {
                MainActor.assumeIsolated {
                    previousView.removeFromSuperview()
                }
            }

            if let nextLayer = nextView.layer {
                let enterTx = CABasicAnimation(keyPath: "transform.translation.x")
                enterTx.fromValue = direction * 34
                enterTx.toValue = 0
                enterTx.duration = 0.30
                enterTx.timingFunction = Self.enterCurve

                let enterOpacity = CABasicAnimation(keyPath: "opacity")
                enterOpacity.fromValue = 0
                enterOpacity.toValue = 1
                enterOpacity.duration = 0.22
                enterOpacity.timingFunction = Self.enterCurve

                nextLayer.opacity = 1
                nextLayer.add(enterTx, forKey: "stepEnterTx")
                nextLayer.add(enterOpacity, forKey: "stepEnterOpacity")
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                MainActor.assumeIsolated {
                    onEntered?()
                }
            }
        } else {
            previousView?.removeFromSuperview()
            nextView.alphaValue = 1
            if !Self.reduceMotion && animated {
                onEntered?()
            }
        }

        updateFooterControls(animated: shouldAnimate)
    }

    private func updateFooterControls(animated: Bool) {
        let shouldHideBack = (currentStep == .welcome)
        if animated && backButton.isHidden != shouldHideBack {
            if !shouldHideBack {
                backButton.alphaValue = 0
                backButton.isHidden = false
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.18
                    ctx.timingFunction = Self.enterCurve
                    backButton.animator().alphaValue = 1
                }
            } else {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.14
                    backButton.animator().alphaValue = 0
                }, completionHandler: { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.currentStep == .welcome else { return }
                        self.backButton.isHidden = true
                        self.backButton.alphaValue = 1
                    }
                })
            }
        } else {
            backButton.isHidden = shouldHideBack
            backButton.alphaValue = 1
        }

        dotsView.setActiveIndex(currentStep.rawValue, animated: animated)

        switch currentStep {
        case .welcome:
            nextButton.title = L10n.text("Get Started")
        case .device:
            nextButton.title = currentDeviceCheckStatus() == .waiting
                ? L10n.text("Skip for Now")
                : L10n.text("Continue")
        case .preset:
            nextButton.title = L10n.text("Continue")
        case .setup:
            nextButton.title = L10n.text("Start Airband")
        }
    }

    @objc private func goBack() {
        guard let prev = Step(rawValue: currentStep.rawValue - 1) else { return }
        showStep(prev, animated: true, direction: -1)
    }

    @objc private func goNext() {
        if let next = Step(rawValue: currentStep.rawValue + 1) {
            showStep(next, animated: true, direction: 1)
            return
        }
        completeOnboarding()
    }

    private func completeOnboarding() {
        controller.applyPreset(selectedPreset)
        controller.hasCompletedOnboarding = true
        if !controller.isEnabled, controller.selectedHeadset?.canUseStereoHFP == true {
            controller.isEnabled = true
        }
        window?.close()
    }

    // MARK: - Step 1: Welcome (Hero Icon + Call Audio vs High Stereo Frequency Range)

    private func makeWelcomeStepView() -> NSView {
        let container = NSView()

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        let hero = makeAppHeroIcon()
        stack.addArrangedSubview(hero)
        stack.setCustomSpacing(14, after: hero)

        let title = makeCenteredLabel(
            L10n.text("Get Started with Airband"),
            font: .systemFont(ofSize: 23, weight: .bold),
            color: .labelColor,
            maxWidth: 440
        )
        stack.addArrangedSubview(title)
        stack.setCustomSpacing(6, after: title)

        let subtitle = makeCenteredLabel(
            L10n.text("Full 48 kHz stereo on your AirPods, even while the microphone is active."),
            font: .systemFont(ofSize: 13.5, weight: .regular),
            color: .secondaryLabelColor,
            maxWidth: 420
        )
        stack.addArrangedSubview(subtitle)
        stack.setCustomSpacing(22, after: subtitle)

        let visualCompare = AudioQualityComparisonView()
        visualCompare.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(visualCompare)
        stack.setCustomSpacing(16, after: visualCompare)

        let chips = makeChipRow([
            ("speaker.wave.2.fill", L10n.text("Safe volume")),
            ("lock.shield.fill", L10n.text("Sandboxed")),
            ("hand.raised.fill", L10n.text("No recording"))
        ])
        stack.addArrangedSubview(chips)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 34),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -34),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor, constant: -2),
            visualCompare.widthAnchor.constraint(equalTo: stack.widthAnchor),
            visualCompare.heightAnchor.constraint(equalToConstant: 132)
        ])

        return container
    }

    private func makeAppHeroIcon() -> NSView {
        let isPackagedApp = Bundle.main.bundlePath.hasSuffix(".app")
        if isPackagedApp, let appIcon = NSApp.applicationIconImage {
            let iv = NSImageView()
            iv.image = appIcon
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.wantsLayer = true
            iv.shadow = makeHeroShadow()
            NSLayoutConstraint.activate([
                iv.widthAnchor.constraint(equalToConstant: 78),
                iv.heightAnchor.constraint(equalToConstant: 78)
            ])
            return iv
        }
        return HeroSquircleView(
            symbol: "waveform",
            colors: [
                NSColor(srgbRed: 0.14, green: 0.34, blue: 0.92, alpha: 1),
                NSColor(srgbRed: 0.25, green: 0.62, blue: 0.96, alpha: 1)
            ],
            size: 74
        )
    }

    // MARK: - Step 2: Live Device & Compatibility Check

    private func currentDeviceCheckStatus() -> DeviceCheckStatus {
        guard let headset = controller.selectedHeadset ?? controller.headsets.first else {
            return .waiting
        }
        if headset.isBlockedByHID {
            return .blockedByHID(
                name: headset.name,
                isAirPodsMax: headset.isAirPodsMax,
                hidDevices: controller.connectedHIDDevices,
                canFixAccessory: controller.hidBlockerIsLowEnergy
            )
        }
        if headset.canUseStereoHFP {
            return .ready(
                name: headset.name,
                isAirPodsMax: headset.isAirPodsMax,
                isOutputRunning: headset.isOutputRunning
            )
        }
        return .unsupported(name: headset.name)
    }

    private func makeDeviceStepView(animated: Bool) -> (root: NSView, startAmbient: () -> Void) {
        let container = NSView()
        let status = currentDeviceCheckStatus()
        lastDeviceCheckStatus = status

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        let hero = DeviceHeroView(status: status)
        hero.translatesAutoresizingMaskIntoConstraints = false
        deviceHeroView = hero
        stack.addArrangedSubview(hero)
        stack.setCustomSpacing(14, after: hero)

        let title = makeCenteredLabel(
            L10n.text("Check Your AirPods"),
            font: .systemFont(ofSize: 22, weight: .bold),
            color: .labelColor,
            maxWidth: 440
        )
        stack.addArrangedSubview(title)
        stack.setCustomSpacing(6, after: title)

        let subtitle = makeCenteredLabel(
            L10n.text("Connect your AirPods so Airband can verify compatibility and check for Bluetooth conflicts."),
            font: .systemFont(ofSize: 13, weight: .regular),
            color: .secondaryLabelColor,
            maxWidth: 430
        )
        stack.addArrangedSubview(subtitle)
        stack.setCustomSpacing(20, after: subtitle)

        let card = DeviceCheckCardView(status: status)
        card.translatesAutoresizingMaskIntoConstraints = false
        deviceCardView = card
        stack.addArrangedSubview(card)
        stack.setCustomSpacing(14, after: card)

        let footnote = makeCenteredLabel(
            L10n.text("Works with AirPods Pro 2, Pro 3, AirPods 4, and AirPods Max (USB-C)."),
            font: .systemFont(ofSize: 11.5, weight: .regular),
            color: .tertiaryLabelColor,
            maxWidth: 430
        )
        stack.addArrangedSubview(footnote)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 34),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -34),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor, constant: -2),
            card.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        if !Self.reduceMotion && animated {
            DispatchQueue.main.async {
                hero.startAmbientMotionIfNeeded()
            }
        } else if !Self.reduceMotion {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak hero] in
                if hero?.window?.isVisible == true {
                    hero?.startAmbientMotionIfNeeded()
                }
            }
        }

        return (
            container,
            { [weak hero] in hero?.startAmbientMotionIfNeeded() }
        )
    }

    private func handleControllerStateChange() {
        if currentStep == .device {
            let status = currentDeviceCheckStatus()
            guard status != lastDeviceCheckStatus else { return }
            lastDeviceCheckStatus = status
            let animate = !Self.reduceMotion && (window?.isVisible == true)
            deviceHeroView?.apply(status: status, animated: animate)
            deviceCardView?.apply(status: status, animated: animate)
            updateFooterControls(animated: animate)
        } else if currentStep == .setup {
            refreshSetupRowControls()
        }
    }

    // MARK: - Step 3: Visual Preset Tiles (3 Side-by-Side Tiles)

    private func makePresetStepView() -> NSView {
        let container = NSView()

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        let title = makeCenteredLabel(
            L10n.text("Choose Your Mode"),
            font: .systemFont(ofSize: 22, weight: .bold),
            color: .labelColor,
            maxWidth: 440
        )
        stack.addArrangedSubview(title)
        stack.setCustomSpacing(6, after: title)

        let subtitle = makeCenteredLabel(
            L10n.text("Balance instant mic readiness against idle battery life."),
            font: .systemFont(ofSize: 13, weight: .regular),
            color: .secondaryLabelColor,
            maxWidth: 420
        )
        stack.addArrangedSubview(subtitle)
        stack.setCustomSpacing(20, after: subtitle)

        let tilesRow = NSStackView()
        tilesRow.orientation = .horizontal
        tilesRow.alignment = .top
        tilesRow.distribution = .fillEqually
        tilesRow.spacing = 12
        tilesRow.translatesAutoresizingMaskIntoConstraints = false

        for preset in AirbandPreset.allCases {
            let tile = PresetTileView(
                preset: preset,
                isRecommended: preset == .balanced,
                isSelected: preset == selectedPreset
            ) { [weak self] chosen in
                self?.selectPreset(chosen, animated: true)
            }
            presetTiles[preset] = tile
            tilesRow.addArrangedSubview(tile)
        }
        stack.addArrangedSubview(tilesRow)
        stack.setCustomSpacing(16, after: tilesRow)

        let detailBar = PresetDetailBarView(text: selectedPreset.summary)
        presetDetailBar = detailBar
        stack.addArrangedSubview(detailBar)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            tilesRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            detailBar.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        return container
    }

    private func selectPreset(_ preset: AirbandPreset, animated: Bool) {
        guard preset != selectedPreset else { return }
        selectedPreset = preset
        let animate = animated && !Self.reduceMotion
        for (p, tile) in presetTiles {
            tile.setSelected(p == preset, animated: animate)
        }
        presetDetailBar?.setText(preset.summary, animated: animate)
    }

    // MARK: - Step 4: Instant Mic & Setup (Rex Permissions Hero + Real-Time Latency Race)

    private func makeSetupStepView() -> (root: NSView, animateLatencyRace: () -> Void) {
        let container = NSView()

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        let micHero = HeroSquircleView(
            symbol: "mic.fill",
            colors: [
                NSColor(srgbRed: 0.16, green: 0.56, blue: 1.0, alpha: 1),
                NSColor(srgbRed: 0.04, green: 0.36, blue: 0.94, alpha: 1)
            ],
            size: 56
        )
        stack.addArrangedSubview(micHero)
        stack.setCustomSpacing(12, after: micHero)

        let title = makeCenteredLabel(
            L10n.text("Instant Mic"),
            font: .systemFont(ofSize: 22, weight: .bold),
            color: .labelColor,
            maxWidth: 420
        )
        stack.addArrangedSubview(title)
        stack.setCustomSpacing(5, after: title)

        let subtitle = makeCenteredLabel(
            L10n.text("Wake dictation and calls in under 100 ms. No recording and no orange mic dot."),
            font: .systemFont(ofSize: 12.5, weight: .regular),
            color: .secondaryLabelColor,
            maxWidth: 420
        )
        stack.addArrangedSubview(subtitle)
        stack.setCustomSpacing(16, after: subtitle)

        let latencyView = MicLatencyComparisonView()
        latencyView.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(latencyView)
        stack.setCustomSpacing(14, after: latencyView)

        let badgeHost = NSView()
        badgeHost.translatesAutoresizingMaskIntoConstraints = false
        micBadgeContainer = badgeHost

        let loginToggle = NSSwitch()
        loginToggle.controlSize = .small
        loginToggle.state = controller.launchAtLogin ? .on : .off
        loginToggle.target = self
        loginToggle.action = #selector(toggleLaunchAtLogin(_:))
        loginToggle.translatesAutoresizingMaskIntoConstraints = false
        launchSwitch = loginToggle

        let setupCard = makeGroupedCard(rows: [
            makeCompactSetupRow(
                symbol: "mic.fill",
                tint: .controlAccentColor,
                title: L10n.text("Microphone Access"),
                detail: L10n.text("Optional · needed for <100 ms mic startup"),
                trailing: badgeHost
            ),
            makeCompactSetupRow(
                symbol: "power",
                tint: .secondaryLabelColor,
                title: L10n.text("Launch at Login"),
                detail: L10n.text("Start Airband in your menu bar automatically"),
                trailing: loginToggle
            )
        ])
        stack.addArrangedSubview(setupCard)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 34),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -34),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor, constant: -2),
            latencyView.widthAnchor.constraint(equalTo: stack.widthAnchor),
            latencyView.heightAnchor.constraint(equalToConstant: 76),
            setupCard.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        refreshSetupRowControls()
        return (
            container,
            { [weak latencyView] in latencyView?.playLatencyRace() }
        )
    }

    private func refreshSetupRowControls() {
        launchSwitch?.state = controller.launchAtLogin ? .on : .off
        guard let host = micBadgeContainer else { return }
        host.subviews.forEach { $0.removeFromSuperview() }

        let statusView: NSView
        switch controller.micAuthStatus {
        case .authorized:
            let pill = NSStackView()
            pill.orientation = .horizontal
            pill.alignment = .centerY
            pill.spacing = 4
            pill.translatesAutoresizingMaskIntoConstraints = false

            let check = NSImageView()
            check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
            check.contentTintColor = .systemGreen
            pill.addArrangedSubview(check)

            let label = NSTextField(labelWithString: L10n.text("Granted"))
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            label.textColor = .systemGreen
            pill.addArrangedSubview(label)
            statusView = pill

        case .denied, .restricted:
            let btn = NSButton(title: L10n.text("Open Settings"), target: self, action: #selector(openMicSettings))
            btn.bezelStyle = .push
            btn.controlSize = .regular
            btn.translatesAutoresizingMaskIntoConstraints = false
            statusView = btn

        default:
            let btn = NSButton(title: L10n.text("Grant"), target: self, action: #selector(requestMicPermission))
            btn.bezelStyle = .push
            btn.controlSize = .regular
            btn.translatesAutoresizingMaskIntoConstraints = false
            statusView = btn
        }

        host.addSubview(statusView)
        NSLayoutConstraint.activate([
            statusView.topAnchor.constraint(equalTo: host.topAnchor),
            statusView.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            statusView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            statusView.trailingAnchor.constraint(equalTo: host.trailingAnchor)
        ])
    }

    @objc private func requestMicPermission() {
        controller.requestMicrophonePermission()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated {
                self?.controller.refreshMicrophoneAuthorizationStatus()
                self?.refreshSetupRowControls()
            }
        }
    }

    @objc private func openMicSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSSwitch) {
        controller.setLaunchAtLogin(sender.state == .on)
        sender.state = controller.launchAtLogin ? .on : .off
    }

    // MARK: - Helpers

    private func makeHeroShadow() -> NSShadow {
        let s = NSShadow()
        s.shadowBlurRadius = 16
        s.shadowOffset = NSSize(width: 0, height: -5)
        s.shadowColor = NSColor.black.withAlphaComponent(0.28)
        return s
    }

    private func makeCenteredLabel(
        _ text: String,
        font: NSFont,
        color: NSColor,
        maxWidth: CGFloat
    ) -> NSTextField {
        let displayText = Self.keepingUnitsTogether(text)
        let balancedWidth = Self.balancedTextWidth(for: displayText, font: font, maxWidth: maxWidth)
        let label = NSTextField(wrappingLabelWithString: displayText)
        label.font = font
        label.textColor = color
        label.alignment = .center
        label.maximumNumberOfLines = 0
        label.preferredMaxLayoutWidth = balancedWidth
        label.translatesAutoresizingMaskIntoConstraints = false
        label.widthAnchor.constraint(lessThanOrEqualToConstant: balancedWidth).isActive = true
        return label
    }

    /// Prevents line breaks between numbers and short units (e.g. "100 ms", "48 kHz", "15 min", "~1 s").
    static func keepingUnitsTogether(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"(?<=\d) (?=(?:ms|kHz|min|sn|dk|s)\b)"#,
            with: "\u{00A0}",
            options: .regularExpression
        )
    }

    /// Computes a balanced wrap width (equivalent to CSS `text-wrap: balance`) by finding
    /// the narrowest width that preserves the same line count for 2-3 line centered blocks.
    static func balancedTextWidth(for text: String, font: NSFont, maxWidth: CGFloat) -> CGFloat {
        guard maxWidth > 80, !text.isEmpty else { return maxWidth }
        let singleLine = NSTextField(labelWithString: text)
        singleLine.font = font
        let oneLineHeight = ceil(singleLine.fittingSize.height)

        let probe = NSTextField(wrappingLabelWithString: text)
        probe.font = font
        probe.maximumNumberOfLines = 0

        func height(at width: CGFloat) -> CGFloat {
            probe.preferredMaxLayoutWidth = width
            return ceil(probe.fittingSize.height)
        }

        let fullHeight = height(at: maxWidth)
        guard fullHeight > oneLineHeight + 2, fullHeight <= oneLineHeight * 3.5 else {
            return maxWidth
        }

        var low = maxWidth * 0.45
        var high = maxWidth
        for _ in 0..<10 {
            let mid = (low + high) / 2
            if height(at: mid) <= fullHeight + 0.5 {
                high = mid
            } else {
                low = mid
            }
        }
        return min(maxWidth, ceil(high) + 4)
    }

    private func makeChipRow(_ items: [(String, String)]) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false

        for (symbol, text) in items {
            let chip = SurfaceCardView(cornerRadius: 99, subtle: true)
            let inner = NSStackView()
            inner.orientation = .horizontal
            inner.alignment = .centerY
            inner.spacing = 5
            inner.translatesAutoresizingMaskIntoConstraints = false

            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
            icon.contentTintColor = .secondaryLabelColor
            inner.addArrangedSubview(icon)

            let lbl = NSTextField(labelWithString: text)
            lbl.font = .systemFont(ofSize: 11.5, weight: .medium)
            lbl.textColor = .secondaryLabelColor
            inner.addArrangedSubview(lbl)

            chip.addSubview(inner)
            NSLayoutConstraint.activate([
                inner.topAnchor.constraint(equalTo: chip.topAnchor, constant: 5),
                inner.bottomAnchor.constraint(equalTo: chip.bottomAnchor, constant: -5),
                inner.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 10),
                inner.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -10)
            ])
            row.addArrangedSubview(chip)
        }
        return row
    }

    private func makeGroupedCard(rows: [NSView]) -> NSView {
        let card = SurfaceCardView(cornerRadius: 12)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        for (index, row) in rows.enumerated() {
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            if index < rows.count - 1 {
                let sepWrap = NSView()
                sepWrap.translatesAutoresizingMaskIntoConstraints = false
                let sep = NSBox()
                sep.boxType = .separator
                sep.translatesAutoresizingMaskIntoConstraints = false
                sepWrap.addSubview(sep)
                NSLayoutConstraint.activate([
                    sep.leadingAnchor.constraint(equalTo: sepWrap.leadingAnchor, constant: 52),
                    sep.trailingAnchor.constraint(equalTo: sepWrap.trailingAnchor, constant: -14),
                    sep.topAnchor.constraint(equalTo: sepWrap.topAnchor),
                    sep.bottomAnchor.constraint(equalTo: sepWrap.bottomAnchor)
                ])
                stack.addArrangedSubview(sepWrap)
                sepWrap.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor)
        ])
        return card
    }

    private func makeCompactSetupRow(
        symbol: String,
        tint: NSColor,
        title: String,
        detail: String,
        trailing: NSView
    ) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let badge = TintedWellView(tint: tint)
        badge.translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .semibold))
        icon.contentTintColor = tint
        icon.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(icon)
        row.addSubview(badge)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor

        let detailLabel = NSTextField(labelWithString: detail)
        detailLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor

        let textStack = NSStackView(views: [titleLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1.5
        textStack.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(textStack)

        trailing.setContentHuggingPriority(.required, for: .horizontal)
        trailing.setContentCompressionResistancePriority(.required, for: .horizontal)
        row.addSubview(trailing)

        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 14),
            badge.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 28),
            badge.heightAnchor.constraint(equalToConstant: 28),
            icon.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: badge.centerYAnchor),

            textStack.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 11),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -12),
            textStack.topAnchor.constraint(equalTo: row.topAnchor, constant: 10),
            textStack.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -10),

            trailing.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -14),
            trailing.centerYAnchor.constraint(equalTo: row.centerYAnchor)
        ])
        return row
    }

    // MARK: - Keyboard & Lifecycle

    private func installKeyboardHandler() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            switch event.keyCode {
            case 53: // Escape
                window.close()
                return nil
            case 123: // Left arrow (keyboard actions skip slow animations)
                if self.currentStep == .preset,
                   let idx = AirbandPreset.allCases.firstIndex(of: self.selectedPreset),
                   idx > 0 {
                    self.selectPreset(AirbandPreset.allCases[idx - 1], animated: false)
                    return nil
                } else if self.currentStep != .welcome {
                    self.goBack()
                    return nil
                }
            case 124: // Right arrow
                if self.currentStep == .preset,
                   let idx = AirbandPreset.allCases.firstIndex(of: self.selectedPreset),
                   idx < AirbandPreset.allCases.count - 1 {
                    self.selectPreset(AirbandPreset.allCases[idx + 1], animated: false)
                    return nil
                } else if self.currentStep != .setup {
                    self.goNext()
                    return nil
                }
            default:
                break
            }
            return event
        }
    }

    private func installAppActiveObserver() {
        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.controller.refreshMicrophoneAuthorizationStatus()
                if self.currentStep == .device {
                    self.controller.refreshDevices()
                } else if self.currentStep == .setup {
                    self.refreshSetupRowControls()
                }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if let obs = appActiveObserver {
            NotificationCenter.default.removeObserver(obs)
            appActiveObserver = nil
        }
        if let id = controllerObserverID {
            controller.removeStateObserver(id)
            controllerObserverID = nil
        }
        if !controller.hasCompletedOnboarding {
            controller.hasCompletedOnboarding = true
        }
        let dismiss = onDismiss
        onDismiss = nil
        dismiss?()
    }

    deinit {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let obs = appActiveObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }
}

// MARK: - Visual Components

private final class HeroSquircleView: NSView {
    private let colors: [NSColor]
    private let gradientLayer = CAGradientLayer()

    init(symbol: String, colors: [NSColor], size: CGFloat) {
        self.colors = colors
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        layer?.addSublayer(gradientLayer)
        gradientLayer.startPoint = CGPoint(x: 0.2, y: 1.0)
        gradientLayer.endPoint = CGPoint(x: 0.8, y: 0.0)
        gradientLayer.cornerCurve = .continuous

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size * 0.46, weight: .semibold))
        icon.contentTintColor = .white
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)

        let shadow = NSShadow()
        shadow.shadowBlurRadius = 14
        shadow.shadowOffset = NSSize(width: 0, height: -4)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        self.shadow = shadow

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        gradientLayer.frame = bounds
        gradientLayer.cornerRadius = bounds.width * 0.24
    }

    override func updateLayer() {
        gradientLayer.colors = colors.map(\.cgColor)
        gradientLayer.borderWidth = 0.75
        gradientLayer.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
    }
}

/// Step 1 visual: Without Airband (Call Audio) vs With Airband (High Stereo) frequency-range cards.
/// Both curves share the same peak amplitude so the comparison shows frequency range & stereo width, not loudness.
private final class AudioQualityComparisonView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        let row = NSStackView()
        row.orientation = .horizontal
        row.distribution = .fillEqually
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        row.addArrangedSubview(makeSpectrumCard(
            title: L10n.text("Without Airband"),
            badge: L10n.text("Call Audio"),
            caption: L10n.text("Narrow · Mono"),
            fullRange: false
        ))
        row.addArrangedSubview(makeSpectrumCard(
            title: L10n.text("With Airband"),
            badge: L10n.text("High Stereo"),
            caption: L10n.text("Full range · Stereo"),
            fullRange: true
        ))

        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func makeSpectrumCard(
        title: String,
        badge: String,
        caption: String,
        fullRange: Bool
    ) -> NSView {
        let card = SurfaceCardView(cornerRadius: 12, accentTint: fullRange)

        let top = NSStackView()
        top.orientation = .horizontal
        top.alignment = .centerY
        top.translatesAutoresizingMaskIntoConstraints = false

        let titleLbl = NSTextField(labelWithString: title)
        titleLbl.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLbl.textColor = fullRange ? .labelColor : .secondaryLabelColor

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let badgeLbl = NSTextField(labelWithString: badge)
        badgeLbl.font = .systemFont(ofSize: 11, weight: .semibold)
        badgeLbl.textColor = fullRange ? .controlAccentColor : .secondaryLabelColor

        top.addArrangedSubview(titleLbl)
        top.addArrangedSubview(spacer)
        top.addArrangedSubview(badgeLbl)
        card.addSubview(top)

        let spectrum = FrequencySpectrumView(fullRange: fullRange)
        spectrum.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(spectrum)

        let captionLbl = NSTextField(labelWithString: caption)
        captionLbl.font = .systemFont(ofSize: 10.5, weight: .medium)
        captionLbl.textColor = .secondaryLabelColor
        captionLbl.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(captionLbl)

        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            top.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            top.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),

            spectrum.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 10),
            spectrum.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            spectrum.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            spectrum.bottomAnchor.constraint(equalTo: captionLbl.topAnchor, constant: -6),

            captionLbl.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            captionLbl.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -14),
            captionLbl.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10)
        ])
        return card
    }
}

/// Vector frequency-response diagram:
/// - `fullRange == false`: band-limited single mono curve reaching the same peak height, cutting off sharply at ~36% width
///   with a subtle dashed cutoff marker and flat silent upper spectrum.
/// - `fullRange == true`: dual-layered L+R stereo curves spanning 100% of the frequency axis smoothly at the same peak height.
private final class FrequencySpectrumView: NSView {
    private let fullRange: Bool
    private let baselineLayer = CAShapeLayer()
    private let cutoffLayer = CAShapeLayer()
    private let primaryFillGradient = CAGradientLayer()
    private let primaryFillMask = CAShapeLayer()
    private let primaryStrokeLayer = CAShapeLayer()
    private let secondaryFillGradient = CAGradientLayer()
    private let secondaryFillMask = CAShapeLayer()
    private let secondaryStrokeLayer = CAShapeLayer()

    init(fullRange: Bool) {
        self.fullRange = fullRange
        super.init(frame: .zero)
        wantsLayer = true

        baselineLayer.fillColor = nil
        baselineLayer.lineWidth = 1

        cutoffLayer.fillColor = nil
        cutoffLayer.lineWidth = 1
        cutoffLayer.lineDashPattern = [2.5, 3.0]

        primaryFillGradient.startPoint = CGPoint(x: 0.5, y: 1.0)
        primaryFillGradient.endPoint = CGPoint(x: 0.5, y: 0.0)
        primaryFillGradient.mask = primaryFillMask

        primaryStrokeLayer.fillColor = nil
        primaryStrokeLayer.lineWidth = 1.75
        primaryStrokeLayer.lineCap = .round
        primaryStrokeLayer.lineJoin = .round

        secondaryFillGradient.startPoint = CGPoint(x: 0.5, y: 1.0)
        secondaryFillGradient.endPoint = CGPoint(x: 0.5, y: 0.0)
        secondaryFillGradient.mask = secondaryFillMask

        secondaryStrokeLayer.fillColor = nil
        secondaryStrokeLayer.lineWidth = 1.35
        secondaryStrokeLayer.lineCap = .round
        secondaryStrokeLayer.lineJoin = .round

        layer?.addSublayer(baselineLayer)
        if fullRange {
            layer?.addSublayer(secondaryFillGradient)
            layer?.addSublayer(primaryFillGradient)
            layer?.addSublayer(secondaryStrokeLayer)
            layer?.addSublayer(primaryStrokeLayer)
        } else {
            layer?.addSublayer(primaryFillGradient)
            layer?.addSublayer(primaryStrokeLayer)
            layer?.addSublayer(cutoffLayer)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        updateSpectrum()
    }

    override func updateLayer() {
        updateSpectrum()
    }

    private func updateSpectrum() {
        guard bounds.width > 4, bounds.height > 4 else { return }
        let w = bounds.width
        let h = bounds.height
        let baseY: CGFloat = 2
        let plotH = h - baseY - 3
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // Baseline across full horizontal frequency axis
        let basePath = CGMutablePath()
        basePath.move(to: CGPoint(x: 0, y: baseY))
        basePath.addLine(to: CGPoint(x: w, y: baseY))
        baselineLayer.frame = bounds
        baselineLayer.path = basePath
        baselineLayer.strokeColor = (isDark
            ? NSColor.white.withAlphaComponent(0.14)
            : NSColor.black.withAlphaComponent(0.12)
        ).cgColor

        if fullRange {
            // Two subtly offset L + R stereo curves spanning the full spectrum at the same peak height (~0.84)
            let leftSamples: [(CGFloat, CGFloat)] = [
                (0.00, 0.04), (0.06, 0.42), (0.14, 0.78), (0.24, 0.84),
                (0.36, 0.72), (0.48, 0.80), (0.60, 0.74), (0.72, 0.78),
                (0.84, 0.64), (0.93, 0.40), (1.00, 0.04)
            ]
            let rightSamples: [(CGFloat, CGFloat)] = [
                (0.00, 0.03), (0.08, 0.34), (0.18, 0.66), (0.30, 0.80),
                (0.42, 0.78), (0.54, 0.66), (0.66, 0.82), (0.78, 0.70),
                (0.88, 0.54), (0.95, 0.30), (1.00, 0.03)
            ]

            let leftStroke = smoothCurvePath(samples: leftSamples, width: w, baseY: baseY, plotH: plotH, closed: false)
            let leftFill = smoothCurvePath(samples: leftSamples, width: w, baseY: baseY, plotH: plotH, closed: true)
            let rightStroke = smoothCurvePath(samples: rightSamples, width: w, baseY: baseY, plotH: plotH, closed: false)
            let rightFill = smoothCurvePath(samples: rightSamples, width: w, baseY: baseY, plotH: plotH, closed: true)

            primaryFillGradient.frame = bounds
            primaryFillMask.frame = bounds
            primaryFillMask.path = leftFill
            primaryFillGradient.colors = [
                NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.34 : 0.24).cgColor,
                NSColor.controlAccentColor.withAlphaComponent(0.02).cgColor
            ]

            primaryStrokeLayer.frame = bounds
            primaryStrokeLayer.path = leftStroke
            primaryStrokeLayer.strokeColor = NSColor.controlAccentColor.cgColor

            let stereoCyan = NSColor(srgbRed: 0.32, green: 0.76, blue: 1.0, alpha: 1)
            secondaryFillGradient.frame = bounds
            secondaryFillMask.frame = bounds
            secondaryFillMask.path = rightFill
            secondaryFillGradient.colors = [
                stereoCyan.withAlphaComponent(isDark ? 0.20 : 0.14).cgColor,
                stereoCyan.withAlphaComponent(0.01).cgColor
            ]

            secondaryStrokeLayer.frame = bounds
            secondaryStrokeLayer.path = rightStroke
            secondaryStrokeLayer.strokeColor = stereoCyan.withAlphaComponent(isDark ? 0.75 : 0.65).cgColor
        } else {
            // Band-limited Call Audio curve: reaches the SAME peak height (~0.82), then cuts off sharply at ~36% width
            let monoSamples: [(CGFloat, CGFloat)] = [
                (0.00, 0.02), (0.04, 0.08), (0.10, 0.56), (0.18, 0.82),
                (0.26, 0.76), (0.32, 0.54), (0.36, 0.08), (0.39, 0.00)
            ]
            let monoStroke = smoothCurvePath(samples: monoSamples, width: w, baseY: baseY, plotH: plotH, closed: false)
            let monoFill = smoothCurvePath(samples: monoSamples, width: w, baseY: baseY, plotH: plotH, closed: true)

            let muted = NSColor.secondaryLabelColor
            primaryFillGradient.frame = bounds
            primaryFillMask.frame = bounds
            primaryFillMask.path = monoFill
            primaryFillGradient.colors = [
                muted.withAlphaComponent(isDark ? 0.26 : 0.20).cgColor,
                muted.withAlphaComponent(0.02).cgColor
            ]

            primaryStrokeLayer.frame = bounds
            primaryStrokeLayer.path = monoStroke
            primaryStrokeLayer.strokeColor = muted.withAlphaComponent(isDark ? 0.65 : 0.55).cgColor

            // Crisp dashed vertical cutoff line showing the brick-wall ceiling on upper frequencies
            let cutoffX = round(w * 0.37) + 0.5
            let cutPath = CGMutablePath()
            cutPath.move(to: CGPoint(x: cutoffX, y: baseY))
            cutPath.addLine(to: CGPoint(x: cutoffX, y: h - 2))
            cutoffLayer.frame = bounds
            cutoffLayer.path = cutPath
            cutoffLayer.strokeColor = muted.withAlphaComponent(isDark ? 0.34 : 0.28).cgColor
        }

        CATransaction.commit()
    }

    private func smoothCurvePath(
        samples: [(CGFloat, CGFloat)],
        width: CGFloat,
        baseY: CGFloat,
        plotH: CGFloat,
        closed: Bool
    ) -> CGPath {
        let pts = samples.map { CGPoint(x: $0.0 * width, y: baseY + $0.1 * plotH) }
        let path = CGMutablePath()
        guard let first = pts.first else { return path }

        if closed {
            path.move(to: CGPoint(x: first.x, y: baseY))
            path.addLine(to: first)
        } else {
            path.move(to: first)
        }

        for i in 0..<(pts.count - 1) {
            let p0 = i > 0 ? pts[i - 1] : pts[i]
            let p1 = pts[i]
            let p2 = pts[i + 1]
            let p3 = i + 2 < pts.count ? pts[i + 2] : pts[i + 1]

            let cp1 = CGPoint(
                x: p1.x + (p2.x - p0.x) / 6.0,
                y: max(baseY, p1.y + (p2.y - p0.y) / 6.0)
            )
            let cp2 = CGPoint(
                x: p2.x - (p3.x - p1.x) / 6.0,
                y: max(baseY, p2.y - (p3.y - p1.y) / 6.0)
            )
            path.addCurve(to: p2, control1: cp1, control2: cp2)
        }

        if closed, let last = pts.last {
            path.addLine(to: CGPoint(x: last.x, y: baseY))
            path.closeSubpath()
        }
        return path
    }
}

/// Step 3 visual: calm selectable preset tile. Only the centered masked vector checkmark animates on selection.
private final class PresetTileView: NSView {
    let preset: AirbandPreset
    private var isSelected: Bool
    private var isHovered = false
    private let onSelect: (AirbandPreset) -> Void
    private let checkControl: SelectionCheckView
    private var trackingArea: NSTrackingArea?

    private struct Metrics {
        let speed: Int     // 1..5
        let battery: Int   // 1..5
        let sound: Int     // 1..5
        let speedTag: String
        let batteryTag: String
        let soundTag: String
        let tint: NSColor
    }

    private static func metrics(for preset: AirbandPreset) -> Metrics {
        switch preset {
        case .balanced:
            return Metrics(
                speed: 4, battery: 4, sound: 4,
                speedTag: "<100 ms", batteryTag: L10n.text("Good"), soundTag: L10n.text("Auto"),
                tint: .controlAccentColor
            )
        case .alwaysReady:
            return Metrics(
                speed: 5, battery: 3, sound: 3,
                speedTag: "<100 ms", batteryTag: L10n.text("Lower"), soundTag: L10n.text("High Stereo"),
                tint: .systemOrange
            )
        case .batterySaver:
            return Metrics(
                speed: 3, battery: 5, sound: 5,
                speedTag: L10n.text("~1 s first"), batteryTag: L10n.text("Best"), soundTag: L10n.text("Normal Audio"),
                tint: .systemGreen
            )
        }
    }

    init(
        preset: AirbandPreset,
        isRecommended: Bool,
        isSelected: Bool,
        onSelect: @escaping (AirbandPreset) -> Void
    ) {
        self.preset = preset
        self.isSelected = isSelected
        self.onSelect = onSelect
        self.checkControl = SelectionCheckView(isSelected: isSelected)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(preset.title)

        let m = Self.metrics(for: preset)

        let topRow = NSStackView()
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.translatesAutoresizingMaskIntoConstraints = false

        let well = TintedWellView(tint: m.tint)
        well.translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: preset.symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .semibold))
        icon.contentTintColor = m.tint
        icon.translatesAutoresizingMaskIntoConstraints = false
        well.addSubview(icon)
        NSLayoutConstraint.activate([
            well.widthAnchor.constraint(equalToConstant: 32),
            well.heightAnchor.constraint(equalToConstant: 32),
            icon.centerXAnchor.constraint(equalTo: well.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: well.centerYAnchor)
        ])

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        checkControl.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            checkControl.widthAnchor.constraint(equalToConstant: 20),
            checkControl.heightAnchor.constraint(equalToConstant: 20)
        ])

        topRow.addArrangedSubview(well)
        topRow.addArrangedSubview(spacer)
        if isRecommended {
            topRow.addArrangedSubview(PillBadgeView(text: L10n.text("Default")))
            topRow.setCustomSpacing(6, after: topRow.arrangedSubviews.last!)
        }
        topRow.addArrangedSubview(checkControl)

        let titleLbl = NSTextField(labelWithString: preset.title)
        titleLbl.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLbl.textColor = .labelColor

        let taglineLbl = NSTextField(labelWithString: preset.menuSubtitle)
        taglineLbl.font = .systemFont(ofSize: 11, weight: .regular)
        taglineLbl.textColor = .secondaryLabelColor
        taglineLbl.lineBreakMode = .byTruncatingTail

        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false

        let speedRow = makeMeterRow(symbol: "bolt.fill", label: L10n.text("Mic Speed"), value: m.speedTag, level: m.speed, tint: .systemOrange)
        let batteryRow = makeMeterRow(symbol: "battery.100percent", label: L10n.text("Idle Battery"), value: m.batteryTag, level: m.battery, tint: .systemGreen)
        let soundRow = makeMeterRow(symbol: "speaker.wave.2.fill", label: L10n.text("Sound"), value: m.soundTag, level: m.sound, tint: .controlAccentColor)

        let meters = NSStackView(views: [speedRow, batteryRow, soundRow])
        meters.orientation = .vertical
        meters.alignment = .width
        meters.spacing = 9
        meters.translatesAutoresizingMaskIntoConstraints = false
        for sub in meters.arrangedSubviews {
            sub.widthAnchor.constraint(equalTo: meters.widthAnchor).isActive = true
        }

        let main = NSStackView(views: [topRow, titleLbl, taglineLbl, sep, meters])
        main.orientation = .vertical
        main.alignment = .leading
        main.spacing = 0
        main.setCustomSpacing(10, after: topRow)
        main.setCustomSpacing(2, after: titleLbl)
        main.setCustomSpacing(11, after: taglineLbl)
        main.setCustomSpacing(11, after: sep)
        main.translatesAutoresizingMaskIntoConstraints = false
        addSubview(main)

        NSLayoutConstraint.activate([
            main.topAnchor.constraint(equalTo: topAnchor, constant: 13),
            main.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            main.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
            main.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -13),
            topRow.widthAnchor.constraint(equalTo: main.widthAnchor),
            sep.widthAnchor.constraint(equalTo: main.widthAnchor),
            meters.widthAnchor.constraint(equalTo: main.widthAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func makeMeterRow(
        symbol: String,
        label: String,
        value: String,
        level: Int,
        tint: NSColor
    ) -> NSView {
        let wrap = NSStackView()
        wrap.orientation = .vertical
        wrap.alignment = .leading
        wrap.spacing = 4
        wrap.translatesAutoresizingMaskIntoConstraints = false

        let hdr = NSStackView()
        hdr.orientation = .horizontal
        hdr.alignment = .centerY
        hdr.spacing = 4
        hdr.translatesAutoresizingMaskIntoConstraints = false

        let iv = NSImageView()
        iv.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        iv.contentTintColor = .secondaryLabelColor
        hdr.addArrangedSubview(iv)

        let lbl = NSTextField(labelWithString: label)
        lbl.font = .systemFont(ofSize: 10.5, weight: .medium)
        lbl.textColor = .secondaryLabelColor
        hdr.addArrangedSubview(lbl)

        let sp = NSView()
        sp.setContentHuggingPriority(.defaultLow, for: .horizontal)
        hdr.addArrangedSubview(sp)

        let val = NSTextField(labelWithString: value)
        val.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        val.textColor = .labelColor
        hdr.addArrangedSubview(val)

        let seg = SegmentedMeterView(filled: level, total: 5, tint: tint)
        seg.translatesAutoresizingMaskIntoConstraints = false

        wrap.addArrangedSubview(hdr)
        wrap.addArrangedSubview(seg)
        NSLayoutConstraint.activate([
            hdr.widthAnchor.constraint(equalTo: wrap.widthAnchor),
            seg.widthAnchor.constraint(equalTo: wrap.widthAnchor),
            seg.heightAnchor.constraint(equalToConstant: 5)
        ])
        return wrap
    }

    func setSelected(_ selected: Bool, animated: Bool = false) {
        isSelected = selected
        setAccessibilityValue(selected)
        checkControl.setSelected(selected, animated: animated)
        applySurfaceAppearance()
    }

    override func updateLayer() {
        applySurfaceAppearance()
    }

    private func applySurfaceAppearance() {
        guard let layer else { return }
        layer.cornerRadius = 13
        layer.cornerCurve = .continuous
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if isSelected {
            layer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.14 : 0.08).cgColor
            layer.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.78).cgColor
            layer.borderWidth = 1.5
        } else if isHovered {
            layer.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.white.withAlphaComponent(0.86)).cgColor
            layer.borderColor = (isDark ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.14)).cgColor
            layer.borderWidth = 1
        } else {
            layer.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.05) : NSColor.white.withAlphaComponent(0.68)).cgColor
            layer.borderColor = (isDark ? NSColor.white.withAlphaComponent(0.10) : NSColor.black.withAlphaComponent(0.09)).cgColor
            layer.borderWidth = 1
        }
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applySurfaceAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        applySurfaceAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if bounds.contains(loc) {
            onSelect(preset)
        }
    }
}

/// Centered, circularly-masked vector checkmark indicator:
/// - All sublayers use anchorPoint (0.5, 0.5) centered at (bounds.midX, bounds.midY) so scaling never drifts from a corner.
/// - Selection reveals the accent disc from the exact center inside a circular mask, then draws the vector checkmark via strokeEnd.
private final class SelectionCheckView: NSView {
    private var isSelected: Bool
    private let ringLayer = CAShapeLayer()
    private let clipLayer = CALayer()
    private let fillDiscLayer = CALayer()
    private let checkLayer = CAShapeLayer()

    init(isSelected: Bool) {
        self.isSelected = isSelected
        super.init(frame: .zero)
        wantsLayer = true

        ringLayer.fillColor = nil
        ringLayer.lineWidth = 1.25
        ringLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)

        clipLayer.masksToBounds = true
        clipLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)

        fillDiscLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)

        checkLayer.fillColor = nil
        checkLayer.strokeColor = NSColor.white.cgColor
        checkLayer.lineWidth = 1.9
        checkLayer.lineCap = .round
        checkLayer.lineJoin = .round
        checkLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)

        clipLayer.addSublayer(fillDiscLayer)
        clipLayer.addSublayer(checkLayer)
        layer?.addSublayer(ringLayer)
        layer?.addSublayer(clipLayer)

        applyState(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let d = min(bounds.width, bounds.height)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let ringInset: CGFloat = 1.25
        let ringRect = CGRect(x: ringInset, y: ringInset, width: d - ringInset * 2, height: d - ringInset * 2)
        ringLayer.bounds = CGRect(x: 0, y: 0, width: d, height: d)
        ringLayer.position = center
        ringLayer.path = CGPath(ellipseIn: ringRect, transform: nil)

        let discSize = d - 1
        clipLayer.bounds = CGRect(x: 0, y: 0, width: discSize, height: discSize)
        clipLayer.position = center
        clipLayer.cornerRadius = discSize / 2

        let clipCenter = CGPoint(x: discSize / 2, y: discSize / 2)
        fillDiscLayer.bounds = CGRect(x: 0, y: 0, width: discSize, height: discSize)
        fillDiscLayer.position = clipCenter
        fillDiscLayer.cornerRadius = discSize / 2

        checkLayer.bounds = CGRect(x: 0, y: 0, width: discSize, height: discSize)
        checkLayer.position = clipCenter
        let checkPath = CGMutablePath()
        checkPath.move(to: CGPoint(x: discSize * 0.27, y: discSize * 0.50))
        checkPath.addLine(to: CGPoint(x: discSize * 0.43, y: discSize * 0.34))
        checkPath.addLine(to: CGPoint(x: discSize * 0.74, y: discSize * 0.66))
        checkLayer.path = checkPath

        CATransaction.commit()
    }

    override func updateLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ringLayer.strokeColor = NSColor.tertiaryLabelColor.cgColor
        fillDiscLayer.backgroundColor = NSColor.controlAccentColor.cgColor
        CATransaction.commit()
    }

    func setSelected(_ selected: Bool, animated: Bool) {
        guard isSelected != selected else { return }
        isSelected = selected
        applyState(animated: animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func applyState(animated: Bool) {
        fillDiscLayer.removeAllAnimations()
        checkLayer.removeAllAnimations()

        let easeOut = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        if !animated {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fillDiscLayer.transform = isSelected ? CATransform3DIdentity : CATransform3DMakeScale(0.01, 0.01, 1)
            fillDiscLayer.opacity = isSelected ? 1 : 0
            checkLayer.strokeEnd = isSelected ? 1 : 0
            checkLayer.opacity = isSelected ? 1 : 0
            CATransaction.commit()
            return
        }

        let now = CACurrentMediaTime()
        if isSelected {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.01
            scale.toValue = 1.0
            scale.duration = 0.22
            scale.timingFunction = easeOut

            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = 0.0
            fadeIn.toValue = 1.0
            fadeIn.duration = 0.12
            fadeIn.timingFunction = easeOut

            let draw = CABasicAnimation(keyPath: "strokeEnd")
            draw.fromValue = 0.0
            draw.toValue = 1.0
            draw.duration = 0.20
            draw.beginTime = now + 0.06
            draw.timingFunction = easeOut
            draw.fillMode = .backwards

            let checkFade = CABasicAnimation(keyPath: "opacity")
            checkFade.fromValue = 0.0
            checkFade.toValue = 1.0
            checkFade.duration = 0.08
            checkFade.beginTime = now + 0.06
            checkFade.fillMode = .backwards

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fillDiscLayer.transform = CATransform3DIdentity
            fillDiscLayer.opacity = 1
            checkLayer.strokeEnd = 1
            checkLayer.opacity = 1
            CATransaction.commit()

            fillDiscLayer.add(scale, forKey: "discReveal")
            fillDiscLayer.add(fadeIn, forKey: "discFade")
            checkLayer.add(draw, forKey: "checkDraw")
            checkLayer.add(checkFade, forKey: "checkFade")
        } else {
            let retract = CABasicAnimation(keyPath: "strokeEnd")
            retract.fromValue = 1.0
            retract.toValue = 0.0
            retract.duration = 0.10
            retract.timingFunction = easeOut

            let checkOut = CABasicAnimation(keyPath: "opacity")
            checkOut.fromValue = 1.0
            checkOut.toValue = 0.0
            checkOut.duration = 0.10

            let shrink = CABasicAnimation(keyPath: "transform.scale")
            shrink.fromValue = 1.0
            shrink.toValue = 0.01
            shrink.duration = 0.16
            shrink.timingFunction = easeOut

            let discOut = CABasicAnimation(keyPath: "opacity")
            discOut.fromValue = 1.0
            discOut.toValue = 0.0
            discOut.duration = 0.14

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fillDiscLayer.transform = CATransform3DMakeScale(0.01, 0.01, 1)
            fillDiscLayer.opacity = 0
            checkLayer.strokeEnd = 0
            checkLayer.opacity = 0
            CATransaction.commit()

            checkLayer.add(retract, forKey: "checkRetract")
            checkLayer.add(checkOut, forKey: "checkOut")
            fillDiscLayer.add(shrink, forKey: "discShrink")
            fillDiscLayer.add(discOut, forKey: "discOut")
        }
    }
}

/// Mode description box that smoothly animates its height and crossfades text when switching presets,
/// preventing sudden layout jumps between 1-line and 2-line descriptions.
private final class PresetDetailBarView: NSView {
    private static let horizontalInset: CGFloat = 16
    private static let verticalInset: CGFloat = 10

    private var currentLabel: NSTextField
    private var currentLabelWidth: NSLayoutConstraint?
    private weak var outgoingLabel: NSTextField?
    private var heightConstraint: NSLayoutConstraint!
    private var lastMeasuredWidth: CGFloat = 0

    init(text: String) {
        self.currentLabel = Self.makeLabel(text: text)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = true

        heightConstraint = heightAnchor.constraint(equalToConstant: 36)
        heightConstraint.isActive = true

        currentLabelWidth = attach(label: currentLabel)
        updateHeightForCurrentWidth(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let captionFont = NSFont.systemFont(ofSize: 12, weight: .regular)

    private static func makeLabel(text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: OnboardingWindowController.keepingUnitsTogether(text))
        label.font = captionFont
        label.textColor = .secondaryLabelColor
        label.alignment = .center
        label.maximumNumberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    @discardableResult
    private func attach(label: NSTextField) -> NSLayoutConstraint {
        addSubview(label)
        let widthConstraint = label.widthAnchor.constraint(equalToConstant: 492)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            widthConstraint
        ])
        return widthConstraint
    }

    private func measureAndBalance(label: NSTextField, widthConstraint: NSLayoutConstraint?, containerWidth: CGFloat) -> CGFloat {
        let maxInnerW = max(120, containerWidth - Self.horizontalInset * 2)
        let balancedW = OnboardingWindowController.balancedTextWidth(
            for: label.stringValue,
            font: Self.captionFont,
            maxWidth: maxInnerW
        )
        label.preferredMaxLayoutWidth = balancedW
        widthConstraint?.constant = balancedW
        return ceil(label.fittingSize.height) + Self.verticalInset * 2
    }

    private func updateHeightForCurrentWidth(animated: Bool) {
        let w = bounds.width > 0 ? bounds.width : 524
        let targetHeight = measureAndBalance(label: currentLabel, widthConstraint: currentLabelWidth, containerWidth: w)
        if animated {
            heightConstraint.animator().constant = targetHeight
        } else {
            heightConstraint.constant = targetHeight
        }
    }

    override func layout() {
        super.layout()
        if abs(bounds.width - lastMeasuredWidth) > 0.5 && bounds.width > 0 {
            lastMeasuredWidth = bounds.width
            heightConstraint.constant = measureAndBalance(
                label: currentLabel,
                widthConstraint: currentLabelWidth,
                containerWidth: bounds.width
            )
        }
    }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = 10
        layer.cornerCurve = .continuous
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer.backgroundColor = (isDark
            ? NSColor.white.withAlphaComponent(0.035)
            : NSColor.black.withAlphaComponent(0.03)
        ).cgColor
        layer.borderWidth = 1
        layer.borderColor = (isDark
            ? NSColor.white.withAlphaComponent(0.08)
            : NSColor.black.withAlphaComponent(0.07)
        ).cgColor
    }

    func setText(_ text: String, animated: Bool) {
        let displayText = OnboardingWindowController.keepingUnitsTogether(text)
        guard currentLabel.stringValue != displayText else { return }
        outgoingLabel?.removeFromSuperview()
        outgoingLabel = nil

        let w = bounds.width > 0 ? bounds.width : 524
        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if !shouldAnimate {
            currentLabel.stringValue = displayText
            heightConstraint.constant = measureAndBalance(
                label: currentLabel,
                widthConstraint: currentLabelWidth,
                containerWidth: w
            )
            superview?.layoutSubtreeIfNeeded()
            return
        }

        let oldLabel = currentLabel
        let newLabel = Self.makeLabel(text: displayText)
        newLabel.alphaValue = 0
        let newWidthConstraint = attach(label: newLabel)
        currentLabel = newLabel
        currentLabelWidth = newWidthConstraint
        outgoingLabel = oldLabel

        let targetHeight = measureAndBalance(
            label: newLabel,
            widthConstraint: newWidthConstraint,
            containerWidth: w
        )
        layoutSubtreeIfNeeded()

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            ctx.allowsImplicitAnimation = true
            self.heightConstraint.animator().constant = targetHeight
            oldLabel.animator().alphaValue = 0
            newLabel.animator().alphaValue = 1
            self.superview?.layoutSubtreeIfNeeded()
        }, completionHandler: { [weak self, weak oldLabel] in
            MainActor.assumeIsolated {
                oldLabel?.removeFromSuperview()
                if self?.outgoingLabel === oldLabel {
                    self?.outgoingLabel = nil
                }
            }
        })
    }
}

/// 5-segment horizontal pill meter.
private final class SegmentedMeterView: NSView {
    private let filled: Int
    private let total: Int
    private let tint: NSColor
    private var segments: [CALayer] = []

    init(filled: Int, total: Int, tint: NSColor) {
        self.filled = filled
        self.total = total
        self.tint = tint
        super.init(frame: .zero)
        wantsLayer = true
        for _ in 0..<total {
            let seg = CALayer()
            layer?.addSublayer(seg)
            segments.append(seg)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        layoutSegments()
    }

    override func updateLayer() {
        layoutSegments()
    }

    private func layoutSegments() {
        guard total > 0, bounds.width > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let gap: CGFloat = 3.5
        let segW = (bounds.width - gap * CGFloat(total - 1)) / CGFloat(total)
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let emptyColor = isDark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.10)

        for (i, seg) in segments.enumerated() {
            seg.frame = CGRect(x: CGFloat(i) * (segW + gap), y: 0, width: segW, height: bounds.height)
            seg.cornerRadius = bounds.height / 2
            seg.backgroundColor = (i < filled ? tint.withAlphaComponent(0.92) : emptyColor).cgColor
        }
        CATransaction.commit()
    }
}

/// Step 4 visual: real-time horizontal latency race (~1.2 s Standard wake vs <0.1 s Instant Mic).
private final class MicLatencyComparisonView: NSView {
    private let slowBar: ProportionBarView
    private let fastBar: ProportionBarView

    override init(frame frameRect: NSRect) {
        slowBar = ProportionBarView(fraction: 1.0, tint: .secondaryLabelColor, muted: true)
        fastBar = ProportionBarView(fraction: 0.11, tint: .controlAccentColor, muted: false)
        super.init(frame: frameRect)

        let card = SurfaceCardView(cornerRadius: 12, subtle: true)
        addSubview(card)

        let stack = NSStackView(views: [
            makeBarRow(label: L10n.text("Standard wake"), time: "~1.2 s", track: slowBar, muted: true),
            makeBarRow(label: L10n.text("Instant Mic"), time: "<0.1 s", track: fastBar, muted: false)
        ])
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        for v in stack.arrangedSubviews {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: topAnchor),
            card.bottomAnchor.constraint(equalTo: bottomAnchor),
            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(equalTo: trailingAnchor),

            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 13),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -13),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func playLatencyRace() {
        // Real relative timing: Instant Mic snaps in 0.14s while Standard wake visibly crawls 1.15s
        fastBar.animateFill(duration: 0.14, delay: 0.08)
        slowBar.animateFill(duration: 1.15, delay: 0.08)
    }

    private func makeBarRow(label: String, time: String, track: ProportionBarView, muted: Bool) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let lbl = NSTextField(labelWithString: label)
        lbl.font = .systemFont(ofSize: 11.5, weight: muted ? .regular : .semibold)
        lbl.textColor = muted ? .secondaryLabelColor : .labelColor
        lbl.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(lbl)

        track.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(track)

        let val = NSTextField(labelWithString: time)
        val.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        val.textColor = muted ? .secondaryLabelColor : .controlAccentColor
        val.alignment = .right
        val.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(val)

        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 20),

            lbl.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            lbl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            lbl.widthAnchor.constraint(equalToConstant: 102),

            track.leadingAnchor.constraint(equalTo: lbl.trailingAnchor, constant: 10),
            track.trailingAnchor.constraint(equalTo: val.leadingAnchor, constant: -10),
            track.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            track.heightAnchor.constraint(equalToConstant: 8),

            val.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            val.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            val.widthAnchor.constraint(equalToConstant: 48)
        ])
        return row
    }
}

private final class ProportionBarView: NSView {
    private let fraction: CGFloat
    private let tint: NSColor
    private let muted: Bool
    private let fillLayer = CALayer()

    init(fraction: CGFloat, tint: NSColor, muted: Bool) {
        self.fraction = fraction
        self.tint = tint
        self.muted = muted
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        fillLayer.anchorPoint = CGPoint(x: 0, y: 0.5)
        layer?.addSublayer(fillLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        updateBarLayers()
    }

    override func updateLayer() {
        updateBarLayers()
    }

    private func updateBarLayers() {
        guard let layer, bounds.width > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer.cornerRadius = bounds.height / 2
        layer.backgroundColor = (isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.07)).cgColor

        let w = max(bounds.height, bounds.width * fraction)
        fillLayer.bounds = CGRect(x: 0, y: 0, width: w, height: bounds.height)
        fillLayer.position = CGPoint(x: 0, y: bounds.midY)
        fillLayer.cornerRadius = bounds.height / 2
        fillLayer.backgroundColor = (muted ? tint.withAlphaComponent(0.42) : tint).cgColor
        CATransaction.commit()
    }

    func animateFill(duration: TimeInterval, delay: TimeInterval) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let anim = CABasicAnimation(keyPath: "transform.scale.x")
        anim.fromValue = 0.04
        anim.toValue = 1.0
        anim.duration = duration
        anim.beginTime = CACurrentMediaTime() + delay
        anim.timingFunction = muted
            ? CAMediaTimingFunction(name: .linear)
            : CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0.0, 1.0)
        anim.fillMode = .backwards
        fillLayer.add(anim, forKey: "raceFill")
    }
}

/// Hairline-bordered adaptive surface card with safe pill clamping.
private final class SurfaceCardView: NSView {
    private let cornerRadius: CGFloat
    private let subtle: Bool
    private let accentTint: Bool

    init(cornerRadius: CGFloat = 12, subtle: Bool = false, accentTint: Bool = false) {
        self.cornerRadius = cornerRadius
        self.subtle = subtle
        self.accentTint = accentTint
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        updateCornerRadius()
    }

    private func updateCornerRadius() {
        guard let layer else { return }
        let maxR = min(bounds.width, bounds.height) / 2
        let clamped = maxR > 0 ? min(cornerRadius, maxR) : cornerRadius
        layer.cornerRadius = clamped
        layer.cornerCurve = (cornerRadius >= maxR && maxR > 0) ? .circular : .continuous
    }

    override func updateLayer() {
        guard let layer else { return }
        updateCornerRadius()
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        if accentTint {
            layer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.12 : 0.07).cgColor
            layer.borderWidth = 1.25
            layer.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.45).cgColor
        } else if subtle {
            layer.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.035)
                : NSColor.black.withAlphaComponent(0.03)
            ).cgColor
            layer.borderWidth = 1
            layer.borderColor = (isDark
                ? NSColor.white.withAlphaComponent(0.08)
                : NSColor.black.withAlphaComponent(0.07)
            ).cgColor
        } else {
            layer.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.055)
                : NSColor.white.withAlphaComponent(0.68)
            ).cgColor
            layer.borderWidth = 1
            layer.borderColor = (isDark
                ? NSColor.white.withAlphaComponent(0.10)
                : NSColor.black.withAlphaComponent(0.09)
            ).cgColor
        }
    }
}

private final class TintedWellView: NSView {
    private let tint: NSColor

    init(tint: NSColor) {
        self.tint = tint
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = 8
        layer.cornerCurve = .continuous
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer.backgroundColor = tint.withAlphaComponent(isDark ? 0.18 : 0.12).cgColor
    }
}

private final class PillBadgeView: NSView {
    private let tint: NSColor

    init(text: String, tint: NSColor = .controlAccentColor) {
        self.tint = tint
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 9.5, weight: .semibold)
        label.textColor = tint
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = bounds.height / 2
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer.backgroundColor = tint.withAlphaComponent(isDark ? 0.22 : 0.12).cgColor
    }
}

private final class StepDotsView: NSView {
    private var dotViews: [NSView] = []
    private var widthConstraints: [NSLayoutConstraint] = []
    private var activeIndex = 0

    init(count: Int) {
        super.init(frame: .zero)
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        for i in 0..<count {
            let dot = NSView()
            dot.translatesAutoresizingMaskIntoConstraints = false
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 3
            let w = dot.widthAnchor.constraint(equalToConstant: i == 0 ? 18 : 6)
            w.isActive = true
            dot.heightAnchor.constraint(equalToConstant: 6).isActive = true
            dotViews.append(dot)
            widthConstraints.append(w)
            stack.addArrangedSubview(dot)
        }

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])
        refreshColors(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setActiveIndex(_ index: Int, animated: Bool) {
        activeIndex = index
        let apply = {
            for (i, constraint) in self.widthConstraints.enumerated() {
                constraint.constant = (i == index) ? 18 : 6
            }
            self.refreshColors(animated: animated)
            self.layoutSubtreeIfNeeded()
        }
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0.0, 1.0)
                ctx.allowsImplicitAnimation = true
                apply()
            }
        } else {
            apply()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors(animated: false)
    }

    private func refreshColors(animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.20)
        for (i, dot) in dotViews.enumerated() {
            dot.layer?.backgroundColor = (i == activeIndex
                ? NSColor.controlAccentColor
                : NSColor.tertiaryLabelColor
            ).cgColor
        }
        CATransaction.commit()
    }
}

// MARK: - Step 2: Live Device Check Views

private enum DeviceCheckStatus: Equatable {
    case waiting
    case ready(name: String, isAirPodsMax: Bool, isOutputRunning: Bool)
    case blockedByHID(name: String, isAirPodsMax: Bool, hidDevices: [String], canFixAccessory: Bool)
    case unsupported(name: String)

    var heroSymbol: String {
        switch self {
        case .waiting:
            return "airpodspro"
        case .ready(_, let isMax, _), .blockedByHID(_, let isMax, _, _):
            return isMax ? "airpodsmax" : "airpodspro"
        case .unsupported:
            return "headphones"
        }
    }

    var heroColors: [NSColor] {
        switch self {
        case .waiting:
            return [
                NSColor(srgbRed: 0.16, green: 0.56, blue: 1.0, alpha: 1),
                NSColor(srgbRed: 0.04, green: 0.36, blue: 0.94, alpha: 1)
            ]
        case .ready:
            return [
                NSColor(srgbRed: 0.20, green: 0.80, blue: 0.42, alpha: 1),
                NSColor(srgbRed: 0.10, green: 0.62, blue: 0.30, alpha: 1)
            ]
        case .blockedByHID:
            return [
                NSColor(srgbRed: 0.98, green: 0.64, blue: 0.16, alpha: 1),
                NSColor(srgbRed: 0.88, green: 0.44, blue: 0.08, alpha: 1)
            ]
        case .unsupported:
            return [
                NSColor(srgbRed: 0.92, green: 0.36, blue: 0.30, alpha: 1),
                NSColor(srgbRed: 0.74, green: 0.20, blue: 0.18, alpha: 1)
            ]
        }
    }

    var accentColor: NSColor {
        switch self {
        case .waiting: return .controlAccentColor
        case .ready: return .systemGreen
        case .blockedByHID: return .systemOrange
        case .unsupported: return .systemRed
        }
    }
}

private final class DeviceHeroView: NSView {
    private var status: DeviceCheckStatus
    private let pulseLayer = CALayer()
    private let squircleHost = NSView()
    private let gradientLayer = CAGradientLayer()
    private let iconView = NSImageView()
    private var isPulsing = false

    init(status: DeviceCheckStatus) {
        self.status = status
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = false

        pulseLayer.borderWidth = 1.5
        pulseLayer.opacity = 0
        layer?.addSublayer(pulseLayer)

        squircleHost.translatesAutoresizingMaskIntoConstraints = false
        squircleHost.wantsLayer = true
        squircleHost.layer?.addSublayer(gradientLayer)
        gradientLayer.startPoint = CGPoint(x: 0.2, y: 1.0)
        gradientLayer.endPoint = CGPoint(x: 0.8, y: 0.0)
        gradientLayer.cornerCurve = .continuous

        let shadow = NSShadow()
        shadow.shadowBlurRadius = 14
        shadow.shadowOffset = NSSize(width: 0, height: -4)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        squircleHost.shadow = shadow

        iconView.contentTintColor = .white
        iconView.translatesAutoresizingMaskIntoConstraints = false
        squircleHost.addSubview(iconView)
        addSubview(squircleHost)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 64),
            heightAnchor.constraint(equalToConstant: 64),
            squircleHost.leadingAnchor.constraint(equalTo: leadingAnchor),
            squircleHost.trailingAnchor.constraint(equalTo: trailingAnchor),
            squircleHost.topAnchor.constraint(equalTo: topAnchor),
            squircleHost.bottomAnchor.constraint(equalTo: bottomAnchor),
            iconView.centerXAnchor.constraint(equalTo: squircleHost.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: squircleHost.centerYAnchor)
        ])

        apply(status: status, animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = squircleHost.bounds
        gradientLayer.cornerRadius = squircleHost.bounds.width * 0.24
        pulseLayer.bounds = bounds
        pulseLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        pulseLayer.cornerRadius = bounds.width * 0.24
        pulseLayer.cornerCurve = .continuous
        CATransaction.commit()
    }

    override func updateLayer() {
        gradientLayer.colors = status.heroColors.map(\.cgColor)
        gradientLayer.borderWidth = 0.75
        gradientLayer.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        pulseLayer.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.55).cgColor
    }

    func apply(status: DeviceCheckStatus, animated: Bool) {
        self.status = status
        iconView.image = NSImage(systemSymbolName: status.heroSymbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 28, weight: .semibold))
        needsDisplay = true
        updateLayer()

        if status == .waiting {
            if window?.isVisible == true {
                startAmbientMotionIfNeeded()
            }
        } else {
            stopAmbientMotion()
            if animated, let hostLayer = squircleHost.layer {
                let cx = squircleHost.bounds.midX
                let cy = squircleHost.bounds.midY
                var fromT = CATransform3DIdentity
                fromT = CATransform3DTranslate(fromT, cx, cy, 0)
                fromT = CATransform3DScale(fromT, 0.90, 0.90, 1)
                fromT = CATransform3DTranslate(fromT, -cx, -cy, 0)

                let spring = CASpringAnimation(keyPath: "transform")
                spring.fromValue = fromT
                spring.toValue = CATransform3DIdentity
                spring.mass = 0.8
                spring.stiffness = 280
                spring.damping = 18
                spring.duration = spring.settlingDuration
                hostLayer.add(spring, forKey: "deviceReadyPop")
            }
        }
    }

    func startAmbientMotionIfNeeded() {
        guard status == .waiting, !isPulsing, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return
        }
        isPulsing = true
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1.0
        scale.toValue = 1.38

        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0.65
        opacity.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scale, opacity]
        group.duration = 1.8
        group.repeatCount = .infinity
        group.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 0.61, 0.36, 1.0)
        pulseLayer.add(group, forKey: "waitingPulse")
    }

    private func stopAmbientMotion() {
        isPulsing = false
        pulseLayer.removeAllAnimations()
        pulseLayer.opacity = 0
    }
}

private final class DeviceCheckCardView: NSView {
    private var status: DeviceCheckStatus
    private let contentStack = NSStackView()

    init(status: DeviceCheckStatus) {
        self.status = status
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        contentStack.orientation = .vertical
        contentStack.alignment = .width
        contentStack.spacing = 0
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentStack)

        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: bottomAnchor),
            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])

        rebuild(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = 12
        layer.cornerCurve = .continuous
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        switch status {
        case .waiting:
            layer.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.055)
                : NSColor.white.withAlphaComponent(0.68)
            ).cgColor
            layer.borderWidth = 1
            layer.borderColor = (isDark
                ? NSColor.white.withAlphaComponent(0.10)
                : NSColor.black.withAlphaComponent(0.09)
            ).cgColor
        case .ready:
            layer.backgroundColor = NSColor.systemGreen.withAlphaComponent(isDark ? 0.11 : 0.07).cgColor
            layer.borderWidth = 1.25
            layer.borderColor = NSColor.systemGreen.withAlphaComponent(0.45).cgColor
        case .blockedByHID:
            layer.backgroundColor = NSColor.systemOrange.withAlphaComponent(isDark ? 0.12 : 0.08).cgColor
            layer.borderWidth = 1.25
            layer.borderColor = NSColor.systemOrange.withAlphaComponent(0.50).cgColor
        case .unsupported:
            layer.backgroundColor = NSColor.systemRed.withAlphaComponent(isDark ? 0.11 : 0.07).cgColor
            layer.borderWidth = 1.25
            layer.borderColor = NSColor.systemRed.withAlphaComponent(0.45).cgColor
        }
    }

    func apply(status: DeviceCheckStatus, animated: Bool) {
        self.status = status
        rebuild(animated: animated)
        needsDisplay = true
        updateLayer()
    }

    @objc private func showBluetoothAccessoryFix() {
        BluetoothAccessoryFix.present()
    }

    private func rebuild(animated: Bool) {
        for sub in contentStack.arrangedSubviews {
            contentStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }

        let symbol: String
        let headline: String
        let subheadline: String
        let pillText: String
        let detailNote: (symbol: String, text: String, tint: NSColor)?

        switch status {
        case .waiting:
            symbol = "wave.3.right"
            headline = L10n.text("Waiting for AirPods…")
            subheadline = L10n.text("Put on or connect your AirPods in macOS.")
            pillText = L10n.text("Listening")
            detailNote = nil

        case .ready(let name, _, let isOutputRunning):
            symbol = "checkmark.circle.fill"
            headline = name
            subheadline = L10n.text("Ready for 48 kHz High Stereo and Instant Mic.")
            pillText = L10n.text("Ready")
            if isOutputRunning {
                detailNote = (
                    "info.circle.fill",
                    L10n.text("Audio is currently playing. High Stereo activates on the next brief pause."),
                    .secondaryLabelColor
                )
            } else {
                detailNote = (
                    "checkmark.shield.fill",
                    L10n.text("No Bluetooth conflicts detected."),
                    .systemGreen
                )
            }

        case .blockedByHID(let name, _, let hidDevices, _):
            symbol = "exclamationmark.triangle.fill"
            headline = name
            if hidDevices.isEmpty {
                subheadline = L10n.text("Blocked by Bluetooth accessory")
            } else {
                subheadline = L10n.format("Blocked by %@", hidDevices.joined(separator: ", "))
            }
            pillText = L10n.text("Blocked")
            detailNote = (
                "keyboard.fill",
                L10n.text("macOS disables High Stereo while a Bluetooth keyboard, mouse, or controller is connected. Disconnect or wire them to unlock High Stereo."),
                .systemOrange
            )

        case .unsupported(let name):
            symbol = "xmark.circle.fill"
            headline = name
            subheadline = L10n.text("High Stereo not supported")
            pillText = L10n.text("Not Supported")
            detailNote = (
                "info.circle.fill",
                L10n.text("This headset does not report 48 kHz High Stereo support. High Stereo requires AirPods Pro 2, Pro 3, AirPods 4, or AirPods Max (USB-C)."),
                .systemRed
            )
        }

        let headerRow = NSView()
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let badge = TintedWellView(tint: status.accentColor)
        badge.translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .semibold))
        icon.contentTintColor = status.accentColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(icon)
        headerRow.addSubview(badge)

        let titleLbl = NSTextField(labelWithString: headline)
        titleLbl.font = .systemFont(ofSize: 13.5, weight: .semibold)
        titleLbl.textColor = .labelColor
        titleLbl.lineBreakMode = .byTruncatingTail

        let subLbl = NSTextField(wrappingLabelWithString: subheadline)
        subLbl.font = .systemFont(ofSize: 11.5, weight: .regular)
        subLbl.textColor = .secondaryLabelColor

        let textStack = NSStackView(views: [titleLbl, subLbl])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false
        headerRow.addSubview(textStack)

        let pill = PillBadgeView(text: pillText, tint: status.accentColor)
        pill.setContentHuggingPriority(.required, for: .horizontal)
        pill.setContentCompressionResistancePriority(.required, for: .horizontal)
        headerRow.addSubview(pill)

        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor, constant: 14),
            badge.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 34),
            badge.heightAnchor.constraint(equalToConstant: 34),
            icon.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: badge.centerYAnchor),

            textStack.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 12),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: pill.leadingAnchor, constant: -12),
            textStack.topAnchor.constraint(equalTo: headerRow.topAnchor, constant: 13),
            textStack.bottomAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: -13),

            pill.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor, constant: -14),
            pill.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor)
        ])

        contentStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        if let note = detailNote {
            let sepWrap = NSView()
            sepWrap.translatesAutoresizingMaskIntoConstraints = false
            let sep = NSBox()
            sep.boxType = .separator
            sep.translatesAutoresizingMaskIntoConstraints = false
            sepWrap.addSubview(sep)
            NSLayoutConstraint.activate([
                sep.leadingAnchor.constraint(equalTo: sepWrap.leadingAnchor, constant: 14),
                sep.trailingAnchor.constraint(equalTo: sepWrap.trailingAnchor, constant: -14),
                sep.topAnchor.constraint(equalTo: sepWrap.topAnchor),
                sep.bottomAnchor.constraint(equalTo: sepWrap.bottomAnchor),
                sepWrap.heightAnchor.constraint(equalToConstant: 1)
            ])
            contentStack.addArrangedSubview(sepWrap)
            sepWrap.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

            let noteRow = NSView()
            noteRow.translatesAutoresizingMaskIntoConstraints = false

            let noteIcon = NSImageView()
            noteIcon.image = NSImage(systemSymbolName: note.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
            noteIcon.contentTintColor = note.tint
            noteIcon.translatesAutoresizingMaskIntoConstraints = false
            noteRow.addSubview(noteIcon)

            let noteLabel = NSTextField(wrappingLabelWithString: note.text)
            noteLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
            noteLabel.textColor = .secondaryLabelColor
            noteLabel.translatesAutoresizingMaskIntoConstraints = false
            noteRow.addSubview(noteLabel)

            NSLayoutConstraint.activate([
                noteIcon.leadingAnchor.constraint(equalTo: noteRow.leadingAnchor, constant: 16),
                noteIcon.topAnchor.constraint(equalTo: noteRow.topAnchor, constant: 11),
                noteIcon.widthAnchor.constraint(equalToConstant: 15),
                noteIcon.heightAnchor.constraint(equalToConstant: 15),

                noteLabel.leadingAnchor.constraint(equalTo: noteIcon.trailingAnchor, constant: 8),
                noteLabel.trailingAnchor.constraint(equalTo: noteRow.trailingAnchor, constant: -14),
                noteLabel.topAnchor.constraint(equalTo: noteRow.topAnchor, constant: 10),
                noteLabel.bottomAnchor.constraint(equalTo: noteRow.bottomAnchor, constant: -11)
            ])

            contentStack.addArrangedSubview(noteRow)
            noteRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        }

        if case .blockedByHID(_, _, _, canFixAccessory: true) = status {
            let fixRow = NSView()
            fixRow.translatesAutoresizingMaskIntoConstraints = false
            let fixButton = NSButton(
                title: L10n.text("Fix High Stereo for Bluetooth Accessory…"),
                target: self,
                action: #selector(showBluetoothAccessoryFix)
            )
            fixButton.bezelStyle = .push
            fixButton.controlSize = .small
            fixButton.translatesAutoresizingMaskIntoConstraints = false
            fixRow.addSubview(fixButton)
            NSLayoutConstraint.activate([
                fixButton.leadingAnchor.constraint(equalTo: fixRow.leadingAnchor, constant: 39),
                fixButton.topAnchor.constraint(equalTo: fixRow.topAnchor),
                fixButton.bottomAnchor.constraint(equalTo: fixRow.bottomAnchor, constant: -11)
            ])
            contentStack.addArrangedSubview(fixRow)
            fixRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        }

        if animated, let cardLayer = layer {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.45
            fade.toValue = 1.0
            fade.duration = 0.22
            fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0.0, 1.0)
            cardLayer.add(fade, forKey: "deviceStatusSwap")
        }
    }
}
