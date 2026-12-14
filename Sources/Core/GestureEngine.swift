import Foundation
import AppKit
import CoreGraphics
import QuartzCore

/// Raw multi-touch gesture recognizer for `NSTouchTypeDirect` touches on the 1004x30 pt Touch Bar.
///
/// Supported gestures:
/// - **2-finger horizontal slide anywhere:** continuous volume control (full 0..1 sweep across ~45% width)
///   with HUD feedback and light alignment haptic detents every ~6% step.
/// - **3-finger horizontal slide anywhere:** continuous display brightness control + HUD feedback.
/// - **2-finger tap (< 260ms, < 14pt movement):** play/pause toggle + brief toast HUD.
/// - **1-finger tap / drag:** hit-tests `BarRendererProtocol.hitTestAction(at:state:)` for `.mediaScrub`
///   continuous scrubbing, or taps on `.app`, `.mediaPlayPause`, `.notification`, `.actionSlot`.
/// - **Anti-typo palm rejection:** ignores 1-finger grazing taps (< 35ms contact or within 140ms of a
///   recorded keystroke) while never blocking 2-finger or 3-finger gestures.
public final class GestureEngine: @unchecked Sendable {

    // MARK: - Tuning Constants

    /// Fraction of the Touch Bar width corresponding to a full 0.0 -> 1.0 volume/brightness sweep.
    public static let sweepWidthFraction: CGFloat = 0.45

    /// Haptic detent step for volume / brightness slides (~6%).
    public static let hapticDetentStep: Float = 0.06

    /// Maximum duration (seconds) for a 2-finger tap.
    public static let twoFingerTapMaxDuration: TimeInterval = 0.260

    /// Maximum displacement (points) for a 2-finger tap.
    public static let twoFingerTapMaxMovement: CGFloat = 14.0

    /// Horizontal centroid travel (points) to promote a 2-finger hold into a volume slide.
    private static let twoFingerSlideThreshold: CGFloat = 9.0

    /// Minimum contact duration (seconds) for a 1-finger tap (rejects < 35ms grazing touches).
    public static let minSingleTapDuration: TimeInterval = 0.035

    /// Palm-rejection window (seconds) after typing during which 1-finger taps are ignored.
    public static let typingPalmRejectWindow: TimeInterval = 0.140

    /// Maximum displacement (points) for a 1-finger tap.
    private static let singleTapMaxMovement: CGFloat = 18.0

    /// Horizontal travel (points) to begin continuous `.mediaScrub` dragging.
    private static let mediaScrubDragThreshold: CGFloat = 4.0

    /// Default physical Touch Bar width on MacBook Pro 16" 2019.
    private static let fallbackBarWidth: CGFloat = 1004.0

    // MARK: - Internal Types

    private struct TouchID: Hashable {
        private let identity: AnyObject
        private let cachedHash: Int

        init(_ raw: any NSObjectProtocol & NSCopying) {
            let copied = raw.copy(with: nil) as AnyObject
            self.identity = copied
            self.cachedHash = raw.hash
        }

        static func == (lhs: TouchID, rhs: TouchID) -> Bool {
            if lhs.identity === rhs.identity { return true }
            return (lhs.identity as? NSObjectProtocol)?.isEqual(rhs.identity) ?? false
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(cachedHash)
        }
    }

    private struct TrackedTouch {
        let startLocation: CGPoint
        var currentLocation: CGPoint
        let startTime: TimeInterval
        var maxDistanceFromStart: CGFloat
    }

    private enum GestureMode {
        case idle
        case singleFingerCandidate
        case mediaScrubbing
        case twoFingerPending
        case twoFingerVolumeSlide
        case threeFingerBrightnessSlide
        case multiFingerSettling
    }

    // MARK: - Properties

    private let stateStore: BarStateStore
    private let renderer: BarRendererProtocol

    private let keystrokeLock = NSLock()
    private var lastKeystrokeUptime: TimeInterval = -1

    // Main-thread touch session state.
    private var activeTouches: [TouchID: TrackedTouch] = [:]
    private var mode: GestureMode = .idle
    private var sessionStartTime: TimeInterval = 0
    private var maxFingerCountInSession: Int = 0

    // Single-finger state.
    private var initialSingleTarget: BarHitTarget = .none
    private var singleTouchStartLocation: CGPoint = .zero
    private var singleTouchStartTime: TimeInterval = 0
    private var singleTouchMaxMovement: CGFloat = 0

    // Multi-finger state.
    private var twoFingerStartCentroidX: CGFloat = 0
    private var twoFingerMaxMovement: CGFloat = 0
    private var lastCentroidX: CGFloat = 0
    private var lastHapticVolumeAnchor: Float?
    private var lastHapticBrightnessAnchor: Float?

    // MARK: - Initialization

    public init(stateStore: BarStateStore = .shared, renderer: BarRendererProtocol) {
        self.stateStore = stateStore
        self.renderer = renderer
    }

    // MARK: - Anti-Typo Keystroke Tracking (Thread-Safe)

    /// Records the timestamp of a keyboard keyDown event for anti-typo 1-finger palm rejection.
    /// Accepts `NSEvent.timestamp`, `CACurrentMediaTime()`, `ProcessInfo.processInfo.systemUptime`,
    /// or Unix epoch (`Date().timeIntervalSince1970`) timestamps. Thread-safe.
    public func recordKeystroke(at timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let normalized = Self.normalizeToUptime(timestamp)
        keystrokeLock.lock()
        if normalized > lastKeystrokeUptime {
            lastKeystrokeUptime = normalized
        }
        keystrokeLock.unlock()
    }

    // MARK: - Touch Lifecycle (Main Actor)

    @MainActor
    public func reset() {
        activeTouches.removeAll()
        resetSessionFields()
        publishTouchState(activeCount: 0, centroidX: nil, barWidth: Self.fallbackBarWidth)
    }

    @MainActor
    public func handleTouchesBegan(with event: NSEvent, in view: NSView) {
        let now = eventTimestamp(event)
        let barWidth = effectiveBarWidth(for: view)

        // Reconcile against AppKit's authoritative active touching set to avoid ghost touches.
        let touchingSet = directTouches(from: event, matching: .touching, in: view)
        let touchingIDs = Set(touchingSet.map { TouchID($0.identity) })
        activeTouches = activeTouches.filter { touchingIDs.contains($0.key) }

        let began = directTouches(from: event, matching: .began, in: view)
        for touch in began {
            let id = TouchID(touch.identity)
            let loc = touch.location(in: view)
            activeTouches[id] = TrackedTouch(
                startLocation: loc,
                currentLocation: loc,
                startTime: now,
                maxDistanceFromStart: 0
            )
        }

        // Also ensure every touching finger exists in activeTouches.
        for touch in touchingSet {
            let id = TouchID(touch.identity)
            if activeTouches[id] == nil {
                let loc = touch.location(in: view)
                activeTouches[id] = TrackedTouch(
                    startLocation: loc,
                    currentLocation: loc,
                    startTime: now,
                    maxDistanceFromStart: 0
                )
            }
        }

        let count = activeTouches.count
        guard count > 0 else { return }

        if mode == .idle {
            sessionStartTime = now
            maxFingerCountInSession = count
        } else {
            maxFingerCountInSession = max(maxFingerCountInSession, count)
        }

        if count >= 3 {
            // 3+ fingers always promote cleanly to brightness slide (never blocked by palm rejection).
            mode = .threeFingerBrightnessSlide
            lastCentroidX = currentCentroidX()
            lastHapticBrightnessAnchor = nil
        } else if count == 2 {
            switch mode {
            case .idle, .singleFingerCandidate, .mediaScrubbing:
                mode = .twoFingerPending
                let cx = currentCentroidX()
                twoFingerStartCentroidX = cx
                twoFingerMaxMovement = 0
                lastCentroidX = cx
                lastHapticVolumeAnchor = nil
            case .twoFingerPending, .twoFingerVolumeSlide, .threeFingerBrightnessSlide, .multiFingerSettling:
                lastCentroidX = currentCentroidX()
            }
        } else if count == 1 && mode == .idle {
            if let only = activeTouches.values.first {
                mode = .singleFingerCandidate
                singleTouchStartLocation = only.startLocation
                singleTouchStartTime = now
                singleTouchMaxMovement = 0
                initialSingleTarget = renderer.hitTestAction(at: only.startLocation, state: stateStore.state)
            }
        }

        publishTouchState(activeCount: count, centroidX: currentCentroidX(), barWidth: barWidth)
    }

    @MainActor
    public func handleTouchesMoved(with event: NSEvent, in view: NSView) {
        let barWidth = effectiveBarWidth(for: view)
        let touchingSet = directTouches(from: event, matching: .touching, in: view)
        let touchingIDs = Set(touchingSet.map { TouchID($0.identity) })
        activeTouches = activeTouches.filter { touchingIDs.contains($0.key) }

        for touch in touchingSet {
            let id = TouchID(touch.identity)
            let loc = touch.location(in: view)
            if var tracked = activeTouches[id] {
                tracked.currentLocation = loc
                let dist = hypot(loc.x - tracked.startLocation.x, loc.y - tracked.startLocation.y)
                if dist > tracked.maxDistanceFromStart {
                    tracked.maxDistanceFromStart = dist
                }
                activeTouches[id] = tracked
            } else {
                activeTouches[id] = TrackedTouch(
                    startLocation: loc,
                    currentLocation: loc,
                    startTime: eventTimestamp(event),
                    maxDistanceFromStart: 0
                )
            }
        }

        let count = activeTouches.count
        guard count > 0 else {
            resetSessionFields()
            publishTouchState(activeCount: 0, centroidX: nil, barWidth: barWidth)
            return
        }

        let centroidX = currentCentroidX()
        let sweepWidth = max(120.0, barWidth * Self.sweepWidthFraction)

        switch mode {
        case .idle:
            break

        case .singleFingerCandidate:
            if count == 1, let only = activeTouches.values.first {
                let dx = only.currentLocation.x - singleTouchStartLocation.x
                let dy = only.currentLocation.y - singleTouchStartLocation.y
                let dist = hypot(dx, dy)
                if dist > singleTouchMaxMovement {
                    singleTouchMaxMovement = dist
                }
                if case .mediaScrub = initialSingleTarget, abs(dx) >= Self.mediaScrubDragThreshold {
                    mode = .mediaScrubbing
                    performMediaScrub(at: only.currentLocation, in: view)
                }
            }

        case .mediaScrubbing:
            if count == 1, let only = activeTouches.values.first {
                performMediaScrub(at: only.currentLocation, in: view)
            }

        case .twoFingerPending:
            if count >= 2 {
                let centroidTravel = abs(centroidX - twoFingerStartCentroidX)
                let fingerMax = activeTouches.values.map(\.maxDistanceFromStart).max() ?? 0
                twoFingerMaxMovement = max(twoFingerMaxMovement, max(centroidTravel, fingerMax))

                if centroidTravel >= Self.twoFingerSlideThreshold {
                    mode = .twoFingerVolumeSlide
                    lastCentroidX = centroidX
                    lastHapticVolumeAnchor = nil
                }
            }

        case .twoFingerVolumeSlide:
            if count == 2 {
                let dx = centroidX - lastCentroidX
                lastCentroidX = centroidX
                let delta = Float(dx / sweepWidth)
                if abs(delta) > 0.0001 {
                    applyVolumeSlide(delta: delta)
                }
            } else if count >= 3 {
                mode = .threeFingerBrightnessSlide
                lastCentroidX = centroidX
                lastHapticBrightnessAnchor = nil
            }

        case .threeFingerBrightnessSlide:
            if count >= 3 {
                let dx = centroidX - lastCentroidX
                lastCentroidX = centroidX
                let delta = Float(dx / sweepWidth)
                if abs(delta) > 0.0001 {
                    applyBrightnessSlide(delta: delta)
                }
            }

        case .multiFingerSettling:
            break
        }

        publishTouchState(activeCount: count, centroidX: centroidX, barWidth: barWidth)
    }

    @MainActor
    public func handleTouchesEnded(with event: NSEvent, in view: NSView) {
        let now = eventTimestamp(event)
        let barWidth = effectiveBarWidth(for: view)
        let endedTouches = directTouches(from: event, matching: .ended, in: view)

        var lastEndedLocation: CGPoint?
        for touch in endedTouches {
            let id = TouchID(touch.identity)
            let loc = touch.location(in: view)
            lastEndedLocation = loc
            if let tracked = activeTouches[id] {
                let dist = hypot(loc.x - tracked.startLocation.x, loc.y - tracked.startLocation.y)
                if mode == .singleFingerCandidate {
                    singleTouchMaxMovement = max(singleTouchMaxMovement, dist)
                } else if mode == .twoFingerPending {
                    twoFingerMaxMovement = max(twoFingerMaxMovement, dist)
                }
            }
            activeTouches.removeValue(forKey: id)
        }

        // Sync against remaining active touches.
        let remainingTouching = directTouches(from: event, matching: .touching, in: view)
        let remainingIDs = Set(remainingTouching.map { TouchID($0.identity) })
        activeTouches = activeTouches.filter { remainingIDs.contains($0.key) }

        let remainingCount = activeTouches.count

        switch mode {
        case .singleFingerCandidate:
            if remainingCount == 0 {
                let releasePoint = lastEndedLocation ?? singleTouchStartLocation
                handleSingleFingerTapRelease(at: releasePoint, now: now)
                resetSessionFields()
            }

        case .mediaScrubbing:
            if remainingCount == 0 {
                resetSessionFields()
            } else {
                mode = .multiFingerSettling
            }

        case .twoFingerPending:
            if remainingCount < 2 {
                let duration = now - sessionStartTime
                if maxFingerCountInSession == 2,
                   duration < Self.twoFingerTapMaxDuration,
                   twoFingerMaxMovement < Self.twoFingerTapMaxMovement {
                    triggerTwoFingerTapPlayPause()
                }
                if remainingCount == 0 {
                    resetSessionFields()
                } else {
                    mode = .multiFingerSettling
                }
            }

        case .twoFingerVolumeSlide:
            if remainingCount == 0 {
                resetSessionFields()
            } else if remainingCount < 2 {
                mode = .multiFingerSettling
            }

        case .threeFingerBrightnessSlide:
            if remainingCount == 0 {
                resetSessionFields()
            } else if remainingCount < 3 {
                mode = .multiFingerSettling
            }

        case .multiFingerSettling, .idle:
            if remainingCount == 0 {
                resetSessionFields()
            }
        }

        let centroid: CGFloat? = remainingCount > 0 ? currentCentroidX() : nil
        publishTouchState(activeCount: remainingCount, centroidX: centroid, barWidth: barWidth)
    }

    @MainActor
    public func handleTouchesCancelled(with event: NSEvent, in view: NSView) {
        let barWidth = effectiveBarWidth(for: view)
        let cancelled = directTouches(from: event, matching: .cancelled, in: view)
        for touch in cancelled {
            activeTouches.removeValue(forKey: TouchID(touch.identity))
        }

        let remainingTouching = directTouches(from: event, matching: .touching, in: view)
        let remainingIDs = Set(remainingTouching.map { TouchID($0.identity) })
        activeTouches = activeTouches.filter { remainingIDs.contains($0.key) }

        let remainingCount = activeTouches.count
        if remainingCount == 0 {
            resetSessionFields()
        } else {
            mode = .multiFingerSettling
        }

        let centroid: CGFloat? = remainingCount > 0 ? currentCentroidX() : nil
        publishTouchState(activeCount: remainingCount, centroidX: centroid, barWidth: barWidth)
    }

    // MARK: - Gesture Actions

    @MainActor
    private func applyVolumeSlide(delta: Float) {
        guard let delegate = stateStore.systemDelegate else { return }
        let result = delegate.adjustVolume(delta: delta)
        let clampedLevel = max(0.0, min(1.0, result.level))
        stateStore.showHUD(.volume(level: clampedLevel, muted: result.muted))

        if let anchor = lastHapticVolumeAnchor {
            let diff = abs(clampedLevel - anchor)
            let hitBoundary = (clampedLevel <= 0.001 || clampedLevel >= 0.999) && diff >= 0.02
            if diff >= Self.hapticDetentStep || hitBoundary {
                performLightHaptic()
                lastHapticVolumeAnchor = clampedLevel
            }
        } else {
            lastHapticVolumeAnchor = clampedLevel
        }
    }

    @MainActor
    private func applyBrightnessSlide(delta: Float) {
        guard let delegate = stateStore.systemDelegate else { return }
        let level = max(0.0, min(1.0, delegate.adjustBrightness(delta: delta)))
        stateStore.showHUD(.brightness(level: level))

        if let anchor = lastHapticBrightnessAnchor {
            let diff = abs(level - anchor)
            let hitBoundary = (level <= 0.001 || level >= 0.999) && diff >= 0.02
            if diff >= Self.hapticDetentStep || hitBoundary {
                performLightHaptic()
                lastHapticBrightnessAnchor = level
            }
        } else {
            lastHapticBrightnessAnchor = level
        }
    }

    @MainActor
    private func triggerTwoFingerTapPlayPause() {
        let currentMedia = stateStore.state.media
        stateStore.systemDelegate?.togglePlayPause()
        performLightHaptic()

        let toastText: String
        if !currentMedia.title.isEmpty {
            toastText = currentMedia.isPlaying ? "PAUSE" : "PLAY"
        } else {
            toastText = "PLAY · PAUSE"
        }
        stateStore.showHUD(.toast(text: toastText, accentHex: "#38BDF8"), holdSeconds: 0.75)
    }

    @MainActor
    private func performMediaScrub(at location: CGPoint, in view: NSView) {
        // Keep vertical coordinate centered on the strip so slight vertical finger drift
        // doesn't break continuous timeline scrubbing.
        let clampedPoint = CGPoint(
            x: max(0, min(view.bounds.width, location.x)),
            y: view.bounds.midY
        )
        let target = renderer.hitTestAction(at: clampedPoint, state: stateStore.state)
        if case .mediaScrub(let progress) = target {
            let clamped = max(0.0, min(1.0, progress))
            stateStore.systemDelegate?.seekMedia(normalizedProgress: clamped)
        }
    }

    @MainActor
    private func handleSingleFingerTapRelease(at releasePoint: CGPoint, now: TimeInterval) {
        let contactDuration = now - singleTouchStartTime

        // Anti-typo palm rejection (1-finger taps ONLY; never blocks 2-/3-finger swipes).
        if contactDuration < Self.minSingleTapDuration {
            return
        }
        if isSuppressedByRecentTyping(touchStart: singleTouchStartTime, touchEnd: now) {
            return
        }
        if singleTouchMaxMovement > Self.singleTapMaxMovement {
            return
        }

        let currentState = stateStore.state
        var target = renderer.hitTestAction(at: releasePoint, state: currentState)
        if target == .none && singleTouchMaxMovement < 10.0 {
            target = initialSingleTarget
        }

        guard target != .none else { return }
        guard let delegate = stateStore.systemDelegate else { return }

        switch target {
        case .none:
            break
        case .app(let bundleId):
            delegate.activateApp(bundleId: bundleId)
            performLightHaptic()
        case .mediaScrub(let normalizedProgress):
            delegate.seekMedia(normalizedProgress: max(0.0, min(1.0, normalizedProgress)))
            performLightHaptic()
        case .mediaPlayPause:
            delegate.togglePlayPause()
            performLightHaptic()
        case .notification(let app):
            delegate.openNotificationApp(app)
            performLightHaptic()
        case .actionSlot(let id):
            delegate.executeAction(id: id)
            performLightHaptic()
        }
    }

    // MARK: - Helpers

    private func isSuppressedByRecentTyping(touchStart: TimeInterval, touchEnd: TimeInterval) -> Bool {
        keystrokeLock.lock()
        let lastKey = lastKeystrokeUptime
        keystrokeLock.unlock()

        guard lastKey > 0 else { return false }

        // Touch began within 140ms after a keystroke (allowing tiny timestamp jitter).
        let elapsedSinceKey = touchStart - lastKey
        if elapsedSinceKey >= -0.020 && elapsedSinceKey < Self.typingPalmRejectWindow {
            return true
        }
        // Keystroke occurred during the single-finger contact itself.
        if lastKey >= touchStart && lastKey <= touchEnd {
            return true
        }
        return false
    }

    @MainActor
    private func directTouches(
        from event: NSEvent,
        matching phase: NSTouch.Phase,
        in view: NSView
    ) -> [NSTouch] {
        event.touches(matching: phase, in: view).filter { $0.type == .direct }
    }

    private func currentCentroidX() -> CGFloat {
        guard !activeTouches.isEmpty else { return 0 }
        let sum = activeTouches.values.reduce(CGFloat(0)) { $0 + $1.currentLocation.x }
        return sum / CGFloat(activeTouches.count)
    }

    @MainActor
    private func effectiveBarWidth(for view: NSView) -> CGFloat {
        let w = view.bounds.width
        return w > 10.0 ? w : Self.fallbackBarWidth
    }

    @MainActor
    private func publishTouchState(activeCount: Int, centroidX: CGFloat?, barWidth: CGFloat) {
        let normalizedX: Float
        if activeCount > 0, let cx = centroidX {
            normalizedX = Float(max(0.0, min(1.0, cx / max(1.0, barWidth))))
        } else {
            normalizedX = -1
        }

        let current = stateStore.state
        let countChanged = current.touchCount != activeCount
        let xChanged = abs(current.touchX - normalizedX) > 0.0005
        guard countChanged || xChanged else { return }

        stateStore.update { state in
            state.touchCount = activeCount
            state.touchX = normalizedX
        }
    }

    private func resetSessionFields() {
        mode = .idle
        sessionStartTime = 0
        maxFingerCountInSession = 0
        initialSingleTarget = .none
        singleTouchStartLocation = .zero
        singleTouchStartTime = 0
        singleTouchMaxMovement = 0
        twoFingerStartCentroidX = 0
        twoFingerMaxMovement = 0
        lastCentroidX = 0
        lastHapticVolumeAnchor = nil
        lastHapticBrightnessAnchor = nil
    }

    private func eventTimestamp(_ event: NSEvent) -> TimeInterval {
        let ts = event.timestamp
        return ts > 0 ? ts : ProcessInfo.processInfo.systemUptime
    }

    @MainActor
    private func performLightHaptic() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    private static func normalizeToUptime(_ timestamp: TimeInterval) -> TimeInterval {
        let uptimeNow = ProcessInfo.processInfo.systemUptime
        if timestamp <= 0 {
            return uptimeNow
        }
        // Unix epoch seconds (e.g. Date().timeIntervalSince1970)
        if timestamp > 1_000_000_000 {
            let age = max(0, Date().timeIntervalSince1970 - timestamp)
            return uptimeNow - age
        }
        // Cocoa reference date seconds (e.g. Date().timeIntervalSinceReferenceDate)
        if timestamp > 500_000_000 {
            let age = max(0, Date().timeIntervalSinceReferenceDate - timestamp)
            return uptimeNow - age
        }
        // System uptime / NSEvent.timestamp / CACurrentMediaTime()
        return timestamp
    }
}
