import Cocoa
import CoreGraphics
import QuartzCore
import UniformTypeIdentifiers

// MARK: - Crash-Safe Timer & Observer Boxes (Swift 6 nonisolated deinit safe)

private final class PreviewTimerBox: @unchecked Sendable {
    private var timer: DispatchSourceTimer?
    private var stopWorkItem: DispatchWorkItem?
    private var scheduledWorkItems: [DispatchWorkItem] = []

    var isRunning: Bool {
        timer != nil
    }

    func startRepeating(intervalNanoseconds: Int, handler: @escaping @Sendable () -> Void) {
        stopTimer()
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(
            deadline: .now(),
            repeating: .nanoseconds(intervalNanoseconds),
            leeway: .milliseconds(2)
        )
        source.setEventHandler(handler: handler)
        timer = source
        source.resume()
    }

    func scheduleStop(after seconds: TimeInterval, handler: @escaping @Sendable () -> Void) {
        stopWorkItem?.cancel()
        let work = DispatchWorkItem(block: handler)
        stopWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func scheduleStep(after seconds: TimeInterval, handler: @escaping @Sendable () -> Void) {
        let work = DispatchWorkItem(block: handler)
        scheduledWorkItems.append(work)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    func cancelAll() {
        stopWorkItem?.cancel()
        stopWorkItem = nil
        for item in scheduledWorkItems {
            item.cancel()
        }
        scheduledWorkItems.removeAll()
        timer?.cancel()
        timer = nil
    }

    deinit {
        cancelAll()
    }
}

private final class PreviewObserverBox: @unchecked Sendable {
    private let stateStore: BarStateStore
    private var observerID: UUID?

    init(stateStore: BarStateStore) {
        self.stateStore = stateStore
    }

    func register(_ handler: @escaping @Sendable (Bool) -> Void) {
        cleanup()
        observerID = stateStore.addStateObserver(handler)
    }

    func cleanup() {
        if let id = observerID {
            stateStore.removeStateObserver(id)
            observerID = nil
        }
    }

    deinit {
        cleanup()
    }
}

// MARK: - Scaled OLED Glass Host (keeps BarCanvasView at native 1004x30 pt / 2008x60 px @2x)

@MainActor
private final class ScaledPreviewCanvasHost: NSView {
    static let nativeSize = NSSize(width: 1004, height: 30)

    let canvasView: BarCanvasView
    let renderer: BarOLEDMetalRenderer
    let stateStore: BarStateStore

    private static let mouseThereminVoiceID: UInt64 = 0x5052_4556_0001

    private(set) var zoomScale: CGFloat = 1.0
    private var isDraggingMediaScrub: Bool = false
    private var activePianoNote: Int? = nil
    private var activeDrumPad: Int? = nil
    private var activeGuitarFret: Int? = nil
    private var activeThereminVoiceID: UInt64? = nil
    private var activeDJPad: Int? = nil

    init(canvasView: BarCanvasView, renderer: BarOLEDMetalRenderer, stateStore: BarStateStore) {
        self.canvasView = canvasView
        self.renderer = renderer
        self.stateStore = stateStore
        super.init(frame: NSRect(origin: .zero, size: Self.nativeSize))

        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = 5.0
        layer?.masksToBounds = true

        canvasView.frame = NSRect(origin: .zero, size: Self.nativeSize)
        addSubview(canvasView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ScaledPreviewCanvasHost does not support NSCoder.")
    }

    func setZoomScale(_ scale: CGFloat) {
        releaseActiveInstrumentMouseInput()
        zoomScale = scale
        let targetSize = NSSize(
            width: round(Self.nativeSize.width * scale),
            height: round(Self.nativeSize.height * scale)
        )
        frame.size = targetSize
        layer?.cornerRadius = 5.0 * scale
        applyScaleTransform()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            releaseActiveInstrumentMouseInput()
            isDraggingMediaScrub = false
        }
    }

    func releaseActiveInstrumentMouseInput() {
        guard let delegate = stateStore.systemDelegate else {
            activePianoNote = nil
            activeDrumPad = nil
            activeGuitarFret = nil
            activeThereminVoiceID = nil
            activeDJPad = nil
            return
        }
        if let prevNote = activePianoNote {
            activePianoNote = nil
            delegate.pianoNoteOff(midiNote: prevNote)
        }
        if let prevPad = activeDrumPad {
            activeDrumPad = nil
            delegate.drumPadRelease(index: prevPad)
        }
        if let prevFret = activeGuitarFret {
            activeGuitarFret = nil
            delegate.guitarRelease(fret: prevFret)
        }
        if let voiceID = activeThereminVoiceID {
            activeThereminVoiceID = nil
            delegate.thereminVoiceEnded(id: voiceID)
        }
        if let prevDJPad = activeDJPad {
            activeDJPad = nil
            delegate.djPadRelease(index: prevDJPad)
        }
    }

    override func layout() {
        super.layout()
        canvasView.frame = NSRect(origin: .zero, size: Self.nativeSize)
        applyScaleTransform()
    }

    private func applyScaleTransform() {
        guard let hostLayer = layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if abs(zoomScale - 1.0) < 0.001 {
            hostLayer.sublayerTransform = CATransform3DIdentity
        } else {
            // Invariant to hostLayer.anchorPoint: maps native (0..1004, 0..30) -> (0..1004*z, 0..30*z).
            let pivotX = hostLayer.bounds.origin.x + hostLayer.bounds.size.width * hostLayer.anchorPoint.x
            let pivotY = hostLayer.bounds.origin.y + hostLayer.bounds.size.height * hostLayer.anchorPoint.y
            var transform = CATransform3DIdentity
            transform.m11 = zoomScale
            transform.m22 = zoomScale
            transform.m41 = (zoomScale - 1.0) * pivotX
            transform.m42 = (zoomScale - 1.0) * pivotY
            hostLayer.sublayerTransform = transform
        }
        CATransaction.commit()
    }

    // MARK: - Interactive Mouse Clicks -> Touch Bar Hit Targets
    // At 1x zoom, BarCanvasView handles mouse clicks, instruments, scrubbing, swipes, and right-click directly.
    // At 1.5x zoom (layer sublayerTransform), intercept hitTest and map scaled coordinates to native 1004x30 pt.

    override func hitTest(_ point: NSPoint) -> NSView? {
        if zoomScale > 1.01 {
            let local = convert(point, from: superview)
            return bounds.contains(local) ? self : nil
        }
        return super.hitTest(point)
    }

    private func nativePoint(for event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)
        return CGPoint(
            x: max(0, min(Self.nativeSize.width, local.x / zoomScale)),
            y: max(0, min(Self.nativeSize.height, local.y / zoomScale))
        )
    }

    override func mouseDown(with event: NSEvent) {
        let pt = nativePoint(for: event)
        isDraggingMediaScrub = false
        releaseActiveInstrumentMouseInput()

        // Tap-to-skip: cancel any active transient HUD / Demo Aurora and execute the underlying target immediately.
        let dismissed = stateStore.hasTransientAnimation ? stateStore.dismissTransientAnimations() : TransientAnimationSnapshot()
        let currentState = stateStore.state
        let target = renderer.hitTestAction(at: pt, state: currentState)

        if !GestureEngine.isInstrumentSurfaceActive(currentState) {
            let normalizedX = Float(pt.x / Self.nativeSize.width)
            stateStore.triggerTouchRipple(normalizedX: normalizedX)
        }

        if case .telemetryPeek = dismissed.hadHUD, target == .telemetryPeek {
            return
        }

        guard let delegate = stateStore.systemDelegate else { return }
        switch target {
        case .none:
            break
        case .virtualEsc:
            delegate.pressEscape()
        case .app(let bundleId):
            delegate.activateApp(bundleId: bundleId)
        case .mediaScrub(let progress):
            isDraggingMediaScrub = true
            delegate.seekMedia(normalizedProgress: progress)
        case .mediaPlayPause:
            delegate.togglePlayPause()
        case .notification(let app):
            delegate.openNotificationApp(app)
        case .agent(let source):
            delegate.openAgentApp(source)
        case .micGuardToggle:
            delegate.toggleMicMute()
        case .telemetryPeek:
            delegate.showTelemetryPeek()
        case .instrumentToggle:
            delegate.toggleInstrumentMode()
        case .instrumentExit:
            delegate.exitInstrumentMode()
        case .instrumentSelect(let kind):
            delegate.selectInstrument(kind)
        case .instrumentOctaveDown:
            delegate.instrumentShiftOctave(delta: -1)
        case .instrumentOctaveUp:
            delegate.instrumentShiftOctave(delta: 1)
        case .instrumentToneCycle:
            delegate.instrumentCycleTone()
        case .instrumentJamSyncToggle:
            delegate.instrumentToggleJamSync()
        case .instrumentAutoTuneToggle:
            delegate.instrumentToggleAutoTune()
        case .pianoKey(let midiNote):
            activePianoNote = midiNote
            delegate.pianoNoteOn(midiNote: midiNote, velocity: 0.9)
        case .drumPad(let index):
            activeDrumPad = index
            delegate.drumPadHit(index: index, velocity: 0.95)
        case .guitarFret(let index):
            activeGuitarFret = index
            delegate.guitarPluck(fret: index, velocity: 0.92)
        case .thereminSurface(let normX, let normY):
            let voiceID = Self.mouseThereminVoiceID
            activeThereminVoiceID = voiceID
            delegate.thereminVoiceBegan(id: voiceID, normX: normX, normY: normY)
        case .djPad(let index):
            activeDJPad = index
            delegate.djPadPress(index: index, velocity: 0.95)
        case .handyControl(let action):
            delegate.handleHandyControl(action)
        case .actionSlot(let id):
            delegate.executeAction(id: id)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let delegate = stateStore.systemDelegate else { return }
        let pt = nativePoint(for: event)
        let currentState = stateStore.state

        if let prevNote = activePianoNote {
            let target = renderer.hitTestAction(at: pt, state: currentState)
            if case .pianoKey(let newNote) = target {
                if newNote != prevNote {
                    delegate.pianoNoteOff(midiNote: prevNote)
                    activePianoNote = newNote
                    delegate.pianoNoteOn(midiNote: newNote, velocity: 0.85)
                }
            } else {
                delegate.pianoNoteOff(midiNote: prevNote)
                activePianoNote = nil
            }
            return
        }

        if let prevFret = activeGuitarFret {
            let target = renderer.hitTestAction(at: pt, state: currentState)
            if case .guitarFret(let newFret) = target {
                if newFret != prevFret {
                    delegate.guitarRelease(fret: prevFret)
                    activeGuitarFret = newFret
                    delegate.guitarPluck(fret: newFret, velocity: 0.86)
                }
            } else {
                delegate.guitarRelease(fret: prevFret)
                activeGuitarFret = nil
            }
            return
        }

        if let prevPad = activeDrumPad {
            let target = renderer.hitTestAction(at: pt, state: currentState)
            if case .drumPad(let newPad) = target {
                if newPad != prevPad {
                    delegate.drumPadRelease(index: prevPad)
                    activeDrumPad = newPad
                    delegate.drumPadHit(index: newPad, velocity: 0.92)
                }
            } else {
                delegate.drumPadRelease(index: prevPad)
                activeDrumPad = nil
            }
            return
        }

        if let prevDJPad = activeDJPad {
            let target = renderer.hitTestAction(at: pt, state: currentState)
            if case .djPad(let newPad) = target {
                if newPad != prevDJPad {
                    delegate.djPadRelease(index: prevDJPad)
                    activeDJPad = newPad
                    delegate.djPadPress(index: newPad, velocity: 0.92)
                }
            } else {
                delegate.djPadRelease(index: prevDJPad)
                activeDJPad = nil
            }
            return
        }

        if let voiceID = activeThereminVoiceID {
            let target = renderer.hitTestAction(at: pt, state: currentState)
            if case .thereminSurface(let normX, let normY) = target {
                delegate.thereminVoiceMoved(id: voiceID, normX: normX, normY: normY)
            } else if currentState.instrument.isActive && currentState.instrument.kind == .theremin {
                let ribbonLeft: CGFloat = 138.0
                let ribbonWidth = max(1.0, Self.nativeSize.width - ribbonLeft)
                let clampedX = Float(max(0.0, min(1.0, (pt.x - ribbonLeft) / ribbonWidth)))
                let clampedY = Float(max(0.0, min(1.0, pt.y / Self.nativeSize.height)))
                delegate.thereminVoiceMoved(id: voiceID, normX: clampedX, normY: clampedY)
            } else {
                activeThereminVoiceID = nil
                delegate.thereminVoiceEnded(id: voiceID)
            }
            return
        }

        if isDraggingMediaScrub {
            if case .mediaScrub(let progress) = renderer.hitTestAction(at: pt, state: currentState) {
                delegate.seekMedia(normalizedProgress: progress)
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        releaseActiveInstrumentMouseInput()
        isDraggingMediaScrub = false
    }

    override func rightMouseDown(with event: NSEvent) {
        let pt = nativePoint(for: event)
        let target = renderer.hitTestAction(at: pt, state: stateStore.state)
        if case .app(let bundleId) = target, let delegate = stateStore.systemDelegate {
            stateStore.triggerTouchRipple(normalizedX: Float(pt.x / Self.nativeSize.width))
            delegate.handleAppLongPress(bundleId: bundleId)
        } else {
            super.rightMouseDown(with: event)
        }
    }
}

// MARK: - PreviewWindowController

/// Sleek floating dark-bezel desktop Touch Bar mirror hosting a live `BarCanvasView`
/// with zoom toggle (1x / 1.5x), Musical Instruments & Micro-FX controls, built-in visual demos, and crisp `@2x` PNG export.
@MainActor
public final class PreviewWindowController: NSWindowController, NSWindowDelegate {
    private enum ActiveDemo {
        case none
        case fxWave
        case handySplit
        case v3Agent
        case aurora
    }

    public var onClose: (() -> Void)?

    private let stateStore: BarStateStore
    private let previewRenderer: BarOLEDMetalRenderer
    private let canvasView: BarCanvasView
    private let canvasHost: ScaledPreviewCanvasHost
    private let bezelView: NSView
    private let toolbarView: NSView

    private let zoomControl: NSSegmentedControl
    private let instrumentsButton: NSButton
    private let fxWaveButton: NSButton
    private let handySplitButton: NSButton
    private let v3AgentButton: NSButton
    private let auroraButton: NSButton
    private let savePNGButton: NSButton
    private let statusLabel: NSTextField

    private let demoTimers = PreviewTimerBox()
    private let stateObserver: PreviewObserverBox
    private var activeDemo: ActiveDemo = .none
    private var savedHandyStyle: HandyDisplayStyle?
    private var demoStartTime: CFTimeInterval = 0
    private var zoomScale: CGFloat = 1.0
    private var didNotifyClose: Bool = false
    private var lastInstrumentsButtonKey: String = ""

    private static let accentCyan = NSColor(srgbRed: 0.220, green: 0.741, blue: 0.973, alpha: 1.0)
    private static let windowSidePad: CGFloat = 14
    private static let windowTopPad: CGFloat = 10
    private static let windowBottomPad: CGFloat = 12
    private static let toolbarHeight: CGFloat = 28
    private static let toolbarGap: CGFloat = 10
    private static let bezelPad: CGFloat = 7

    public init(stateStore: BarStateStore = .shared, onClose: (() -> Void)? = nil) {
        self.stateStore = stateStore
        self.onClose = onClose
        self.stateObserver = PreviewObserverBox(stateStore: stateStore)
        self.previewRenderer = BarOLEDMetalRenderer()
        self.canvasView = BarCanvasView(
            frame: NSRect(x: 0, y: 0, width: 1004, height: 30),
            renderer: previewRenderer,
            stateStore: stateStore,
            isPrimaryCanvas: false
        )
        self.canvasHost = ScaledPreviewCanvasHost(
            canvasView: canvasView,
            renderer: previewRenderer,
            stateStore: stateStore
        )
        self.bezelView = NSView()
        self.toolbarView = NSView()

        self.zoomControl = NSSegmentedControl(
            labels: ["1x", "1.5x"],
            trackingMode: .selectOne,
            target: nil,
            action: nil
        )
        self.instrumentsButton = NSButton(title: "🎵 Инструменты", target: nil, action: nil)
        self.fxWaveButton = NSButton(title: "⚡ FX Wave", target: nil, action: nil)
        self.handySplitButton = NSButton(title: "Handy Split", target: nil, action: nil)
        self.v3AgentButton = NSButton(title: "V3 Agent", target: nil, action: nil)
        self.auroraButton = NSButton(title: "Aurora", target: nil, action: nil)
        self.savePNGButton = NSButton(title: "Save PNG", target: nil, action: nil)
        self.statusLabel = NSTextField(labelWithString: "")

        let initialSize = Self.contentSize(for: 1.0)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = "BarOS Touch Bar Preview"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = NSColor(srgbRed: 0.055, green: 0.060, blue: 0.075, alpha: 0.98)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        // Hide unused minimize/zoom traffic lights for a clean hardware-bezel look
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true

        super.init(window: panel)
        panel.delegate = self

        configureUI()
        registerStateObserver()
        updateInstrumentsButtonAppearance(force: true)
        layoutSubviewsForCurrentZoom(recenterOnScreen: true)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("PreviewWindowController does not support NSCoder.")
    }

    // MARK: - Public Presentation

    public func showPreview() {
        didNotifyClose = false
        updateInstrumentsButtonAppearance(force: true)
        guard let window else { return }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        canvasView.resumeRendering()
        canvasView.renderNow()
    }

    // MARK: - NSWindowDelegate

    public func windowWillClose(_ notification: Notification) {
        stateObserver.cleanup()
        canvasHost.releaseActiveInstrumentMouseInput()
        stopActiveDemo(restoreState: true)
        canvasView.pauseRendering()
        guard !didNotifyClose else { return }
        didNotifyClose = true
        let callback = onClose
        onClose = nil
        callback?()
    }

    // MARK: - State Observer

    private func registerStateObserver() {
        stateObserver.register { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.updateInstrumentsButtonAppearance()
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.updateInstrumentsButtonAppearance()
                    }
                }
            }
        }
    }

    // MARK: - UI Construction

    private func configureUI() {
        guard let contentView = window?.contentView else { return }
        contentView.wantsLayer = true
        contentView.layer?.backgroundColor = NSColor(srgbRed: 0.055, green: 0.060, blue: 0.075, alpha: 1.0).cgColor

        // Sleek dark obsidian hardware bezel framing the true-black OLED Touch Bar
        bezelView.wantsLayer = true
        bezelView.layer?.backgroundColor = NSColor(srgbRed: 0.015, green: 0.017, blue: 0.022, alpha: 1.0).cgColor
        bezelView.layer?.cornerRadius = 9.0
        bezelView.layer?.borderWidth = 1.0
        bezelView.layer?.borderColor = NSColor(white: 1.0, alpha: 0.14).cgColor
        bezelView.addSubview(canvasHost)
        contentView.addSubview(bezelView)

        // Compact toolbar row
        zoomControl.selectedSegment = 0
        zoomControl.controlSize = .small
        zoomControl.segmentStyle = .rounded
        zoomControl.target = self
        zoomControl.action = #selector(zoomChanged(_:))

        configureToolbarButton(instrumentsButton, action: #selector(toggleInstrumentMode), accent: false)
        configureToolbarButton(fxWaveButton, action: #selector(triggerFXWaveDemo), accent: false)
        configureToolbarButton(handySplitButton, action: #selector(toggleHandySplitDemo), accent: false)
        configureToolbarButton(v3AgentButton, action: #selector(toggleV3AgentDemo), accent: false)
        configureToolbarButton(auroraButton, action: #selector(toggleAuroraDemo), accent: false)
        configureToolbarButton(savePNGButton, action: #selector(savePNGSnapshot), accent: true)

        statusLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        statusLabel.textColor = NSColor(white: 0.65, alpha: 1.0)
        statusLabel.alignment = .right
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.stringValue = defaultStatusText()

        for control in [zoomControl, instrumentsButton, fxWaveButton, handySplitButton, v3AgentButton, auroraButton, savePNGButton, statusLabel] {
            toolbarView.addSubview(control)
        }
        contentView.addSubview(toolbarView)
    }

    private func configureToolbarButton(_ button: NSButton, action: Selector, accent: Bool) {
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = NSFont.systemFont(ofSize: 11.5, weight: accent ? .semibold : .medium)
        button.target = self
        button.action = action
        if accent {
            button.contentTintColor = Self.accentCyan
        }
        button.sizeToFit()
    }

    private static func contentSize(for zoom: CGFloat) -> NSSize {
        let bezelW = round(ScaledPreviewCanvasHost.nativeSize.width * zoom) + bezelPad * 2
        let bezelH = round(ScaledPreviewCanvasHost.nativeSize.height * zoom) + bezelPad * 2
        let width = bezelW + windowSidePad * 2
        let height = windowTopPad + toolbarHeight + toolbarGap + bezelH + windowBottomPad
        return NSSize(width: width, height: height)
    }

    private func layoutSubviewsForCurrentZoom(recenterOnScreen: Bool) {
        guard let window else { return }

        let targetContentSize = Self.contentSize(for: zoomScale)
        let targetFrameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: targetContentSize)).size

        let visibleFrame = (window.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let nextOrigin: NSPoint
        if recenterOnScreen {
            let x = visibleFrame.midX - targetFrameSize.width * 0.5
            let y = visibleFrame.minY + max(64.0, (visibleFrame.height - targetFrameSize.height) * 0.18)
            nextOrigin = NSPoint(
                x: max(visibleFrame.minX + 8, min(x, visibleFrame.maxX - targetFrameSize.width - 8)),
                y: max(visibleFrame.minY + 8, min(y, visibleFrame.maxY - targetFrameSize.height - 8))
            )
        } else {
            let currentFrame = window.frame
            let desiredX = currentFrame.midX - targetFrameSize.width * 0.5
            let desiredY = currentFrame.maxY - targetFrameSize.height
            nextOrigin = NSPoint(
                x: max(visibleFrame.minX + 8, min(desiredX, visibleFrame.maxX - targetFrameSize.width - 8)),
                y: max(visibleFrame.minY + 8, min(desiredY, visibleFrame.maxY - targetFrameSize.height - 8))
            )
        }

        window.setFrame(NSRect(origin: nextOrigin, size: targetFrameSize), display: true, animate: !recenterOnScreen)

        // Position OLED bezel on bottom, toolbar row on top (right of traffic-light close button)
        let bezelW = round(ScaledPreviewCanvasHost.nativeSize.width * zoomScale) + Self.bezelPad * 2
        let bezelH = round(ScaledPreviewCanvasHost.nativeSize.height * zoomScale) + Self.bezelPad * 2
        bezelView.frame = NSRect(
            x: Self.windowSidePad,
            y: Self.windowBottomPad,
            width: bezelW,
            height: bezelH
        )

        canvasHost.frame.origin = NSPoint(x: Self.bezelPad, y: Self.bezelPad)
        canvasHost.setZoomScale(zoomScale)

        let toolbarY = bezelView.frame.maxY + Self.toolbarGap
        let toolbarX = Self.windowSidePad + 28 // leave room for traffic-light close button
        let toolbarW = targetContentSize.width - toolbarX - Self.windowSidePad
        toolbarView.frame = NSRect(x: toolbarX, y: toolbarY, width: toolbarW, height: Self.toolbarHeight)

        layoutToolbarItems()
    }

    private func layoutToolbarItems() {
        let toolbarW = toolbarView.bounds.width
        guard toolbarW > 0 else { return }

        var cursorX: CGFloat = 0
        let controlH: CGFloat = 22
        let controlY = floor((Self.toolbarHeight - controlH) * 0.5)

        zoomControl.sizeToFit()
        let zoomW = max(72, zoomControl.frame.width)
        zoomControl.frame = NSRect(x: cursorX, y: controlY, width: zoomW, height: controlH)
        cursorX += zoomW + 8

        let buttons = [instrumentsButton, fxWaveButton, handySplitButton, v3AgentButton, auroraButton, savePNGButton]
        for button in buttons {
            button.sizeToFit()
            let bw = ceil(button.frame.width) + 6
            button.frame = NSRect(x: cursorX, y: controlY, width: bw, height: controlH)
            cursorX += bw + 6
        }

        let remainingW = max(90, toolbarW - cursorX - 4)
        statusLabel.frame = NSRect(x: toolbarW - remainingW, y: controlY + 3, width: remainingW, height: 16)
    }

    private func defaultStatusText() -> String {
        let inst = stateStore.state.instrument
        if inst.isActive {
            switch inst.kind {
            case .piano:
                return "🎹 Пианино · \(inst.pianoPatch.shortLabel) · Click/drag keys"
            case .drums:
                return "🥁 Барабаны · \(inst.drumKit.shortLabel) · Tap pads"
            case .guitar:
                return "🎸 Гитара · \(inst.guitarTone.shortLabel) · Pluck/slide frets"
            case .theremin:
                return "✨ Терменвокс · \(inst.thereminTone.shortLabel) · Drag XY ribbon"
            case .dj:
                let bpm = Int(inst.jam.bpm.rounded())
                return "🎛️ DJ · \(bpm) BPM · \(inst.jam.keyDisplayName) · Tap/hold FX pads"
            }
        }
        let gpu = previewRenderer.activeGPUName
        let scaleLabel = zoomScale > 1.1 ? "1.5×" : "1×"
        if gpu.isEmpty {
            return "2008×60 @2x · \(scaleLabel)"
        }
        return "2008×60 @2x · \(gpu)"
    }

    private func setTransientStatus(_ message: String) {
        statusLabel.stringValue = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { [weak self] in
            guard let self else { return }
            if self.statusLabel.stringValue == message {
                self.statusLabel.stringValue = self.defaultStatusText()
            }
        }
    }

    private func updateInstrumentsButtonAppearance(force: Bool = false) {
        if activeDemo == .aurora && !stateStore.state.demoAuroraActive {
            demoTimers.cancelAll()
            activeDemo = .none
            auroraButton.contentTintColor = nil
        }

        let inst = stateStore.state.instrument
        let bpm = Int(inst.jam.bpm.rounded())
        let key = "\(inst.isActive)|\(inst.kind.rawValue)|\(inst.activeToneShortLabel)|\(bpm)|\(inst.jam.keyDisplayName)|\(activeDemo)"
        if !force && key == lastInstrumentsButtonKey {
            return
        }
        lastInstrumentsButtonKey = key

        instrumentsButton.contentTintColor = inst.isActive ? Self.accentCyan : nil
        if activeDemo == .none {
            statusLabel.stringValue = defaultStatusText()
        }
    }

    private func ensureInstrumentExitedForDemo() {
        if stateStore.state.instrument.isActive {
            canvasHost.releaseActiveInstrumentMouseInput()
            if let delegate = stateStore.systemDelegate {
                delegate.exitInstrumentMode()
            } else {
                stateStore.update { state in
                    state.instrument.isActive = false
                    state.instrument.activeNotes.removeAll()
                    state.instrument.activeDrumPads.removeAll()
                    state.instrument.activeGuitarFrets.removeAll()
                    state.instrument.activeDJPads.removeAll()
                    state.instrument.thereminPoints.removeAll()
                }
            }
        }
    }

    // MARK: - Actions

    @objc private func zoomChanged(_ sender: NSSegmentedControl) {
        zoomScale = (sender.selectedSegment == 1) ? 1.5 : 1.0
        layoutSubviewsForCurrentZoom(recenterOnScreen: false)
        statusLabel.stringValue = defaultStatusText()
        canvasView.renderNow()
    }

    @objc private func toggleInstrumentMode() {
        stopActiveDemo(restoreState: true)
        canvasHost.releaseActiveInstrumentMouseInput()
        if let delegate = stateStore.systemDelegate {
            delegate.toggleInstrumentMode()
        } else {
            stateStore.update { state in
                state.instrument.isActive.toggle()
                if !state.instrument.isActive {
                    state.instrument.activeNotes.removeAll()
                    state.instrument.activeDrumPads.removeAll()
                    state.instrument.activeGuitarFrets.removeAll()
                    state.instrument.activeDJPads.removeAll()
                    state.instrument.thereminPoints.removeAll()
                }
            }
        }
        updateInstrumentsButtonAppearance(force: true)
        canvasView.renderNow()
    }

    @objc private func triggerFXWaveDemo() {
        if activeDemo == .fxWave {
            stopActiveDemo(restoreState: true)
            return
        }
        stopActiveDemo(restoreState: true)
        ensureInstrumentExitedForDemo()
        activeDemo = .fxWave
        updateDemoButtonTitles()
        statusLabel.stringValue = "Demo: Alive OLED Micro-FX"

        let steps: [(delay: TimeInterval, kind: MicroFXKind, x: Float, width: Float, hex: String?)] = [
            (0.00, .enterWave, 0.86, 0.08, nil),
            (0.40, .copyIn, 0.50, 0.08, "#A855F7"),
            (0.80, .pasteOut, 0.50, 0.08, "#38BDF8"),
            (1.20, .saveGlint, 0.50, 0.08, "#22C55E"),
            (1.58, .undoSweep, 0.50, 0.08, "#F59E0B"),
            (1.94, .shutter, 0.50, 0.10, "#FFFFFF"),
            (2.26, .cmdEnterWave, 0.86, 0.12, nil)
        ]

        for step in steps {
            if step.delay <= 0.001 {
                stateStore.emitFX(step.kind, x: step.x, width: step.width, accentHex: step.hex)
            } else {
                let kind = step.kind
                let x = step.x
                let width = step.width
                let hex = step.hex
                demoTimers.scheduleStep(after: step.delay) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.activeDemo == .fxWave else { return }
                        self.stateStore.emitFX(kind, x: x, width: width, accentHex: hex)
                    }
                }
            }
        }

        demoTimers.scheduleStop(after: 2.8) { [weak self] in
            MainActor.assumeIsolated {
                self?.stopActiveDemo(restoreState: false)
            }
        }
    }

    @objc private func toggleAuroraDemo() {
        if activeDemo == .aurora {
            stopActiveDemo(restoreState: true)
            return
        }
        stopActiveDemo(restoreState: true)
        ensureInstrumentExitedForDemo()
        activeDemo = .aurora
        updateDemoButtonTitles()
        statusLabel.stringValue = "Demo: Metal Aurora (5s)"

        stateStore.update { state in
            state.demoAuroraActive = true
        }
        demoTimers.scheduleStop(after: 5.0) { [weak self] in
            MainActor.assumeIsolated {
                self?.stopActiveDemo(restoreState: true)
            }
        }
    }

    @objc private func toggleHandySplitDemo() {
        if activeDemo == .handySplit {
            stopActiveDemo(restoreState: true)
            return
        }
        stopActiveDemo(restoreState: true)
        ensureInstrumentExitedForDemo()
        activeDemo = .handySplit
        savedHandyStyle = stateStore.state.handy.displayStyle
        demoStartTime = CACurrentMediaTime()
        updateDemoButtonTitles()
        statusLabel.stringValue = "Demo: Handy Split 16-bin FFT (5s)"

        let now = Date().timeIntervalSince1970
        stateStore.update { state in
            state.handy = HandyVisualState(
                mode: .recording,
                levels: Array(repeating: 0.25, count: 16),
                displayStyle: .split,
                startedAt: now,
                activePreset: "Clean",
                availablePresets: ["Raw", "Clean", "EN"],
                partialText: "BarOS Metal OLED dictation…",
                postAction: nil
            )
        }

        demoTimers.startRepeating(intervalNanoseconds: 33_333_333) { [weak self] in
            MainActor.assumeIsolated {
                self?.tickHandySplitDemo()
            }
        }
        demoTimers.scheduleStop(after: 5.0) { [weak self] in
            MainActor.assumeIsolated {
                self?.finishHandySplitDemo()
            }
        }
    }

    private func tickHandySplitDemo() {
        guard activeDemo == .handySplit else { return }
        let t = CACurrentMediaTime() - demoStartTime
        let phrase = 0.58 + 0.42 * sin(t * 3.4) * sin(t * 1.5 + 0.3)
        var bins = [Float](repeating: 0, count: 16)
        for i in 0..<16 {
            let u = Double(i) / 15.0
            let weight = 1.0 - 0.45 * u
            let wA = 0.5 + 0.5 * sin(t * 6.8 - u * 5.0)
            let wB = 0.5 + 0.5 * sin(t * 10.6 + u * 8.1)
            bins[i] = Float(min(1.0, max(0.08, (0.16 + 0.52 * wA * phrase + 0.30 * wB) * weight)))
        }
        let partial: String
        if t < 1.8 {
            partial = "Listening…"
        } else if t < 3.4 {
            partial = "Ship BarOS Universal v0.4…"
        } else {
            partial = "Ship BarOS Universal v0.4 today"
        }
        stateStore.update { state in
            guard state.handy.mode == .recording else { return }
            state.handy.levels = bins
            state.handy.partialText = partial
        }
    }

    private func finishHandySplitDemo() {
        guard activeDemo == .handySplit else { return }
        demoTimers.stopTimer()
        let restoredStyle = savedHandyStyle ?? BarConfigStore.shared.current.handyDisplayStyle
        stateStore.update { state in
            state.handy.mode = .hidden
            state.handy.levels = Array(repeating: 0, count: 16)
            state.handy.displayStyle = restoredStyle
            state.handy.postAction = HandyPostAction(
                preview: "Ship BarOS Universal v0.4 today",
                timestamp: Date().timeIntervalSince1970
            )
        }
        activeDemo = .none
        savedHandyStyle = nil
        updateDemoButtonTitles()
        statusLabel.stringValue = defaultStatusText()
    }

    @objc private func toggleV3AgentDemo() {
        if activeDemo == .v3Agent {
            stopActiveDemo(restoreState: true)
            return
        }
        stopActiveDemo(restoreState: true)
        ensureInstrumentExitedForDemo()
        activeDemo = .v3Agent
        demoStartTime = CACurrentMediaTime()
        updateDemoButtonTitles()
        statusLabel.stringValue = "Demo: V3 Agent Radar (6s)"

        publishV3AgentDemoFrame(elapsed: 0)
        demoTimers.startRepeating(intervalNanoseconds: 250_000_000) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.activeDemo == .v3Agent else { return }
                self.publishV3AgentDemoFrame(elapsed: CACurrentMediaTime() - self.demoStartTime)
            }
        }
        demoTimers.scheduleStop(after: 6.2) { [weak self] in
            MainActor.assumeIsolated {
                self?.stopActiveDemo(restoreState: true)
            }
        }
    }

    private func publishV3AgentDemoFrame(elapsed: TimeInterval) {
        let now = Date().timeIntervalSince1970
        let snapshot: AgentStatusSnapshot
        if elapsed < 2.6 {
            let pct = min(0.92, 0.25 + (elapsed / 2.6) * 0.67)
            snapshot = AgentStatusSnapshot(
                source: "v3code",
                name: "V3 · barOS",
                state: .coding,
                detail: "Building Metal shaders",
                activeCount: 3,
                progress: pct,
                accentHex: "#38BDF8",
                timestamp: now
            )
        } else if elapsed < 4.6 {
            snapshot = AgentStatusSnapshot(
                source: "v3code",
                name: "V3 · barOS",
                state: .waiting,
                detail: "Needs approval",
                activeCount: 3,
                progress: nil,
                accentHex: "#F59E0B",
                timestamp: now
            )
        } else {
            snapshot = AgentStatusSnapshot(
                source: "v3code",
                name: "V3 · barOS",
                state: .done,
                detail: "Universal build passed",
                activeCount: 1,
                progress: 1.0,
                accentHex: "#22C55E",
                timestamp: now
            )
        }
        stateStore.update { state in
            state.agent = snapshot
        }
    }

    private func stopActiveDemo(restoreState: Bool) {
        demoTimers.cancelAll()
        let previous = activeDemo
        activeDemo = .none

        if restoreState {
            switch previous {
            case .none:
                break
            case .fxWave:
                stateStore.update { $0.fxPulses.removeAll() }
            case .aurora:
                stateStore.update { $0.demoAuroraActive = false }
            case .handySplit:
                let restoredStyle = savedHandyStyle ?? BarConfigStore.shared.current.handyDisplayStyle
                savedHandyStyle = nil
                stateStore.update { state in
                    state.handy.mode = .hidden
                    state.handy.levels = Array(repeating: 0, count: 16)
                    state.handy.displayStyle = restoredStyle
                    state.handy.partialText = ""
                }
            case .v3Agent:
                stateStore.update { state in
                    if state.agent?.source == "v3code" && state.agent?.name == "V3 · barOS" {
                        state.agent = nil
                    }
                }
            }
        } else {
            savedHandyStyle = nil
        }

        updateDemoButtonTitles()
        statusLabel.stringValue = defaultStatusText()
    }

    private func updateDemoButtonTitles() {
        fxWaveButton.title = (activeDemo == .fxWave) ? "Stop FX" : "⚡ FX Wave"
        handySplitButton.title = (activeDemo == .handySplit) ? "Stop Handy" : "Handy Split"
        v3AgentButton.title = (activeDemo == .v3Agent) ? "Stop V3" : "V3 Agent"
        auroraButton.title = (activeDemo == .aurora) ? "Stop Aurora" : "Aurora"
        layoutToolbarItems()
    }

    @objc private func savePNGSnapshot() {
        canvasView.renderNow()
        guard let cgImage = previewRenderer.captureSnapshotImage() else {
            setTransientStatus("Snapshot unavailable")
            stateStore.showHUD(.toast(text: "Snapshot failed", accentHex: "#EF4444"), holdSeconds: 1.6)
            return
        }

        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            setTransientStatus("PNG encode failed")
            return
        }

        let panel = NSSavePanel()
        panel.title = "Save Touch Bar Snapshot (@2x PNG)"
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "baros-touchbar.png"

        let handleSave: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try pngData.write(to: url, options: .atomic)
                self?.setTransientStatus("Saved \(cgImage.width)×\(cgImage.height) PNG")
                self?.stateStore.showHUD(
                    .toast(text: "✓ Saved \(url.lastPathComponent)", accentHex: "#22C55E"),
                    holdSeconds: 1.8
                )
            } catch {
                self?.setTransientStatus("Save failed: \(error.localizedDescription)")
            }
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: handleSave)
        } else {
            handleSave(panel.runModal())
        }
    }
}
