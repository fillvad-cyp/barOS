import Foundation
import Darwin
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

// MARK: - Crash-Safe State Observer Box (nonisolated deinit safe under Swift 6)

private final class StateObserverBox: @unchecked Sendable {
    private let stateStore: BarStateStore
    private var observerID: UUID?

    init(stateStore: BarStateStore) {
        self.stateStore = stateStore
    }

    func register(_ handler: @escaping @Sendable (Bool) -> Void) {
        if let existing = observerID {
            stateStore.removeStateObserver(existing)
        }
        observerID = stateStore.addStateObserver(handler)
    }

    deinit {
        if let existing = observerID {
            stateStore.removeStateObserver(existing)
            observerID = nil
        }
    }
}

// MARK: - BarCanvasView

/// Full-width Touch Bar NSView that receives direct multi-touch input (and mouse clicks/scrubs
/// when hosted in a secondary Desktop Preview Window), routes touches into `GestureEngine`,
/// and drives `BarRendererProtocol` at 0 FPS idle / on-demand 60 FPS whenever live animation is required.
@MainActor
public final class BarCanvasView: NSView {
    public let renderer: BarRendererProtocol
    public let stateStore: BarStateStore
    public let gestureEngine: GestureEngine
    public let isPrimaryCanvas: Bool

    private static var lastPrimaryAdvanceTime: [ObjectIdentifier: CFTimeInterval] = [:]

    private let renderTimer = RenderLoopTimerBox()
    private let stateObserverBox: StateObserverBox?
    private var lastFrameTime: CFTimeInterval = 0
    private var lastRenderTime: CFTimeInterval = 0
    private var lastLayoutBounds: CGRect = .zero
    private var isPaused: Bool = false
    internal var primaryPreferredWidthConstraint: NSLayoutConstraint?
    internal var onPrimaryWindowDetached: (() -> Void)?

    // Mouse interaction state for Desktop Preview Window clicking / scrubbing / instrument playing.
    private static var nextMouseThereminVoiceID: UInt64 = (1 << 60)

    private var mouseDownLocation: CGPoint?
    private var mouseInitialTarget: BarHitTarget = .none
    private var mouseMaxMovement: CGFloat = 0
    private var mouseIsScrubbing: Bool = false
    private var mouseSwipeTriggered: Bool = false
    private var activeMousePianoNote: Int? = nil
    private var activeMouseDrumPad: Int? = nil
    private var activeMouseGuitarFret: Int? = nil
    private var activeMouseThereminVoiceID: UInt64? = nil
    private var activeMouseDJPad: Int? = nil
    private var mouseInstrumentDragKind: InstrumentKind? = nil

    public override var isOpaque: Bool { true }
    public override var acceptsFirstResponder: Bool { false }

    public init(
        frame frameRect: NSRect,
        renderer: BarRendererProtocol,
        stateStore: BarStateStore = .shared,
        isPrimaryCanvas: Bool = true
    ) {
        self.renderer = renderer
        self.stateStore = stateStore
        self.gestureEngine = GestureEngine(stateStore: stateStore, renderer: renderer)
        self.isPrimaryCanvas = isPrimaryCanvas
        self.stateObserverBox = isPrimaryCanvas ? nil : StateObserverBox(stateStore: stateStore)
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

        let stateHandler: @Sendable (Bool) -> Void = { [weak self] needsContinuous in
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

        if isPrimaryCanvas {
            stateStore.onStateChanged = stateHandler
        } else {
            stateObserverBox?.register(stateHandler)
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("BarCanvasView does not support NSCoder initialization.")
    }

    // MARK: - View Layout & Lifecycle

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return !isPrimaryCanvas
    }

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
        if let win = window {
            // Snap 1:1 to the actual physical Touch Bar NSWindow width (1004 pt on 16"/M1/M2, 1085 pt on 2016–2019 no-Esc).
            if isPrimaryCanvas,
               let widthConstraint = primaryPreferredWidthConstraint,
               win.frame.width >= 600.0 && win.frame.width <= 1600.0,
               abs(widthConstraint.constant - win.frame.width) > 0.5 {
                widthConstraint.constant = win.frame.width
                needsLayout = true
            }
            if bounds.width > 1 && bounds.height > 1 {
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
        } else {
            releaseActiveMouseInstrumentVoice()
            if isPrimaryCanvas {
                gestureEngine.reset()
                onPrimaryWindowDetached?()
            } else {
                renderTimer.stop()
            }
        }
    }

    /// Suspends the 60 Hz render loop (used when Touch Bar or Preview Window is dismissed).
    public func pauseRendering() {
        isPaused = true
        releaseActiveMouseInstrumentVoice()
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

    // MARK: - Mouse Interaction (Desktop Preview Window)

    private func localPoint(from event: NSEvent) -> CGPoint {
        let raw = convert(event.locationInWindow, from: nil)
        if !isPrimaryCanvas, let t = superview?.layer?.sublayerTransform,
           t.m11 > 0.01, t.m22 > 0.01,
           (abs(t.m11 - 1.0) > 0.001 || abs(t.m22 - 1.0) > 0.001) {
            return CGPoint(
                x: max(0, min(bounds.width, raw.x / t.m11)),
                y: max(0, min(bounds.height, raw.y / t.m22))
            )
        }
        return raw
    }

    private func resetNormalMouseState() {
        mouseDownLocation = nil
        mouseInitialTarget = .none
        mouseMaxMovement = 0
        mouseIsScrubbing = false
        mouseSwipeTriggered = false
    }

    private var hasActiveMouseInstrumentState: Bool {
        activeMousePianoNote != nil
            || activeMouseDrumPad != nil
            || activeMouseGuitarFret != nil
            || activeMouseThereminVoiceID != nil
            || activeMouseDJPad != nil
            || mouseInstrumentDragKind != nil
    }

    private static func allocateMouseThereminVoiceID() -> UInt64 {
        let id = nextMouseThereminVoiceID
        nextMouseThereminVoiceID &+= 1
        if nextMouseThereminVoiceID < (1 << 60) {
            nextMouseThereminVoiceID = (1 << 60)
        }
        return id
    }

    private func releaseActiveMousePianoNote() {
        guard let note = activeMousePianoNote else { return }
        activeMousePianoNote = nil
        stateStore.systemDelegate?.pianoNoteOff(midiNote: note)
        wakeIfAnimating()
    }

    private func releaseActiveMouseDrumPad() {
        guard let pad = activeMouseDrumPad else { return }
        activeMouseDrumPad = nil
        stateStore.systemDelegate?.drumPadRelease(index: pad)
        wakeIfAnimating()
    }

    private func releaseActiveMouseGuitarFret() {
        guard let fret = activeMouseGuitarFret else { return }
        activeMouseGuitarFret = nil
        stateStore.systemDelegate?.guitarRelease(fret: fret)
        wakeIfAnimating()
    }

    private func releaseActiveMouseThereminVoice() {
        guard let voiceID = activeMouseThereminVoiceID else { return }
        activeMouseThereminVoiceID = nil
        stateStore.systemDelegate?.thereminVoiceEnded(id: voiceID)
        wakeIfAnimating()
    }

    private func releaseActiveMouseDJPad() {
        guard let pad = activeMouseDJPad else { return }
        activeMouseDJPad = nil
        stateStore.systemDelegate?.djPadRelease(index: pad)
        wakeIfAnimating()
    }

    private func releaseActiveMouseInstrumentVoice() {
        releaseActiveMousePianoNote()
        releaseActiveMouseDrumPad()
        releaseActiveMouseGuitarFret()
        releaseActiveMouseThereminVoice()
        releaseActiveMouseDJPad()
        mouseInstrumentDragKind = nil
    }

    private func resolveMouseThereminCoordinates(
        at loc: CGPoint,
        state: BarRenderState
    ) -> (normX: Float, normY: Float)? {
        let directHit = renderer.hitTestAction(at: loc, state: state)
        if case .thereminSurface(let normX, let normY) = directHit {
            return (max(0.0, min(1.0, normX)), max(0.0, min(1.0, normY)))
        }
        // Keep continuous XY glide smooth if the mouse drifts slightly above/below the 30pt strip over the ribbon.
        if directHit == .none && loc.x >= 0 && loc.x <= bounds.width {
            let probe = CGPoint(x: loc.x, y: bounds.midY)
            if case .thereminSurface(let normX, _) = renderer.hitTestAction(at: probe, state: state) {
                let normY = Float(max(0.0, min(1.0, loc.y / max(1.0, bounds.height))))
                return (max(0.0, min(1.0, normX)), normY)
            }
        }
        return nil
    }

    public override func mouseDown(with event: NSEvent) {
        let loc = localPoint(from: event)
        guard bounds.contains(loc) else { return }

        var currentState = stateStore.state
        if GestureEngine.isInstrumentSurfaceActive(currentState) {
            resetNormalMouseState()
            releaseActiveMouseInstrumentVoice()
            if stateStore.hasTransientAnimation {
                stateStore.dismissTransientAnimations()
                currentState = stateStore.state
            }

            let target = renderer.hitTestAction(at: loc, state: currentState)
            switch target {
            case .pianoKey(let note):
                activeMousePianoNote = note
                mouseInstrumentDragKind = .piano
                stateStore.systemDelegate?.pianoNoteOn(midiNote: note, velocity: 0.92)
                wakeIfAnimating()
            case .drumPad(let index):
                activeMouseDrumPad = index
                mouseInstrumentDragKind = .drums
                stateStore.systemDelegate?.drumPadHit(index: index, velocity: 0.95)
                wakeIfAnimating()
            case .guitarFret(let index):
                activeMouseGuitarFret = index
                mouseInstrumentDragKind = .guitar
                stateStore.systemDelegate?.guitarPluck(fret: index, velocity: 0.92)
                wakeIfAnimating()
            case .thereminSurface(let normX, let normY):
                let voiceID = Self.allocateMouseThereminVoiceID()
                activeMouseThereminVoiceID = voiceID
                mouseInstrumentDragKind = .theremin
                let clampedX = max(0.0, min(1.0, normX))
                let clampedY = max(0.0, min(1.0, normY))
                stateStore.systemDelegate?.thereminVoiceBegan(id: voiceID, normX: clampedX, normY: clampedY)
                wakeIfAnimating()
            case .djPad(let index):
                activeMouseDJPad = index
                mouseInstrumentDragKind = .dj
                stateStore.systemDelegate?.djPadPress(index: index, velocity: 0.95)
                wakeIfAnimating()
            case .instrumentExit:
                stateStore.systemDelegate?.exitInstrumentMode()
                wakeIfAnimating()
            case .instrumentSelect(let kind):
                stateStore.systemDelegate?.selectInstrument(kind)
                wakeIfAnimating()
            case .instrumentOctaveDown:
                stateStore.systemDelegate?.instrumentShiftOctave(delta: -1)
                wakeIfAnimating()
            case .instrumentOctaveUp:
                stateStore.systemDelegate?.instrumentShiftOctave(delta: 1)
                wakeIfAnimating()
            case .instrumentToneCycle:
                stateStore.systemDelegate?.instrumentCycleTone()
                wakeIfAnimating()
            case .instrumentJamSyncToggle:
                stateStore.systemDelegate?.instrumentToggleJamSync()
                wakeIfAnimating()
            case .instrumentAutoTuneToggle:
                stateStore.systemDelegate?.instrumentToggleAutoTune()
                wakeIfAnimating()
            default:
                break
            }
            return
        }

        releaseActiveMouseInstrumentVoice()
        mouseDownLocation = loc
        mouseMaxMovement = 0
        mouseIsScrubbing = false
        mouseSwipeTriggered = false
        mouseInitialTarget = renderer.hitTestAction(at: loc, state: currentState)
    }

    public override func mouseDragged(with event: NSEvent) {
        let currentState = stateStore.state
        if GestureEngine.isInstrumentSurfaceActive(currentState) {
            guard let dragKind = mouseInstrumentDragKind else { return }
            if dragKind != currentState.instrument.kind {
                releaseActiveMouseInstrumentVoice()
                return
            }

            let loc = localPoint(from: event)
            switch dragKind {
            case .piano:
                guard bounds.contains(loc) else {
                    releaseActiveMousePianoNote()
                    return
                }
                let target = renderer.hitTestAction(at: loc, state: currentState)
                if case .pianoKey(let newNote) = target {
                    if let oldNote = activeMousePianoNote {
                        if newNote != oldNote {
                            stateStore.systemDelegate?.pianoNoteOff(midiNote: oldNote)
                            activeMousePianoNote = newNote
                            stateStore.systemDelegate?.pianoNoteOn(midiNote: newNote, velocity: 0.85)
                            wakeIfAnimating()
                        }
                    } else {
                        activeMousePianoNote = newNote
                        stateStore.systemDelegate?.pianoNoteOn(midiNote: newNote, velocity: 0.85)
                        wakeIfAnimating()
                    }
                } else {
                    releaseActiveMousePianoNote()
                }

            case .drums:
                guard bounds.contains(loc) else {
                    releaseActiveMouseDrumPad()
                    return
                }
                let target = renderer.hitTestAction(at: loc, state: currentState)
                if case .drumPad(let newPad) = target {
                    if let oldPad = activeMouseDrumPad {
                        if newPad != oldPad {
                            stateStore.systemDelegate?.drumPadRelease(index: oldPad)
                            activeMouseDrumPad = newPad
                            stateStore.systemDelegate?.drumPadHit(index: newPad, velocity: 0.90)
                            wakeIfAnimating()
                        }
                    } else {
                        activeMouseDrumPad = newPad
                        stateStore.systemDelegate?.drumPadHit(index: newPad, velocity: 0.90)
                        wakeIfAnimating()
                    }
                } else {
                    releaseActiveMouseDrumPad()
                }

            case .guitar:
                guard bounds.contains(loc) else {
                    releaseActiveMouseGuitarFret()
                    return
                }
                let target = renderer.hitTestAction(at: loc, state: currentState)
                if case .guitarFret(let newFret) = target {
                    if let oldFret = activeMouseGuitarFret {
                        if newFret != oldFret {
                            stateStore.systemDelegate?.guitarRelease(fret: oldFret)
                            activeMouseGuitarFret = newFret
                            stateStore.systemDelegate?.guitarPluck(fret: newFret, velocity: 0.82)
                            wakeIfAnimating()
                        }
                    } else {
                        activeMouseGuitarFret = newFret
                        stateStore.systemDelegate?.guitarPluck(fret: newFret, velocity: 0.82)
                        wakeIfAnimating()
                    }
                } else {
                    releaseActiveMouseGuitarFret()
                }

            case .theremin:
                if let (normX, normY) = resolveMouseThereminCoordinates(at: loc, state: currentState) {
                    if let voiceID = activeMouseThereminVoiceID {
                        stateStore.systemDelegate?.thereminVoiceMoved(id: voiceID, normX: normX, normY: normY)
                    } else {
                        let voiceID = Self.allocateMouseThereminVoiceID()
                        activeMouseThereminVoiceID = voiceID
                        stateStore.systemDelegate?.thereminVoiceBegan(id: voiceID, normX: normX, normY: normY)
                    }
                    wakeIfAnimating()
                } else {
                    releaseActiveMouseThereminVoice()
                }

            case .dj:
                guard bounds.contains(loc) else {
                    releaseActiveMouseDJPad()
                    return
                }
                let target = renderer.hitTestAction(at: loc, state: currentState)
                if case .djPad(let newPad) = target {
                    if let oldPad = activeMouseDJPad {
                        if newPad != oldPad {
                            stateStore.systemDelegate?.djPadRelease(index: oldPad)
                            activeMouseDJPad = newPad
                            stateStore.systemDelegate?.djPadPress(index: newPad, velocity: 0.90)
                            wakeIfAnimating()
                        }
                    } else {
                        activeMouseDJPad = newPad
                        stateStore.systemDelegate?.djPadPress(index: newPad, velocity: 0.90)
                        wakeIfAnimating()
                    }
                } else {
                    releaseActiveMouseDJPad()
                }
            }
            return
        }

        if hasActiveMouseInstrumentState {
            releaseActiveMouseInstrumentVoice()
            return
        }

        guard let startLoc = mouseDownLocation else { return }
        let loc = localPoint(from: event)
        let dx = loc.x - startLoc.x
        let dy = loc.y - startLoc.y
        mouseMaxMovement = max(mouseMaxMovement, hypot(dx, dy))

        if mouseIsScrubbing {
            gestureEngine.performMediaScrub(at: loc, in: self)
            wakeIfAnimating()
        } else if case .mediaScrub = mouseInitialTarget, abs(dx) >= 4.0 {
            if stateStore.hasTransientAnimation {
                stateStore.dismissTransientAnimations()
            }
            mouseIsScrubbing = true
            gestureEngine.performMediaScrub(at: loc, in: self)
            wakeIfAnimating()
        } else if !mouseSwipeTriggered,
                  case .mediaPlayPause = mouseInitialTarget,
                  abs(dx) >= GestureEngine.mediaTrackSwipeThreshold {
            if stateStore.hasTransientAnimation {
                stateStore.dismissTransientAnimations()
            }
            mouseSwipeTriggered = true
            gestureEngine.triggerMediaTrackSwipe(dx: dx)
            wakeIfAnimating()
        }
    }

    public override func mouseUp(with event: NSEvent) {
        if hasActiveMouseInstrumentState || GestureEngine.isInstrumentSurfaceActive(stateStore.state) {
            releaseActiveMouseInstrumentVoice()
            resetNormalMouseState()
            return
        }

        guard let startLoc = mouseDownLocation else { return }
        let loc = localPoint(from: event)
        let initialTarget = mouseInitialTarget
        let maxMove = mouseMaxMovement
        let wasScrubbing = mouseIsScrubbing
        let wasSwipe = mouseSwipeTriggered

        resetNormalMouseState()

        if wasScrubbing || wasSwipe {
            return
        }

        let barWidth = bounds.width > 10.0 ? bounds.width : 1004.0
        let dx = loc.x - startLoc.x
        if case .mediaPlayPause = initialTarget, abs(dx) >= GestureEngine.mediaTrackSwipeThreshold {
            if stateStore.hasTransientAnimation {
                stateStore.dismissTransientAnimations()
            }
            gestureEngine.triggerMediaTrackSwipe(dx: dx)
            wakeIfAnimating()
            return
        }

        // Tap-to-skip: cancel any active transient HUD / Demo Aurora and execute the underlying target immediately.
        let dismissed = stateStore.hasTransientAnimation ? stateStore.dismissTransientAnimations() : TransientAnimationSnapshot()

        var target = renderer.hitTestAction(at: loc, state: stateStore.state)
        if target == .none && maxMove < 12.0 {
            target = initialTarget
        }

        if case .telemetryPeek = dismissed.hadHUD, target == .telemetryPeek {
            let normalizedX = Float(max(0.0, min(1.0, loc.x / max(1.0, barWidth))))
            stateStore.triggerTouchRipple(normalizedX: normalizedX)
            wakeIfAnimating()
            return
        }

        guard target != .none else {
            if dismissed.wasActive {
                let normalizedX = Float(max(0.0, min(1.0, loc.x / max(1.0, barWidth))))
                stateStore.triggerTouchRipple(normalizedX: normalizedX)
                wakeIfAnimating()
            }
            return
        }

        gestureEngine.executeHitTarget(target, at: loc, barWidth: barWidth, triggerRipple: true)
        wakeIfAnimating()
    }

    public override func rightMouseDown(with event: NSEvent) {
        guard !isPrimaryCanvas else {
            super.rightMouseDown(with: event)
            return
        }
        let loc = localPoint(from: event)
        let target = renderer.hitTestAction(at: loc, state: stateStore.state)
        if case .app(let bundleId) = target {
            let barWidth = bounds.width > 10.0 ? bounds.width : 1004.0
            gestureEngine.triggerAppLongPress(bundleId: bundleId, at: loc, barWidth: barWidth)
            wakeIfAnimating()
        } else {
            super.rightMouseDown(with: event)
        }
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

        let storeKey = ObjectIdentifier(stateStore)
        let currentState: BarRenderState
        if isPrimaryCanvas {
            Self.lastPrimaryAdvanceTime[storeKey] = now
            currentState = stateStore.advanceAnimation(dt: dt)
        } else {
            // Avoid double-advancing animationTime when primary Touch Bar is actively ticking;
            // still advance smoothly if primary is paused/hidden or on non-Touch-Bar Macs.
            let lastPrimary = Self.lastPrimaryAdvanceTime[storeKey] ?? 0
            if now - lastPrimary > 0.05 {
                currentState = stateStore.advanceAnimation(dt: dt)
            } else {
                currentState = stateStore.state
            }
        }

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
    var appNotificationTokens: [NSObjectProtocol] = []
    var configObserverID: UUID?
    var representWorkItem: DispatchWorkItem?

    func cancelRepresent() {
        representWorkItem?.cancel()
        representWorkItem = nil
    }

    deinit {
        representWorkItem?.cancel()
        if let configObserverID {
            BarConfigStore.shared.removeObserver(configObserverID)
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceTokens {
            wsCenter.removeObserver(token)
        }
        let distCenter = DistributedNotificationCenter.default()
        for token in distributedTokens {
            distCenter.removeObserver(token)
        }
        let defaultCenter = NotificationCenter.default
        for token in appNotificationTokens {
            defaultCenter.removeObserver(token)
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

    private nonisolated static let modelsWithoutPhysicalEscape: Set<String> = [
        "MacBookPro13,2", // 13" 2016 Touch Bar
        "MacBookPro13,3", // 15" 2016 Touch Bar
        "MacBookPro14,2", // 13" 2017 Touch Bar
        "MacBookPro14,3", // 15" 2017 Touch Bar
        "MacBookPro15,1", // 15" 2018 / 2019 Touch Bar
        "MacBookPro15,2", // 13" 2018 / 2019 Touch Bar (4 TB3)
        "MacBookPro15,3", // 15" 2019 Vega Touch Bar
        "MacBookPro15,4", // 13" 2019 Touch Bar (2 TB3)
    ]

    /// Reads the Mac hardware model identifier (e.g. `"MacBookPro16,1"`, `"MacBookPro17,1"`, `"Mac14,7"`).
    public nonisolated static func detectHardwareModel() -> String {
        var size: Int = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 else {
            return ""
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else {
            return ""
        }
        if let nulIndex = buffer.firstIndex(of: 0) {
            return String(decoding: buffer[..<nulIndex].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return String(decoding: buffer.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Returns `true` for 2016-2019 Touch Bar MacBook Pros that lack a physical Escape key,
    /// and `false` for 16" 2019 (`MacBookPro16,1`), 13" 2020 Intel (`MacBookPro16,2`/`16,3`),
    /// 13" M1 (`MacBookPro17,1`), 13" M2 (`Mac14,7`), and all other Macs.
    public nonisolated static func modelLacksPhysicalEscape(_ model: String = detectHardwareModel()) -> Bool {
        modelsWithoutPhysicalEscape.contains(model)
    }

    /// Resolves whether the software virtual Escape key should be rendered on the Touch Bar.
    public nonisolated static func computeNeedsVirtualEsc(
        configMode: String = BarConfigStore.shared.current.virtualEscMode
    ) -> Bool {
        switch configMode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "always":
            return true
        case "never":
            return false
        default:
            return modelLacksPhysicalEscape()
        }
    }

    public let canvasView: BarCanvasView
    public let trayIdentifier: String
    public private(set) var isPresented: Bool = false

    public var currentCanvasBounds: CGRect {
        canvasView.bounds
    }

    /// `true` when the primary hardware Touch Bar view is attached to a visible DFR window.
    public var isCanvasWindowVisible: Bool {
        guard let win = canvasView.window else { return false }
        return win.isVisible
    }

    private nonisolated let gestureEngineRef: GestureEngine
    private var touchBar: NSTouchBar?
    private var shouldBePresented: Bool = false
    private var lastDetachRepresentTime: CFTimeInterval = 0
    private let observers = SessionObserverBag()

    public init(
        renderer: BarRendererProtocol,
        stateStore: BarStateStore = .shared,
        trayIdentifier: String = TouchBarSessionController.defaultTrayIdentifier
    ) {
        let initialSize = BarOSGetTouchBarPlacementSize()
        let initialWidth = initialSize.width > 100.0 ? initialSize.width : 1004.0
        let initialHeight = initialSize.height > 10.0 ? initialSize.height : 30.0
        let view = BarCanvasView(
            frame: NSRect(x: 0, y: 0, width: initialWidth, height: initialHeight),
            renderer: renderer,
            stateStore: stateStore,
            isPrimaryCanvas: true
        )
        self.canvasView = view
        self.gestureEngineRef = view.gestureEngine
        self.trayIdentifier = trayIdentifier
        super.init()
        configureCanvasConstraints()
        applyVirtualEscSetting(configMode: BarConfigStore.shared.current.virtualEscMode)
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
        applyVirtualEscSetting(configMode: BarConfigStore.shared.current.virtualEscMode)
        registerLifecycleObservers()
    }

    // MARK: - Public Controls

    /// Presents BarOS across the full Touch Bar width without the system close box.
    public func present() {
        shouldBePresented = true
        observers.cancelRepresent()
        guard BarOSHasDFRHardware() else {
            isPresented = false
            canvasView.pauseRendering()
            return
        }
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

    private func applyVirtualEscSetting(configMode: String) {
        let needsEsc = Self.computeNeedsVirtualEsc(configMode: configMode)
        let store = canvasView.stateStore
        store.update { state in
            state.needsVirtualEsc = needsEsc
        }
        if store !== BarStateStore.shared {
            BarStateStore.shared.update { state in
                state.needsVirtualEsc = needsEsc
            }
        }
    }

    private func configureCanvasConstraints() {
        let placementSize = BarOSGetTouchBarPlacementSize()
        let targetWidth = placementSize.width > 100.0 ? placementSize.width : 1004.0
        let targetHeight = placementSize.height > 10.0 ? placementSize.height : 30.0

        canvasView.translatesAutoresizingMaskIntoConstraints = false
        canvasView.heightAnchor.constraint(equalToConstant: targetHeight).isActive = true

        // Match the exact physical Touch Bar placement width (1004 pt on 16"/M1/M2, 1085 pt on 2016–2019 no-Esc)
        // using .defaultLow priority so NSTouchBar's layout engine binds 1:1 to the physical window width
        // without clipping the far-right clock & instruments button beyond the OLED bezel.
        let widthPref = canvasView.widthAnchor.constraint(equalToConstant: targetWidth)
        widthPref.priority = .defaultLow
        widthPref.isActive = true
        canvasView.primaryPreferredWidthConstraint = widthPref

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
        NSApplication.shared.isAutomaticCustomizeTouchBarMenuItemEnabled = false

        let store = canvasView.stateStore
        observers.configObserverID = BarConfigStore.shared.addObserver { cfg in
            let needsEsc = TouchBarSessionController.computeNeedsVirtualEsc(configMode: cfg.virtualEscMode)
            store.update { state in
                state.needsVirtualEsc = needsEsc
            }
            if store !== BarStateStore.shared {
                BarStateStore.shared.update { state in
                    state.needsVirtualEsc = needsEsc
                }
            }
        }

        // If another system modal or window focus change detaches the Touch Bar window while BarOS
        // should stay presented, politely re-assert once (rate-limited so we never fight Touch ID / ⌘⇧5).
        canvasView.onPrimaryWindowDetached = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.shouldBePresented else { return }
                let now = CACurrentMediaTime()
                guard now - self.lastDetachRepresentTime >= 1.5 else { return }
                self.lastDetachRepresentTime = now
                self.scheduleRePresentationAfterSystemEvent(delay: 0.45, onlyIfDetached: true)
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        let wakeToken = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleRePresentationAfterSystemEvent(delay: 0.45)
            }
        }
        let screenWakeToken = wsCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleRePresentationAfterSystemEvent(delay: 0.45)
            }
        }
        // Keep BarOS + always-on clock + global gestures pinned when entering/exiting macOS Full Screen Spaces.
        let spaceToken = wsCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleRePresentationAfterSystemEvent(delay: 0.25)
            }
        }
        // If switching between any macOS apps (Handy, Chrome, Safari, V3 Code, Full Screen, etc.)
        // left BarOS's hardware Touch Bar displaced, immediately restore it so gestures keep working globally.
        let appSwitchToken = wsCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.shouldBePresented else { return }
                if !self.isCanvasWindowVisible {
                    self.scheduleRePresentationAfterSystemEvent(delay: 0.14, onlyIfDetached: true)
                }
            }
        }
        observers.workspaceTokens = [wakeToken, screenWakeToken, spaceToken, appSwitchToken]

        // Keep BarOS's full-width Touch Bar & gestures active even while BarOS's own Settings or Preview
        // window is open and focused (prevents AppKit's key window responder chain from hiding the modal bar).
        let defaultCenter = NotificationCenter.default
        let appBecomeActiveToken = defaultCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleRePresentationAfterSystemEvent(delay: 0.08)
            }
        }
        let appResignActiveToken = defaultCenter.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleRePresentationAfterSystemEvent(delay: 0.12)
            }
        }
        let winBecomeKeyToken = defaultCenter.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let winObj = note.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self, self.shouldBePresented else { return }
                if let win = winObj, win === self.canvasView.window {
                    return
                }
                self.scheduleRePresentationAfterSystemEvent(delay: 0.08)
            }
        }
        let winWillCloseToken = defaultCenter.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let winObj = note.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self, self.shouldBePresented else { return }
                if let win = winObj, win === self.canvasView.window {
                    return
                }
                self.scheduleRePresentationAfterSystemEvent(delay: 0.10)
            }
        }
        observers.appNotificationTokens = [
            appBecomeActiveToken,
            appResignActiveToken,
            winBecomeKeyToken,
            winWillCloseToken
        ]

        let distCenter = DistributedNotificationCenter.default()
        let unlockToken = distCenter.addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleRePresentationAfterSystemEvent(delay: 0.45)
            }
        }
        observers.distributedTokens = [unlockToken]
    }

    private func scheduleRePresentationAfterSystemEvent(
        delay: TimeInterval = 0.45,
        onlyIfDetached: Bool = false
    ) {
        guard shouldBePresented else { return }
        observers.cancelRepresent()

        // Allow TouchBarServer / ControlStrip a brief moment to finish reinitializing the DFR panel.
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.shouldBePresented else { return }
                if onlyIfDetached && self.isCanvasWindowVisible {
                    return
                }
                guard BarOSHasDFRHardware() else {
                    self.isPresented = false
                    self.canvasView.pauseRendering()
                    return
                }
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
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }
}
