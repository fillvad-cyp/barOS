import Cocoa
import ApplicationServices
import ServiceManagement

// MARK: - Observer Box (Swift 6 nonisolated deinit safe)

private final class SettingsObserverBox: @unchecked Sendable {
    var configObserverID: UUID?
    var stateObserverID: UUID?
    var appActiveObserver: NSObjectProtocol?
    var accessibilityGrantObserver: NSObjectProtocol?

    func cleanup() {
        if let id = configObserverID {
            BarConfigStore.shared.removeObserver(id)
            configObserverID = nil
        }
        if let id = stateObserverID {
            BarStateStore.shared.removeStateObserver(id)
            stateObserverID = nil
        }
        if let token = appActiveObserver {
            NotificationCenter.default.removeObserver(token)
            appActiveObserver = nil
        }
        if let token = accessibilityGrantObserver {
            NotificationCenter.default.removeObserver(token)
            accessibilityGrantObserver = nil
        }
    }

    deinit {
        cleanup()
    }
}

// MARK: - Flipped Scroll Document View

@MainActor
private final class FlippedSettingsDocumentView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Interactive Instrument Selector Card

@MainActor
private final class InstrumentCardView: NSView {
    let kind: InstrumentKind
    var onSelect: ((InstrumentKind) -> Void)?

    var isSelected: Bool = false {
        didSet {
            if oldValue != isSelected {
                updateAppearance()
            }
        }
    }

    var isLiveActive: Bool = false {
        didSet {
            if oldValue != isLiveActive {
                updateAppearance()
            }
        }
    }

    private var isPressed: Bool = false
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")

    init(kind: InstrumentKind, title: String, subtitle: String) {
        self.kind = kind
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true

        titleLabel.stringValue = title
        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail

        badgeLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        badgeLabel.alignment = .right
        badgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        badgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        subtitleLabel.stringValue = subtitle
        subtitleLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail

        let topRow = NSStackView(views: [titleLabel, badgeLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.distribution = .fill
        topRow.spacing = 6

        let stack = NSStackView(views: [topRow, subtitleLabel])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2

        addSubview(stack)
        NSLayoutConstraint.activate([
            topRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            subtitleLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10)
        ])

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("InstrumentCardView does not support NSCoder.")
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        updateAppearance()
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let inside = bounds.contains(pt)
        if inside != isPressed {
            isPressed = inside
            updateAppearance()
        }
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let shouldTrigger = isPressed && bounds.contains(pt)
        isPressed = false
        updateAppearance()
        if shouldTrigger {
            onSelect?(kind)
        }
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isLiveActive {
                badgeLabel.stringValue = "● На Touch Bar"
                badgeLabel.textColor = .systemGreen
            } else if isSelected {
                badgeLabel.stringValue = "✓ Выбрано"
                badgeLabel.textColor = .controlAccentColor
            } else {
                badgeLabel.stringValue = ""
                badgeLabel.textColor = .tertiaryLabelColor
            }

            let bgColor: NSColor
            let borderColor: NSColor
            let borderWidth: CGFloat

            if isPressed {
                bgColor = NSColor.controlAccentColor.withAlphaComponent(0.22)
                borderColor = NSColor.controlAccentColor.withAlphaComponent(0.9)
                borderWidth = 1.5
            } else if isLiveActive {
                bgColor = NSColor.systemGreen.withAlphaComponent(0.12)
                borderColor = NSColor.systemGreen.withAlphaComponent(0.75)
                borderWidth = 1.5
            } else if isSelected {
                bgColor = NSColor.controlAccentColor.withAlphaComponent(0.14)
                borderColor = NSColor.controlAccentColor.withAlphaComponent(0.8)
                borderWidth = 1.5
            } else {
                bgColor = NSColor.labelColor.withAlphaComponent(0.04)
                borderColor = NSColor.separatorColor.withAlphaComponent(0.65)
                borderWidth = 1.0
            }

            layer?.backgroundColor = bgColor.cgColor
            layer?.borderColor = borderColor.cgColor
            layer?.borderWidth = borderWidth
        }
    }
}

// MARK: - SettingsWindowController

/// Compact 2-tab native AppKit Settings window for BarOS (`Основные` | `Музыкальные инструменты`).
@MainActor
public final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    public var onClose: (() -> Void)?
    public var onCopyDiagnostics: (() -> Void)?

    private let observers = SettingsObserverBox()
    private var didNotifyClose = false

    private let tabControl = NSSegmentedControl(
        labels: ["Основные", "Музыкальные инструменты"],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private weak var generalScrollViewRef: NSScrollView?
    private weak var instrumentsScrollViewRef: NSScrollView?

    // MARK: - Option Value Tables

    private static let hardwareLayerOptions: [(value: String, title: String)] = [
        ("control", "⌃ Control"),
        ("fn", "Fn")
    ]

    private static let virtualEscOptions: [(value: String, title: String)] = [
        ("auto", "Auto"),
        ("always", "Always"),
        ("never", "Never")
    ]

    private static let instrumentDescriptions: [(kind: InstrumentKind, title: String, subtitle: String)] = [
        (.piano, "🎹 Пианино", "2 октавы (C2–C6), полифония, подсветка гаммы и Autotune"),
        (.drums, "🥁 Барабаны (808/909 + Hold Roll)", "8 мультитач-пэдов; удержание запускает 1/16 BPM-дробь"),
        (.guitar, "🎸 Гитара / Бас (Auto-Key)", "12 пентатонических ладов с авто-подстройкой под тональность трека"),
        (.theremin, "✨ Терменвокс (Autotune Ribbon)", "XY лазерная лента с плавным Autotune-притягиванием в гамму"),
        (.dj, "🎛️ DJ-Пульт (Beat & Key FX)", "8 синхронных пэдов: DROP, RISER, ROLL, CHORD, ARP, STAB, LASER, CLAP")
    ]

    // MARK: - Tab 1 (Основные): Look & Micro-FX

    private let themePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let handyStylePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let microFXModePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let testMicroFXButton = NSButton(title: "🧪 Тест Micro-FX", target: nil, action: nil)
    private let microFXAccessHintLabel = NSTextField(
        labelWithString: "Для реакций на Enter / ⌘-шорткаты нужен доступ Accessibility"
    )

    private let touchRippleCheckbox = NSButton(checkboxWithTitle: "Touch Ripple", target: nil, action: nil)
    private let chargingWaveCheckbox = NSButton(checkboxWithTitle: "Charging Wave", target: nil, action: nil)
    private let audioWaveCheckbox = NSButton(checkboxWithTitle: "Audio Wave", target: nil, action: nil)
    private let appGlintCheckbox = NSButton(checkboxWithTitle: "App Glint", target: nil, action: nil)
    private let layoutFlashCheckbox = NSButton(checkboxWithTitle: "Layout Flash", target: nil, action: nil)

    // MARK: - Tab 1 (Основные): Telemetry

    private let showTempCheckbox = NSButton(checkboxWithTitle: "Temp", target: nil, action: nil)
    private let showWattsCheckbox = NSButton(checkboxWithTitle: "Watts", target: nil, action: nil)
    private let showCPUCheckbox = NSButton(checkboxWithTitle: "CPU%", target: nil, action: nil)
    private let showFanCheckbox = NSButton(checkboxWithTitle: "Fan", target: nil, action: nil)
    private let showGPUCheckbox = NSButton(checkboxWithTitle: "GPU", target: nil, action: nil)
    private let showLayoutCheckbox = NSButton(checkboxWithTitle: "EN/RU", target: nil, action: nil)
    private let showBatteryCheckbox = NSButton(checkboxWithTitle: "Battery", target: nil, action: nil)
    private let showClockCheckbox = NSButton(checkboxWithTitle: "Clock", target: nil, action: nil)
    private let use24HourCheckbox = NSButton(checkboxWithTitle: "24h Clock", target: nil, action: nil)
    private let useFahrenheitCheckbox = NSButton(checkboxWithTitle: "°F", target: nil, action: nil)

    // MARK: - Tab 1 (Основные): System & Permissions

    private let hardwareLayerPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let virtualEscPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let clipboardHistoryCheckbox = NSButton(checkboxWithTitle: "Clipboard History (⌘ Hold)", target: nil, action: nil)
    private let launchAtLoginCheckbox = NSButton(checkboxWithTitle: "Launch at Login", target: nil, action: nil)
    private let launchAtLoginNote = NSTextField(labelWithString: "")

    private let accessibilityStatusLabel = NSTextField(labelWithString: "")
    private let grantAccessibilityButton = NSButton(title: "Grant Accessibility…", target: nil, action: nil)
    private let openConfigButton = NSButton(title: "Open config.json", target: nil, action: nil)
    private let copyDiagnosticsButton = NSButton(title: "Copy Diagnostics", target: nil, action: nil)
    private let diagnosticsFeedbackLabel = NSTextField(labelWithString: "")

    // MARK: - Tab 2 (Музыкальные инструменты)

    private var instrumentCards: [InstrumentKind: InstrumentCardView] = [:]
    private let jamSyncCheckbox = NSButton(
        checkboxWithTitle: "Авто-синхронизация с музыкой (BPM & Тональность)",
        target: nil,
        action: nil
    )
    private let jamAutoTuneCheckbox = NSButton(
        checkboxWithTitle: "Autotune / В тональность трека",
        target: nil,
        action: nil
    )
    private let jamBeatQuantizeCheckbox = NSButton(
        checkboxWithTitle: "Подстройка в бит (Beat Quantize & Drum Rolls)",
        target: nil,
        action: nil
    )
    private let jamStatusLabel = NSTextField(labelWithString: "")
    private let jamKeyPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let jamScaleModeControl = NSSegmentedControl(
        labels: ["Minor", "Major"],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let pianoPatchPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let drumKitPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let guitarTonePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let thereminTonePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let showInstrumentButtonCheckbox = NSButton(
        checkboxWithTitle: "Показывать кнопку инструментов на Touch Bar",
        target: nil,
        action: nil
    )
    private let toggleInstrumentModeButton = NSButton(title: "Открыть на Touch Bar", target: nil, action: nil)
    private let instrumentLiveStatusLabel = NSTextField(labelWithString: "")
    private var lastSyncedInstrumentUIKey: String = ""

    // MARK: - Init

    public init(
        onCopyDiagnostics: (() -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.onCopyDiagnostics = onCopyDiagnostics
        self.onClose = onClose

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "BarOS Settings"
        window.minSize = NSSize(width: 450, height: 440)
        window.maxSize = NSSize(width: 560, height: 760)
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self

        buildContentView()
        syncFromConfig(BarConfigStore.shared.current)
        syncInstrumentLiveState()
        refreshSystemStatus()
        registerObservers()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("SettingsWindowController does not support NSCoder.")
    }

    // MARK: - Presentation

    public func showSettings() {
        didNotifyClose = false
        syncFromConfig(BarConfigStore.shared.current)
        syncInstrumentLiveState()
        refreshSystemStatus()
        scrollActiveTabToTop()
        guard let window else { return }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func selectInstrumentsTab() {
        tabControl.selectedSegment = 1
        applySelectedTab()
        scrollActiveTabToTop()
    }

    // MARK: - NSWindowDelegate

    public func windowWillClose(_ notification: Notification) {
        observers.cleanup()
        guard !didNotifyClose else { return }
        didNotifyClose = true
        let callback = onClose
        onClose = nil
        callback?()
    }

    // MARK: - Observers

    private func registerObservers() {
        observers.configObserverID = BarConfigStore.shared.addObserver { [weak self] cfg in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.syncFromConfig(cfg)
                    self?.syncInstrumentLiveState()
                }
            }
        }
        observers.stateObserverID = BarStateStore.shared.addStateObserver { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.syncInstrumentLiveState()
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.syncInstrumentLiveState()
                    }
                }
            }
        }
        observers.appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshSystemStatus()
                self?.syncInstrumentLiveState()
            }
        }
        observers.accessibilityGrantObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("BarOSAccessibilityDidGrant"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshSystemStatus()
            }
        }
    }

    // MARK: - 2-Tab Layout

    private func buildContentView() {
        guard let contentView = window?.contentView else { return }

        // Sleek centered top segmented switcher
        tabControl.translatesAutoresizingMaskIntoConstraints = false
        tabControl.segmentStyle = .rounded
        tabControl.controlSize = .regular
        tabControl.selectedSegment = 0
        tabControl.target = self
        tabControl.action = #selector(tabChanged(_:))

        let topDivider = makeDivider()
        topDivider.translatesAutoresizingMaskIntoConstraints = false

        let generalScroll = makeTabScrollView(sections: [
            buildLookAndMicroFXSection(),
            makeDivider(),
            buildTelemetrySection(),
            makeDivider(),
            buildSystemSection()
        ], sectionSpacing: 12)
        generalScrollViewRef = generalScroll

        let instrumentsScroll = makeTabScrollView(sections: [
            buildInstrumentSelectorSection(),
            makeDivider(),
            buildJamSyncSection(),
            makeDivider(),
            buildInstrumentSoundsSection(),
            makeDivider(),
            buildInstrumentControlsSection()
        ], sectionSpacing: 10)
        instrumentsScrollViewRef = instrumentsScroll

        contentView.addSubview(tabControl)
        contentView.addSubview(topDivider)
        contentView.addSubview(generalScroll)
        contentView.addSubview(instrumentsScroll)

        NSLayoutConstraint.activate([
            tabControl.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            tabControl.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            tabControl.leadingAnchor.constraint(greaterThanOrEqualTo: contentView.leadingAnchor, constant: 16),
            tabControl.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -16),

            topDivider.topAnchor.constraint(equalTo: tabControl.bottomAnchor, constant: 10),
            topDivider.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

            generalScroll.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            generalScroll.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            generalScroll.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            generalScroll.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            instrumentsScroll.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            instrumentsScroll.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            instrumentsScroll.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            instrumentsScroll.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])

        applySelectedTab()
        scrollActiveTabToTop()
    }

    private func makeTabScrollView(sections: [NSView], sectionSpacing: CGFloat) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true

        let docView = FlippedSettingsDocumentView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = docView

        let mainStack = NSStackView(views: sections)
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = sectionSpacing

        docView.addSubview(mainStack)

        NSLayoutConstraint.activate([
            docView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            docView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),

            mainStack.topAnchor.constraint(equalTo: docView.topAnchor, constant: 12),
            mainStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor, constant: 16),
            mainStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor, constant: -16),
            mainStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor, constant: -14)
        ])

        for view in sections {
            view.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true
        }

        return scrollView
    }

    private func applySelectedTab() {
        let isInstruments = (tabControl.selectedSegment == 1)
        generalScrollViewRef?.isHidden = isInstruments
        instrumentsScrollViewRef?.isHidden = !isInstruments
    }

    private func scrollActiveTabToTop() {
        let activeScroll = (tabControl.selectedSegment == 1) ? instrumentsScrollViewRef : generalScrollViewRef
        guard let scrollView = activeScroll else { return }
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    // MARK: - Tab 1 Sections (Основные)

    private func buildLookAndMicroFXSection() -> NSView {
        themePopup.removeAllItems()
        for theme in BarTheme.allCases {
            themePopup.addItem(withTitle: theme.displayName)
        }
        configurePopup(themePopup, action: #selector(lookAndFXChanged))

        handyStylePopup.removeAllItems()
        for style in HandyDisplayStyle.allCases {
            handyStylePopup.addItem(withTitle: style.displayName)
        }
        configurePopup(handyStylePopup, action: #selector(lookAndFXChanged))

        microFXModePopup.removeAllItems()
        for mode in MicroFXMode.allCases {
            microFXModePopup.addItem(withTitle: mode.displayName)
        }
        configurePopup(microFXModePopup, action: #selector(lookAndFXChanged))
        microFXModePopup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        microFXModePopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        microFXModePopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 148).isActive = true

        configureActionButton(testMicroFXButton, action: #selector(testMicroFXClicked))
        testMicroFXButton.setContentHuggingPriority(.required, for: .horizontal)
        testMicroFXButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let microFXRow = NSStackView(views: [microFXModePopup, testMicroFXButton])
        microFXRow.orientation = .horizontal
        microFXRow.alignment = .centerY
        microFXRow.spacing = 6

        microFXAccessHintLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        microFXAccessHintLabel.textColor = .systemOrange
        microFXAccessHintLabel.lineBreakMode = .byWordWrapping
        microFXAccessHintLabel.maximumNumberOfLines = 2
        microFXAccessHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        microFXAccessHintLabel.isHidden = AXIsProcessTrusted()

        let fxCheckboxes = [
            touchRippleCheckbox, chargingWaveCheckbox,
            audioWaveCheckbox, appGlintCheckbox,
            layoutFlashCheckbox
        ]
        for cb in fxCheckboxes {
            configureCheckbox(cb, action: #selector(lookAndFXChanged))
        }

        let formGrid = makeFormGrid(
            rows: [
                ("Theme:", themePopup),
                ("Handy Style:", handyStylePopup),
                ("Micro-FX Mode:", microFXRow)
            ],
            minLabelWidth: 96,
            minPopupWidth: 240
        )

        let checksGrid = makeTwoColumnCheckGrid([
            [touchRippleCheckbox, chargingWaveCheckbox],
            [audioWaveCheckbox, appGlintCheckbox],
            [layoutFlashCheckbox, NSGridCell.emptyContentView]
        ])

        let stack = makeVStack([
            makeSectionHeader("Look & Micro-FX"),
            formGrid,
            microFXAccessHintLabel,
            checksGrid
        ], spacing: 8)
        formGrid.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        microFXAccessHintLabel.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
        return stack
    }

    private func buildTelemetrySection() -> NSView {
        let checkboxes = [
            showTempCheckbox, showWattsCheckbox,
            showCPUCheckbox, showFanCheckbox,
            showGPUCheckbox, showLayoutCheckbox,
            showBatteryCheckbox, showClockCheckbox,
            use24HourCheckbox, useFahrenheitCheckbox
        ]
        for cb in checkboxes {
            configureCheckbox(cb, action: #selector(telemetryChanged))
        }

        let grid = makeTwoColumnCheckGrid([
            [showTempCheckbox, showWattsCheckbox],
            [showCPUCheckbox, showFanCheckbox],
            [showGPUCheckbox, showLayoutCheckbox],
            [showBatteryCheckbox, showClockCheckbox],
            [use24HourCheckbox, useFahrenheitCheckbox]
        ])

        return makeVStack([makeSectionHeader("Telemetry"), grid], spacing: 8)
    }

    private func buildSystemSection() -> NSView {
        populatePopup(hardwareLayerPopup, options: Self.hardwareLayerOptions, action: #selector(systemConfigChanged))
        populatePopup(virtualEscPopup, options: Self.virtualEscOptions, action: #selector(systemConfigChanged))

        configureCheckbox(clipboardHistoryCheckbox, action: #selector(systemConfigChanged))
        configureCheckbox(launchAtLoginCheckbox, action: #selector(launchAtLoginToggled))

        launchAtLoginNote.font = NSFont.systemFont(ofSize: 10.5)
        launchAtLoginNote.textColor = .secondaryLabelColor
        launchAtLoginNote.lineBreakMode = .byTruncatingTail
        launchAtLoginNote.isHidden = true

        let systemGrid = makeFormGrid(
            rows: [
                ("HW Layer Key:", hardwareLayerPopup),
                ("Virtual esc:", virtualEscPopup)
            ],
            minLabelWidth: 96,
            minPopupWidth: 240
        )

        let togglesGrid = makeTwoColumnCheckGrid([
            [clipboardHistoryCheckbox, launchAtLoginCheckbox]
        ])

        let accessTitle = NSTextField(labelWithString: "Accessibility:")
        accessTitle.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        accessTitle.textColor = .secondaryLabelColor

        accessibilityStatusLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        configureActionButton(grantAccessibilityButton, action: #selector(grantAccessibilityClicked))

        let accessSpacer = NSView()
        accessSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let accessRow = NSStackView(views: [accessTitle, accessibilityStatusLabel, accessSpacer, grantAccessibilityButton])
        accessRow.orientation = .horizontal
        accessRow.alignment = .centerY
        accessRow.spacing = 6

        configureActionButton(openConfigButton, action: #selector(openConfigFileClicked))
        configureActionButton(copyDiagnosticsButton, action: #selector(copyDiagnosticsClicked))

        diagnosticsFeedbackLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        diagnosticsFeedbackLabel.textColor = .systemGreen
        diagnosticsFeedbackLabel.stringValue = ""

        let actionsRow = NSStackView(views: [openConfigButton, copyDiagnosticsButton, diagnosticsFeedbackLabel])
        actionsRow.orientation = .horizontal
        actionsRow.alignment = .centerY
        actionsRow.spacing = 8

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.4.0"
        let model = TouchBarSessionController.detectHardwareModel()
        let footerText = model.isEmpty ? "BarOS v\(version)" : "BarOS v\(version) · \(model)"
        let footer = NSTextField(labelWithString: footerText)
        footer.font = NSFont.systemFont(ofSize: 10.5)
        footer.textColor = .tertiaryLabelColor

        let stack = makeVStack([
            makeSectionHeader("System & Permissions"),
            systemGrid,
            togglesGrid,
            launchAtLoginNote,
            accessRow,
            actionsRow,
            footer
        ], spacing: 8)

        systemGrid.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        accessRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    // MARK: - Tab 2 Sections (Музыкальные инструменты)

    private func buildInstrumentSelectorSection() -> NSView {
        instrumentCards.removeAll()
        var cardViews: [NSView] = []

        for spec in Self.instrumentDescriptions {
            let card = InstrumentCardView(
                kind: spec.kind,
                title: spec.title,
                subtitle: spec.subtitle
            )
            card.onSelect = { [weak self] kind in
                self?.handleInstrumentCardSelected(kind)
            }
            instrumentCards[spec.kind] = card
            cardViews.append(card)
        }

        let cardsStack = makeVStack(cardViews, spacing: 6)
        let stack = makeVStack([makeSectionHeader("Выбор инструмента"), cardsStack], spacing: 8)
        cardsStack.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        for card in cardViews {
            card.widthAnchor.constraint(equalTo: cardsStack.widthAnchor).isActive = true
        }
        return stack
    }

    private func buildJamSyncSection() -> NSView {
        configureCheckbox(jamSyncCheckbox, action: #selector(jamSettingsChanged))
        configureCheckbox(jamAutoTuneCheckbox, action: #selector(jamSettingsChanged))
        configureCheckbox(jamBeatQuantizeCheckbox, action: #selector(jamSettingsChanged))

        jamStatusLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        jamStatusLabel.textColor = .secondaryLabelColor
        jamStatusLabel.lineBreakMode = .byTruncatingTail

        jamKeyPopup.removeAllItems()
        for pitchName in JamSyncState.pitchClassNames {
            jamKeyPopup.addItem(withTitle: pitchName)
        }
        configurePopup(jamKeyPopup, action: #selector(jamSettingsChanged))
        jamKeyPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 62).isActive = true

        jamScaleModeControl.controlSize = .small
        jamScaleModeControl.segmentStyle = .rounded
        jamScaleModeControl.selectedSegment = 0
        jamScaleModeControl.target = self
        jamScaleModeControl.action = #selector(jamSettingsChanged)

        let keyTitle = NSTextField(labelWithString: "Тональность:")
        keyTitle.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        keyTitle.textColor = .secondaryLabelColor
        keyTitle.setContentHuggingPriority(.required, for: .horizontal)

        let keySpacer = NSView()
        keySpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let manualKeyRow = NSStackView(views: [keyTitle, jamKeyPopup, jamScaleModeControl, keySpacer])
        manualKeyRow.orientation = .horizontal
        manualKeyRow.alignment = .centerY
        manualKeyRow.spacing = 6

        let checksStack = makeVStack([
            jamSyncCheckbox,
            jamAutoTuneCheckbox,
            jamBeatQuantizeCheckbox
        ], spacing: 5)

        let statusAndKeyStack = makeVStack([jamStatusLabel, manualKeyRow], spacing: 6)
        manualKeyRow.widthAnchor.constraint(equalTo: statusAndKeyStack.widthAnchor).isActive = true

        let stack = makeVStack([
            makeSectionHeader("🎧 DJ Jam Sync (Яндекс Музыка / Spotify / Web)"),
            checksStack,
            statusAndKeyStack
        ], spacing: 8)
        statusAndKeyStack.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    private func buildInstrumentSoundsSection() -> NSView {
        pianoPatchPopup.removeAllItems()
        for patch in PianoPatch.allCases {
            pianoPatchPopup.addItem(withTitle: patch.displayName)
        }
        configurePopup(pianoPatchPopup, action: #selector(instrumentSettingsChanged))

        drumKitPopup.removeAllItems()
        for kit in DrumKit.allCases {
            drumKitPopup.addItem(withTitle: kit.displayName)
        }
        configurePopup(drumKitPopup, action: #selector(instrumentSettingsChanged))

        guitarTonePopup.removeAllItems()
        for tone in GuitarTone.allCases {
            guitarTonePopup.addItem(withTitle: tone.displayName)
        }
        configurePopup(guitarTonePopup, action: #selector(instrumentSettingsChanged))

        thereminTonePopup.removeAllItems()
        for tone in ThereminTone.allCases {
            thereminTonePopup.addItem(withTitle: tone.displayName)
        }
        configurePopup(thereminTonePopup, action: #selector(instrumentSettingsChanged))

        let formGrid = makeFormGrid(
            rows: [
                ("Пианино (тембр):", pianoPatchPopup),
                ("Барабаны (кит):", drumKitPopup),
                ("Гитара (режим):", guitarTonePopup),
                ("Терменвокс (тембр):", thereminTonePopup)
            ],
            minLabelWidth: 132,
            minPopupWidth: 210
        )

        let stack = makeVStack([makeSectionHeader("Тембры и наборы"), formGrid], spacing: 8)
        formGrid.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    private func buildInstrumentControlsSection() -> NSView {
        configureCheckbox(showInstrumentButtonCheckbox, action: #selector(instrumentSettingsChanged))

        toggleInstrumentModeButton.bezelStyle = .rounded
        toggleInstrumentModeButton.controlSize = .regular
        toggleInstrumentModeButton.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        toggleInstrumentModeButton.target = self
        toggleInstrumentModeButton.action = #selector(toggleInstrumentModeClicked)

        instrumentLiveStatusLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        instrumentLiveStatusLabel.textColor = .secondaryLabelColor
        instrumentLiveStatusLabel.lineBreakMode = .byTruncatingTail

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let actionRow = NSStackView(views: [toggleInstrumentModeButton, spacer, instrumentLiveStatusLabel])
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 8

        let stack = makeVStack([showInstrumentButtonCheckbox, actionRow], spacing: 10)
        actionRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    // MARK: - Layout Helpers

    private func configurePopup(_ popup: NSPopUpButton, action: Selector) {
        popup.controlSize = .small
        popup.font = NSFont.systemFont(ofSize: 12)
        popup.target = self
        popup.action = action
    }

    private func populatePopup(_ popup: NSPopUpButton, options: [(value: String, title: String)], action: Selector) {
        popup.removeAllItems()
        for opt in options {
            popup.addItem(withTitle: opt.title)
        }
        configurePopup(popup, action: action)
    }

    private func configureCheckbox(_ checkbox: NSButton, action: Selector) {
        checkbox.controlSize = .small
        checkbox.font = NSFont.systemFont(ofSize: 12)
        checkbox.target = self
        checkbox.action = action
    }

    private func configureActionButton(_ button: NSButton, action: Selector) {
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        button.target = self
        button.action = action
    }

    private func makeFormGrid(
        rows: [(String, NSView)],
        minLabelWidth: CGFloat = 96,
        minPopupWidth: CGFloat = 240
    ) -> NSGridView {
        var gridRows: [[NSView]] = []
        for (labelText, control) in rows {
            let label = NSTextField(labelWithString: labelText)
            label.font = NSFont.systemFont(ofSize: 12, weight: .regular)
            label.textColor = .secondaryLabelColor
            label.alignment = .right
            label.setContentHuggingPriority(.required, for: .horizontal)
            label.widthAnchor.constraint(greaterThanOrEqualToConstant: minLabelWidth).isActive = true
            if let popup = control as? NSPopUpButton {
                popup.setContentHuggingPriority(.defaultLow, for: .horizontal)
                popup.widthAnchor.constraint(greaterThanOrEqualToConstant: minPopupWidth).isActive = true
            }
            gridRows.append([label, control])
        }
        let grid = NSGridView(views: gridRows)
        grid.rowSpacing = 6
        grid.columnSpacing = 10
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        return grid
    }

    private func makeTwoColumnCheckGrid(_ rows: [[NSView]]) -> NSGridView {
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 5
        grid.columnSpacing = 16
        grid.xPlacement = .leading
        if grid.numberOfColumns >= 2 {
            grid.column(at: 0).width = 190
        }
        return grid
    }

    private func makeSectionHeader(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .labelColor
        return label
    }

    private func makeDivider() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    private func makeVStack(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }

    // MARK: - Config & Live State Sync

    private func syncFromConfig(_ cfg: BarConfigData) {
        if let themeIdx = BarTheme.allCases.firstIndex(of: cfg.theme) {
            themePopup.selectItem(at: themeIdx)
        }
        if let styleIdx = HandyDisplayStyle.allCases.firstIndex(of: cfg.handyDisplayStyle) {
            handyStylePopup.selectItem(at: styleIdx)
        }
        if let fxIdx = MicroFXMode.allCases.firstIndex(of: cfg.microFXMode) {
            microFXModePopup.selectItem(at: fxIdx)
        }

        touchRippleCheckbox.state = cfg.enableTouchRipple ? .on : .off
        chargingWaveCheckbox.state = cfg.enableChargingWave ? .on : .off
        audioWaveCheckbox.state = cfg.enableAudioWave ? .on : .off
        appGlintCheckbox.state = cfg.enableAppGlint ? .on : .off
        layoutFlashCheckbox.state = cfg.enableLayoutFlash ? .on : .off

        showTempCheckbox.state = cfg.telemetry.showTemp ? .on : .off
        showWattsCheckbox.state = cfg.telemetry.showWatts ? .on : .off
        showCPUCheckbox.state = cfg.telemetry.showCPU ? .on : .off
        showFanCheckbox.state = cfg.telemetry.showFan ? .on : .off
        showGPUCheckbox.state = cfg.telemetry.showGPU ? .on : .off
        showLayoutCheckbox.state = cfg.telemetry.showLayout ? .on : .off
        showBatteryCheckbox.state = cfg.telemetry.showBattery ? .on : .off
        showClockCheckbox.state = cfg.telemetry.showClock ? .on : .off
        use24HourCheckbox.state = cfg.use24HourClock ? .on : .off
        useFahrenheitCheckbox.state = cfg.useFahrenheit ? .on : .off

        selectPopup(hardwareLayerPopup, options: Self.hardwareLayerOptions, value: cfg.hardwareLayerModifier)
        selectPopup(virtualEscPopup, options: Self.virtualEscOptions, value: cfg.virtualEscMode)
        clipboardHistoryCheckbox.state = cfg.clipboardHistoryEnabled ? .on : .off

        // Musical Instruments & DJ Jam Sync tab
        jamSyncCheckbox.state = cfg.jamSyncEnabled ? .on : .off
        jamAutoTuneCheckbox.state = cfg.jamAutoTuneEnabled ? .on : .off
        jamBeatQuantizeCheckbox.state = cfg.jamBeatQuantizeEnabled ? .on : .off
        let clampedRoot = ((cfg.jamManualRoot % 12) + 12) % 12
        if clampedRoot < jamKeyPopup.numberOfItems {
            jamKeyPopup.selectItem(at: clampedRoot)
        }
        jamScaleModeControl.selectedSegment = cfg.jamManualIsMinor ? 0 : 1

        if let patchIdx = PianoPatch.allCases.firstIndex(of: cfg.pianoPatch) {
            pianoPatchPopup.selectItem(at: patchIdx)
        }
        if let kitIdx = DrumKit.allCases.firstIndex(of: cfg.drumKit) {
            drumKitPopup.selectItem(at: kitIdx)
        }
        if let guitarIdx = GuitarTone.allCases.firstIndex(of: cfg.guitarTone) {
            guitarTonePopup.selectItem(at: guitarIdx)
        }
        if let thereminIdx = ThereminTone.allCases.firstIndex(of: cfg.thereminTone) {
            thereminTonePopup.selectItem(at: thereminIdx)
        }
        showInstrumentButtonCheckbox.state = cfg.showInstrumentButton ? .on : .off
    }

    private func syncInstrumentLiveState(force: Bool = false) {
        let inst = BarStateStore.shared.state.instrument
        let jam = inst.jam
        let roundedBPM = Int(jam.bpm.rounded())
        let selected = inst.isActive ? inst.kind : BarConfigStore.shared.current.selectedInstrument
        let uiKey = "\(inst.isActive)|\(selected.rawValue)|\(inst.kind.rawValue)|\(inst.activeToneShortLabel)|\(jam.syncEnabled)|\(jam.autoTuneEnabled)|\(jam.beatQuantizeEnabled)|\(jam.audioTapActive)|\(jam.musicDetected)|\(roundedBPM)|\(jam.keyRoot)|\(jam.isMinor)"
        if !force && uiKey == lastSyncedInstrumentUIKey {
            return
        }
        lastSyncedInstrumentUIKey = uiKey

        for (kind, card) in instrumentCards {
            card.isSelected = (kind == selected)
            card.isLiveActive = inst.isActive && (kind == inst.kind)
        }

        jamSyncCheckbox.state = jam.syncEnabled ? .on : .off
        jamAutoTuneCheckbox.state = jam.autoTuneEnabled ? .on : .off
        jamBeatQuantizeCheckbox.state = jam.beatQuantizeEnabled ? .on : .off

        if jam.musicDetected {
            jamStatusLabel.stringValue = "● Слушаю трек · \(roundedBPM) BPM · \(jam.keyDisplayName)"
            jamStatusLabel.textColor = .systemGreen
        } else if jam.audioTapActive && jam.syncEnabled {
            jamStatusLabel.stringValue = "● Аудиопоток активен · \(roundedBPM) BPM · \(jam.keyDisplayName)"
            jamStatusLabel.textColor = .controlAccentColor
        } else {
            jamStatusLabel.stringValue = "Ручной режим · \(roundedBPM) BPM · \(jam.keyDisplayName)"
            jamStatusLabel.textColor = .secondaryLabelColor
        }

        let manualKeyEditable = !jam.audioTapActive
        jamKeyPopup.isEnabled = manualKeyEditable
        jamScaleModeControl.isEnabled = manualKeyEditable

        if inst.isActive {
            toggleInstrumentModeButton.title = "Выключить режим"
            toggleInstrumentModeButton.bezelColor = nil
            instrumentLiveStatusLabel.stringValue = "● Активно: \(inst.kind.emoji) \(inst.kind.shortLabel) (\(inst.activeToneShortLabel))"
            instrumentLiveStatusLabel.textColor = .systemGreen
        } else {
            toggleInstrumentModeButton.title = "Открыть на Touch Bar"
            toggleInstrumentModeButton.bezelColor = .controlAccentColor
            instrumentLiveStatusLabel.stringValue = "0.0% CPU в простое"
            instrumentLiveStatusLabel.textColor = .secondaryLabelColor
        }
    }

    private func selectPopup(_ popup: NSPopUpButton, options: [(value: String, title: String)], value: String) {
        let lower = value.lowercased()
        let idx = options.firstIndex { $0.value == lower } ?? 0
        popup.selectItem(at: idx)
    }

    private func refreshSystemStatus() {
        switch SMAppService.mainApp.status {
        case .enabled:
            launchAtLoginCheckbox.state = .on
            launchAtLoginNote.stringValue = ""
            launchAtLoginNote.isHidden = true
        case .requiresApproval:
            launchAtLoginCheckbox.state = .off
            launchAtLoginNote.stringValue = "Approve BarOS in System Settings → General → Login Items."
            launchAtLoginNote.isHidden = false
        case .notRegistered:
            launchAtLoginCheckbox.state = .off
            launchAtLoginNote.stringValue = ""
            launchAtLoginNote.isHidden = true
        case .notFound:
            launchAtLoginCheckbox.state = .off
            launchAtLoginNote.stringValue = "Install BarOS.app in /Applications to enable Launch at Login."
            launchAtLoginNote.isHidden = false
        @unknown default:
            launchAtLoginCheckbox.state = .off
            launchAtLoginNote.stringValue = ""
            launchAtLoginNote.isHidden = true
        }

        let trusted = AXIsProcessTrusted()
        microFXAccessHintLabel.isHidden = trusted
        if trusted {
            accessibilityStatusLabel.stringValue = "● Granted"
            accessibilityStatusLabel.textColor = .systemGreen
            grantAccessibilityButton.title = "Accessibility Settings…"
        } else {
            accessibilityStatusLabel.stringValue = "● Not Granted"
            accessibilityStatusLabel.textColor = .systemOrange
            grantAccessibilityButton.title = "Grant Accessibility…"
        }
    }

    // MARK: - Actions

    @objc private func tabChanged(_ sender: NSSegmentedControl) {
        applySelectedTab()
        scrollActiveTabToTop()
        if sender.selectedSegment == 1 {
            syncInstrumentLiveState()
        }
    }

    private func handleInstrumentCardSelected(_ kind: InstrumentKind) {
        let isActive = BarStateStore.shared.state.instrument.isActive
        if isActive {
            BarStateStore.shared.systemDelegate?.selectInstrument(kind)
        }
        if BarConfigStore.shared.current.selectedInstrument != kind {
            BarConfigStore.shared.update { cfg in
                cfg.selectedInstrument = kind
            }
        }
        syncInstrumentLiveState()
    }

    @objc private func instrumentSettingsChanged() {
        let selectedPatch = PianoPatch.allCases.indices.contains(pianoPatchPopup.indexOfSelectedItem)
            ? PianoPatch.allCases[pianoPatchPopup.indexOfSelectedItem]
            : .electricPiano
        let selectedKit = DrumKit.allCases.indices.contains(drumKitPopup.indexOfSelectedItem)
            ? DrumKit.allCases[drumKitPopup.indexOfSelectedItem]
            : .kit808
        let selectedGuitar = GuitarTone.allCases.indices.contains(guitarTonePopup.indexOfSelectedItem)
            ? GuitarTone.allCases[guitarTonePopup.indexOfSelectedItem]
            : .acoustic
        let selectedTheremin = ThereminTone.allCases.indices.contains(thereminTonePopup.indexOfSelectedItem)
            ? ThereminTone.allCases[thereminTonePopup.indexOfSelectedItem]
            : .pad
        let showBtn = (showInstrumentButtonCheckbox.state == .on)

        BarConfigStore.shared.update { cfg in
            cfg.pianoPatch = selectedPatch
            cfg.drumKit = selectedKit
            cfg.guitarTone = selectedGuitar
            cfg.thereminTone = selectedTheremin
            cfg.showInstrumentButton = showBtn
        }
        syncInstrumentLiveState()
    }

    @objc private func toggleInstrumentModeClicked() {
        if BarStateStore.shared.state.instrument.isActive {
            BarStateStore.shared.systemDelegate?.exitInstrumentMode()
        } else {
            let selected = BarConfigStore.shared.current.selectedInstrument
            NotificationCenter.default.post(
                name: Notification.Name("BarOSOpenInstrumentMode"),
                object: selected.rawValue
            )
        }
        syncInstrumentLiveState()
    }

    @objc private func jamSettingsChanged() {
        let syncOn = (jamSyncCheckbox.state == .on)
        let autoTuneOn = (jamAutoTuneCheckbox.state == .on)
        let beatQuantOn = (jamBeatQuantizeCheckbox.state == .on)
        let rootIdx = max(0, min(11, jamKeyPopup.indexOfSelectedItem))
        let isMinor = (jamScaleModeControl.selectedSegment != 1)

        BarConfigStore.shared.update { cfg in
            cfg.jamSyncEnabled = syncOn
            cfg.jamAutoTuneEnabled = autoTuneOn
            cfg.jamBeatQuantizeEnabled = beatQuantOn
            cfg.jamManualRoot = rootIdx
            cfg.jamManualIsMinor = isMinor
        }
        syncInstrumentLiveState(force: true)
    }

    @objc private func testMicroFXClicked() {
        if BarStateStore.shared.state.instrument.isActive {
            BarStateStore.shared.systemDelegate?.exitInstrumentMode()
        }
        BarStateStore.shared.emitFX(.enterWave, x: 0.86, width: 0.10, duration: 0.50)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) {
            BarStateStore.shared.emitFX(.saveGlint, x: 0.50, width: 0.10, accentHex: "#22C55E", duration: 0.46)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.56) {
            BarStateStore.shared.emitFX(.copyIn, x: 0.50, width: 0.10, accentHex: "#A855F7", duration: 0.48)
        }
    }

    @objc private func lookAndFXChanged() {
        let selectedTheme = BarTheme.allCases.indices.contains(themePopup.indexOfSelectedItem)
            ? BarTheme.allCases[themePopup.indexOfSelectedItem]
            : .cyberCyan
        let selectedStyle = HandyDisplayStyle.allCases.indices.contains(handyStylePopup.indexOfSelectedItem)
            ? HandyDisplayStyle.allCases[handyStylePopup.indexOfSelectedItem]
            : .split
        let selectedFXMode = MicroFXMode.allCases.indices.contains(microFXModePopup.indexOfSelectedItem)
            ? MicroFXMode.allCases[microFXModePopup.indexOfSelectedItem]
            : .shortcutsAndEnter

        let ripple = (touchRippleCheckbox.state == .on)
        let chargingWave = (chargingWaveCheckbox.state == .on)
        let audioWave = (audioWaveCheckbox.state == .on)
        let appGlint = (appGlintCheckbox.state == .on)
        let layoutFlash = (layoutFlashCheckbox.state == .on)

        BarConfigStore.shared.update { cfg in
            cfg.theme = selectedTheme
            cfg.handyDisplayStyle = selectedStyle
            cfg.microFXMode = selectedFXMode
            cfg.enableTouchRipple = ripple
            cfg.enableChargingWave = chargingWave
            cfg.enableAudioWave = audioWave
            cfg.enableAppGlint = appGlint
            cfg.enableLayoutFlash = layoutFlash
        }
    }

    @objc private func telemetryChanged() {
        let telemetry = TelemetryVisibility(
            showTemp: showTempCheckbox.state == .on,
            showWatts: showWattsCheckbox.state == .on,
            showCPU: showCPUCheckbox.state == .on,
            showFan: showFanCheckbox.state == .on,
            showGPU: showGPUCheckbox.state == .on,
            showLayout: showLayoutCheckbox.state == .on,
            showBattery: showBatteryCheckbox.state == .on,
            showClock: showClockCheckbox.state == .on
        )
        let use24 = (use24HourCheckbox.state == .on)
        let useF = (useFahrenheitCheckbox.state == .on)

        BarConfigStore.shared.update { cfg in
            cfg.telemetry = telemetry
            cfg.use24HourClock = use24
            cfg.useFahrenheit = useF
        }
    }

    @objc private func systemConfigChanged() {
        let hwMod = optionValue(from: hardwareLayerPopup, options: Self.hardwareLayerOptions, fallback: "control")
        let escMode = optionValue(from: virtualEscPopup, options: Self.virtualEscOptions, fallback: "auto")
        let clipHist = (clipboardHistoryCheckbox.state == .on)

        BarConfigStore.shared.update { cfg in
            cfg.hardwareLayerModifier = hwMod
            cfg.virtualEscMode = escMode
            cfg.clipboardHistoryEnabled = clipHist
        }

        let needsEsc = TouchBarSessionController.computeNeedsVirtualEsc()
        BarStateStore.shared.update { state in
            state.needsVirtualEsc = needsEsc
        }
    }

    private func optionValue(
        from popup: NSPopUpButton,
        options: [(value: String, title: String)],
        fallback: String
    ) -> String {
        let idx = popup.indexOfSelectedItem
        return options.indices.contains(idx) ? options[idx].value : fallback
    }

    @objc private func launchAtLoginToggled() {
        let enable = (launchAtLoginCheckbox.state == .on)
        do {
            if enable {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshSystemStatus()
        } catch {
            refreshSystemStatus()
            launchAtLoginNote.stringValue = "Login Item error: \(error.localizedDescription)"
            launchAtLoginNote.isHidden = false
        }
    }

    @objc private func grantAccessibilityClicked() {
        NotificationCenter.default.post(
            name: Notification.Name("BarOSRequestAccessibilityReset"),
            object: nil
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refreshSystemStatus()
        }
    }

    @objc private func openConfigFileClicked() {
        let url = BarConfigStore.configFileURL
        if !FileManager.default.fileExists(atPath: url.path) {
            BarConfigStore.shared.update { _ in }
        }
        if !NSWorkspace.shared.open(url) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    @objc private func copyDiagnosticsClicked() {
        if let onCopyDiagnostics {
            onCopyDiagnostics()
        } else {
            let fallback = "{\"ok\":true,\"hardwareModel\":\"\(TouchBarSessionController.detectHardwareModel())\"}"
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(fallback, forType: .string)
        }
        diagnosticsFeedbackLabel.stringValue = "✓ Copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            self?.diagnosticsFeedbackLabel.stringValue = ""
        }
    }
}
