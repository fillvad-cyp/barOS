import Foundation
import AppKit
import CoreGraphics
import QuartzCore

// MARK: - Crash-Safe Render Timer Box (nonisolated deinit safe under Swift 6)

private final class RenderLoopTimerBox: @unchecked Sendable {
    private var timer: DispatchSourceTimer?

    var isRunning: Bool {
        timer != nil
    }

    func start(intervalNanoseconds: Int = 16_666_667, handler: @escaping @Sendable () -> Void) {
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(
            deadline: .now() + .nanoseconds(intervalNanoseconds),
            repeating: .nanoseconds(intervalNanoseconds),
            leeway: .milliseconds(1)
        )
        source.setEventHandler(handler: handler)
        timer = source
        source.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    deinit {
        timer?.cancel()
        timer = nil
    }
}

// MARK: - BarCanvasView

/// Full-width 1004x30 pt Touch Bar NSView that receives direct multi-touch input,
/// routes touches into `GestureEngine`, and drives `BarRendererProtocol` at 0 FPS idle /
/// on-demand 60 FPS whenever live animation is required.
@MainActor
public final class BarCanvasView: NSView {
    public let renderer: BarRendererProtocol
    public let stateStore: BarStateStore
    public let gestureEngine: GestureEngine

    private let renderTimer = RenderLoopTimerBox()
    private var lastFrameTime: CFTimeInterval = 0
    private var lastRenderTime: CFTimeInterval = 0
    private var lastLayoutBounds: CGRect = .zero
    private var isPaused: Bool = false

    public override var isOpaque: Bool { true }
    public override var acceptsFirstResponder: Bool { false }

    public init(
        frame frameRect: NSRect,
        renderer: BarRendererProtocol,
        stateStore: BarStateStore = .shared
    ) {
        self.renderer = renderer
        self.stateStore = stateStore
        self.gestureEngine = GestureEngine(stateStore: stateStore, renderer: renderer)
        super.init(frame: frameRect)

        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.black.cgColor
        self.allowedTouchTypes = [.direct]
        self.wantsRestingTouches = false

        renderer.attach(to: self)
        if bounds.width > 1 && bounds.height > 1 {
            lastLayoutBounds = bounds
            renderer.layout(bounds: bounds)
        }

        stateStore.onStateChanged = { [weak self] needsContinuous in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleStateChanged(needsContinuous: needsContinuous)
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.handleStateChanged(needsContinuous: needsContinuous)
                    }
                }
            }
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("BarCanvasView does not support NSCoder initialization.")
    }

    // MARK: - View Layout & Lifecycle

    public override func layout() {
        super.layout()
        layer?.backgroundColor = NSColor.black.cgColor
        if bounds != lastLayoutBounds && bounds.width > 1 && bounds.height > 1 {
            lastLayoutBounds = bounds
            renderer.layout(bounds: bounds)
            if !isPaused {
                renderSingleFrame(dt: 0)
            }
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layer?.backgroundColor = NSColor.black.cgColor
        if window != nil && bounds.width > 1 && bounds.height > 1 {
            if bounds != lastLayoutBounds {
                lastLayoutBounds = bounds
                renderer.layout(bounds: bounds)
            }
            if !isPaused {
                renderSingleFrame(dt: 0)
                if stateStore.needsContinuousAnimation() {
                    startAnimationLoopIfNeeded()
                }
            }
        }
    }

    /// Suspends the 60 Hz render loop (used when Touch Bar is dismissed).
    public func pauseRendering() {
        isPaused = true
        renderTimer.stop()
    }

    /// Resumes rendering, draws an immediate up-to-date frame, and restarts 60 Hz only if needed.
    public func resumeRendering() {
        isPaused = false
        if bounds.width > 1 && bounds.height > 1 {
            if bounds != lastLayoutBounds {
                lastLayoutBounds = bounds
                renderer.layout(bounds: bounds)
            }
            renderSingleFrame(dt: 0)
        }
        if stateStore.needsContinuousAnimation() {
            startAnimationLoopIfNeeded()
        } else {
            renderTimer.stop()
        }
    }

    /// Forces a single on-demand redraw without starting the 60 Hz timer.
    public func renderNow() {
        guard !isPaused else { return }
        renderSingleFrame(dt: 0)
    }

    // MARK: - Direct Multi-Touch Routing

    public override func touchesBegan(with event: NSEvent) {
        gestureEngine.handleTouchesBegan(with: event, in: self)
        wakeIfAnimating()
    }

    public override func touchesMoved(with event: NSEvent) {
        gestureEngine.handleTouchesMoved(with: event, in: self)
        wakeIfAnimating()
    }

    public override func touchesEnded(with event: NSEvent) {
        gestureEngine.handleTouchesEnded(with: event, in: self)
        wakeIfAnimating()
    }

    public override func touchesCancelled(with event: NSEvent) {
        gestureEngine.handleTouchesCancelled(with: event, in: self)
        wakeIfAnimating()
    }

    // MARK: - 0 FPS Idle / On-Demand 60 FPS Render Loop

    private func handleStateChanged(needsContinuous: Bool) {
        guard !isPaused else { return }

        if needsContinuous {
            let now = CACurrentMediaTime()
            if !renderTimer.isRunning {
                // Zero first-frame latency when waking from 0 FPS idle.
                renderSingleFrame(dt: 0)
                startAnimationLoopIfNeeded()
            } else if now - lastRenderTime >= (1.0 / 75.0) {
                renderSingleFrame(dt: 0)
            }
        } else {
            // Render one final settled frame, then immediately stop to 0 FPS idle.
            renderSingleFrame(dt: 0)
            renderTimer.stop()
        }
    }

    private func wakeIfAnimating() {
        guard !isPaused else { return }
        if stateStore.needsContinuousAnimation() {
            startAnimationLoopIfNeeded()
        }
    }

    private func startAnimationLoopIfNeeded() {
        guard !isPaused, !renderTimer.isRunning else { return }
        lastFrameTime = CACurrentMediaTime()
        renderTimer.start(intervalNanoseconds: 16_666_667) { [weak self] in
            MainActor.assumeIsolated {
                self?.tickFrame()
            }
        }
    }

    private func tickFrame() {
        guard !isPaused else {
            renderTimer.stop()
            return
        }

        let now = CACurrentMediaTime()
        let rawDt = now - lastFrameTime
        lastFrameTime = now
        let dt = max(0.001, min(rawDt, 0.05))

        let currentState = stateStore.advanceAnimation(dt: dt)
        if bounds.width > 1 && bounds.height > 1 {
            renderer.render(state: currentState, dt: dt)
            lastRenderTime = now
        }

        // Automatically suspend back to 0 FPS once the final settled frame has been rendered.
        if !stateStore.needsContinuousAnimation() {
            renderTimer.stop()
        }
    }

    private func renderSingleFrame(dt: Double) {
        guard bounds.width > 1 && bounds.height > 1 else { return }
        let currentState = stateStore.state
        renderer.render(state: currentState, dt: dt)
        lastRenderTime = CACurrentMediaTime()
    }
}

// MARK: - Observer Bag (nonisolated deinit safe under Swift 6)

private final class SessionObserverBag: @unchecked Sendable {
    var workspaceTokens: [NSObjectProtocol] = []
    var distributedTokens: [NSObjectProtocol] = []
    var representWorkItem: DispatchWorkItem?

    func cancelRepresent() {
        representWorkItem?.cancel()
        representWorkItem = nil
    }

    deinit {
        representWorkItem?.cancel()
        let wsCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceTokens {
            wsCenter.removeObserver(token)
        }
        let distCenter = DistributedNotificationCenter.default()
        for token in distributedTokens {
            distCenter.removeObserver(token)
        }
    }
}

// MARK: - TouchBarSessionController

/// Owns the full-width system modal `NSTouchBar` + `NSCustomTouchBarItem` hosting `BarCanvasView`,
/// handles DFR presentation/dismissal, and automatically re-presents after sleep or screen unlock.
@MainActor
public final class TouchBarSessionController: NSObject, NSTouchBarDelegate {
    public nonisolated static let canvasItemIdentifier = NSTouchBarItem.Identifier("com.baros.touchbar.canvas")
    public nonisolated static let defaultTrayIdentifier = "com.baros.touchbar.systemmodal"

    public let canvasView: BarCanvasView
    public let trayIdentifier: String
    public private(set) var isPresented: Bool = false

    private nonisolated let gestureEngineRef: GestureEngine
    private var touchBar: NSTouchBar?
    private var shouldBePresented: Bool = false
    private let observers = SessionObserverBag()

    public init(
        renderer: BarRendererProtocol,
        stateStore: BarStateStore = .shared,
        trayIdentifier: String = TouchBarSessionController.defaultTrayIdentifier
    ) {
        let view = BarCanvasView(
            frame: NSRect(x: 0, y: 0, width: 1004, height: 30),
            renderer: renderer,
            stateStore: stateStore
        )
        self.canvasView = view
        self.gestureEngineRef = view.gestureEngine
        self.trayIdentifier = trayIdentifier
        super.init()
        configureCanvasConstraints()
        registerLifecycleObservers()
    }

    public init(
        canvasView: BarCanvasView,
        trayIdentifier: String = TouchBarSessionController.defaultTrayIdentifier
    ) {
        self.canvasView = canvasView
        self.gestureEngineRef = canvasView.gestureEngine
        self.trayIdentifier = trayIdentifier
        super.init()
        configureCanvasConstraints()
        registerLifecycleObservers()
    }

    // MARK: - Public Controls

    /// Presents BarOS across the full 1004x30 pt Touch Bar width without the system close box.
    public func present() {
        shouldBePresented = true
        observers.cancelRepresent()
        ensureTouchBar()
        guard let bar = touchBar else { return }

        BarOSDisableCloseBox()
        let presented = BarOSPresentFullWidthTouchBar(bar, trayIdentifier)
        isPresented = presented
        if presented {
            canvasView.resumeRendering()
        }
    }

    /// Dismisses BarOS and restores the default macOS Touch Bar.
    public func dismiss() {
        shouldBePresented = false
        observers.cancelRepresent()
        canvasView.gestureEngine.reset()
        canvasView.pauseRendering()
        if let bar = touchBar {
            BarOSDismissTouchBar(bar)
        }
        isPresented = false
    }

    /// Toggles BarOS presentation on/off.
    public func toggle() {
        if isPresented {
            dismiss()
        } else {
            present()
        }
    }

    /// Convenience forwarder for global keyDown monitors to feed anti-typo palm rejection.
    /// Thread-safe: may be called from any thread (including CGEventTap callbacks).
    public nonisolated func recordKeystroke(at timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        gestureEngineRef.recordKeystroke(at: timestamp)
    }

    // MARK: - NSTouchBarDelegate

    public func touchBar(
        _ touchBar: NSTouchBar,
        makeItemForIdentifier identifier: NSTouchBarItem.Identifier
    ) -> NSTouchBarItem? {
        guard identifier == Self.canvasItemIdentifier else { return nil }
        let item = NSCustomTouchBarItem(identifier: identifier)
        item.view = canvasView
        return item
    }

    // MARK: - Private Setup & Wake/Unlock Re-Presentation

    private func configureCanvasConstraints() {
        canvasView.translatesAutoresizingMaskIntoConstraints = false
        canvasView.heightAnchor.constraint(equalToConstant: 30.0).isActive = true
        let widthPref = canvasView.widthAnchor.constraint(equalToConstant: 1085.0)
        widthPref.priority = .defaultLow
        widthPref.isActive = true
        canvasView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        canvasView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    private func ensureTouchBar() {
        guard touchBar == nil else { return }
        BarOSDisableCloseBox()

        let bar = NSTouchBar()
        bar.delegate = self
        bar.defaultItemIdentifiers = [Self.canvasItemIdentifier]
        touchBar = bar
    }

    private func registerLifecycleObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        let wakeToken = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleRePresentationAfterSystemEvent()
            }
        }
        let screenWakeToken = wsCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleRePresentationAfterSystemEvent()
            }
        }
        observers.workspaceTokens = [wakeToken, screenWakeToken]

        let distCenter = DistributedNotificationCenter.default()
        let unlockToken = distCenter.addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleRePresentationAfterSystemEvent()
            }
        }
        observers.distributedTokens = [unlockToken]
    }

    private func scheduleRePresentationAfterSystemEvent() {
        guard shouldBePresented else { return }
        observers.cancelRepresent()

        // Allow TouchBarServer / ControlStrip a brief moment to finish reinitializing the DFR panel.
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.shouldBePresented else { return }
                self.ensureTouchBar()
                guard let bar = self.touchBar else { return }
                BarOSDisableCloseBox()
                let presented = BarOSPresentFullWidthTouchBar(bar, self.trayIdentifier)
                self.isPresented = presented
                if presented {
                    self.canvasView.resumeRendering()
                }
            }
        }
        observers.representWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: workItem)
    }
}
