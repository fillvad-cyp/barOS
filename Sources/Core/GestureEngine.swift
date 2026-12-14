import Foundation
import AppKit
import CoreGraphics
import QuartzCore

/// Raw multi-touch gesture recognizer for `NSTouchTypeDirect` touches on the Touch Bar.
///
/// Supported gestures:
/// - **Polyphonic OLED Musical Instruments Mode (`state.instrument.isActive`):** bypasses 2F/3F/4F
///   system gestures so every direct finger independently plays the active instrument:
///   - Piano: polyphonic chords (up to 10 fingers) + multi-finger glissando
///   - Drums: polyphonic 8-pad multi-finger drumming + pad-to-pad slide triggers
///   - Guitar: polyphonic 12-fret plucking + smooth fret slides
///   - Theremin: simultaneous continuous XY voices with monotonic voice IDs
///   - DJ: polyphonic 8-pad beat- & key-synced performance FX + pad-to-pad slides
///   - Toolbar controls: `.instrumentExit`, `.instrumentSelect`, `.instrumentOctaveDown`,
///     `.instrumentOctaveUp`, `.instrumentToneCycle`, `.instrumentJamSyncToggle`,
///     `.instrumentAutoTuneToggle`
/// - **2-finger horizontal slide anywhere:** continuous volume control (full 0..1 sweep across ~45% width)
///   with HUD feedback and light alignment haptic detents every ~6% step. Works even over Handy / HUD.
/// - **3-finger horizontal slide anywhere:** continuous display brightness control + HUD feedback.
///   Works even over Handy / HUD.
/// - **2-finger tap (< 260ms, < 14pt movement):** play/pause toggle + brief toast HUD.
/// - **3-finger tap (< 260ms, < 14pt movement, never promoted to slide):** `delegate.handleThreeFingerTap()`.
/// - **4-finger tap (< 280ms, < 16pt movement):** `delegate.handleFourFingerTap()`.
/// - **1-finger horizontal swipe (>= 24pt) on `.mediaPlayPause`:** right -> `nextTrack()`, left -> `previousTrack()` + toast.
/// - **1-finger long-press (>= 450ms, < 10pt) on `.app(bundleId)`:** `delegate.handleAppLongPress(bundleId:)`.
/// - **1-finger tap / drag:** hit-tests `BarRendererProtocol.hitTestAction(at:state:)` for `.mediaScrub`
///   continuous scrubbing or taps across all `BarHitTarget` cases, triggering a 240ms Metal touch ripple.
/// - **Anti-typo palm rejection:** ignores 1-finger grazing taps (< 35ms contact or within 140ms of a
///   recorded keystroke) while never blocking multi-finger gestures.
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
    private static let twoFingerSlideThreshold: CGFloat = 6.0

    /// Maximum duration (seconds) for a 3-finger tap.
    public static let threeFingerTapMaxDuration: TimeInterval = 0.260

    /// Maximum displacement (points) for a 3-finger tap.
    public static let threeFingerTapMaxMovement: CGFloat = 14.0

    /// Horizontal centroid travel (points) to promote a 3-finger hold into a brightness slide.
    private static let threeFingerSlideThreshold: CGFloat = 6.0

    /// Maximum duration (seconds) for a 4-finger tap.
    public static let fourFingerTapMaxDuration: TimeInterval = 0.280

    /// Maximum displacement (points) for a 4-finger tap.
    public static let fourFingerTapMaxMovement: CGFloat = 16.0

    /// Horizontal travel (points) at 4+ fingers that promotes an accidental 4th-finger graze into a brightness slide.
    private static let fourFingerSlideFallbackThreshold: CGFloat = 18.0

    /// Minimum contact duration (seconds) for a 1-finger tap (rejects < 35ms grazing touches).
    public static let minSingleTapDuration: TimeInterval = 0.035

    /// Lighter contact duration floor (seconds) when tapping to skip an active transient HUD / animation.
    private static let minSkipTapDuration: TimeInterval = 0.020

    /// Palm-rejection window (seconds) after typing during which 1-finger taps are ignored.
    public static let typingPalmRejectWindow: TimeInterval = 0.140

    /// Maximum displacement (points) for a 1-finger tap.
    private static let singleTapMaxMovement: CGFloat = 18.0

    /// Horizontal travel (points) to begin continuous `.mediaScrub` dragging.
    private static let mediaScrubDragThreshold: CGFloat = 4.0

    /// Horizontal travel (points) on `.mediaPlayPause` to skip to next/previous track.
    public static let mediaTrackSwipeThreshold: CGFloat = 24.0

    /// Hold duration (seconds) on `.app(bundleId)` to trigger app long-press.
    public static let appLongPressDuration: TimeInterval = 0.450

    /// Maximum displacement (points) allowed during an app long-press hold.
    public static let appLongPressMaxMovement: CGFloat = 10.0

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
        case threeFingerPending
        case threeFingerBrightnessSlide
        case fourFingerPending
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
    private var lastBarWidth: CGFloat = GestureEngine.fallbackBarWidth

    // Single-finger state.
    private var initialSingleTarget: BarHitTarget = .none
    private var singleTouchStartLocation: CGPoint = .zero
    private var singleTouchStartTime: TimeInterval = 0
    private var singleTouchMaxMovement: CGFloat = 0
    private var singleTouchSessionToken: UInt64 = 0
    private var appLongPressWorkItem: DispatchWorkItem?

    // Multi-finger state.
    private var twoFingerStartCentroidX: CGFloat = 0
    private var twoFingerMaxMovement: CGFloat = 0
    private var threeFingerStartCentroidX: CGFloat = 0
    private var threeFingerMaxMovement: CGFloat = 0
    private var fourFingerStartCentroidX: CGFloat = 0
    private var fourFingerMaxMovement: CGFloat = 0
    private var lastCentroidX: CGFloat = 0
    private var lastHapticVolumeAnchor: Float?
    private var lastHapticBrightnessAnchor: Float?

    // Polyphonic multi-touch Musical Instruments mode state.
    private var instrumentPianoNotes: [TouchID: Int] = [:]
    private var instrumentDrumPads: [TouchID: Int] = [:]
    private var instrumentGuitarFrets: [TouchID: Int] = [:]
    private var instrumentThereminIDs: [TouchID: UInt64] = [:]
    private var instrumentDJPads: [TouchID: Int] = [:]
    private var nextThereminVoiceID: UInt64 = 1
    private var instrumentPlayingTouchIDs: Set<TouchID> = []
    private var instrumentPendingControlTouch: (id: TouchID, target: BarHitTarget)? = nil
    private var lastTrackedInstrumentKind: InstrumentKind? = nil

    // MARK: - Initialization

    public init(stateStore: BarStateStore = .shared, renderer: BarRendererProtocol) {
        self.stateStore = stateStore
        self.renderer = renderer
    }

    deinit {
        appLongPressWorkItem?.cancel()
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
        releaseAllInstrumentTouches()
        lastTrackedInstrumentKind = nil
        activeTouches.removeAll()
        resetSessionFields()
        publishTouchState(activeCount: 0, centroidX: nil, barWidth: Self.fallbackBarWidth)
    }

    /// Returns `true` ONLY when a Musical Instruments screen is the currently visible interactive
    /// Touch Bar surface (the sole exception where system 2F/3F/4F gestures are bypassed).
    /// When Handy Split/Full or Demo Aurora overlays the bar, global gestures remain active.
    public static func isInstrumentSurfaceActive(_ state: BarRenderState) -> Bool {
        guard state.instrument.isActive else { return false }
        if state.demoAuroraActive { return false }
        if state.handy.mode != .hidden && state.handy.displayStyle != .edge {
            return false
        }
        return true
    }

    @MainActor
    public func handleTouchesBegan(with event: NSEvent, in view: NSView) {
        let now = eventTimestamp(event)
        let barWidth = effectiveBarWidth(for: view)
        lastBarWidth = barWidth

        let currentState = stateStore.state
        if Self.isInstrumentSurfaceActive(currentState) {
            handleInstrumentTouchesBegan(with: event, in: view, state: currentState, now: now, barWidth: barWidth)
            return
        }
        if hasActiveInstrumentState {
            releaseAllInstrumentTouches()
        }
        lastTrackedInstrumentKind = nil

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

        if count > 1 {
            cancelAppLongPress()
        }

        if count >= 4 {
            switch mode {
            case .idle, .singleFingerCandidate, .mediaScrubbing, .twoFingerPending, .threeFingerPending:
                mode = .fourFingerPending
                let cx = currentCentroidX()
                fourFingerStartCentroidX = cx
                fourFingerMaxMovement = activeTouches.values.map(\.maxDistanceFromStart).max() ?? 0
                lastCentroidX = cx
            case .multiFingerSettling:
                if !began.isEmpty {
                    mode = .fourFingerPending
                    sessionStartTime = now
                    maxFingerCountInSession = count
                    let cx = currentCentroidX()
                    fourFingerStartCentroidX = cx
                    fourFingerMaxMovement = 0
                    lastCentroidX = cx
                } else {
                    lastCentroidX = currentCentroidX()
                }
            case .twoFingerVolumeSlide:
                // Already sliding volume -> smoothly promote to brightness slide (not a 4F tap).
                mode = .threeFingerBrightnessSlide
                lastCentroidX = currentCentroidX()
                lastHapticBrightnessAnchor = nil
            case .threeFingerBrightnessSlide, .fourFingerPending:
                lastCentroidX = currentCentroidX()
            }
        } else if count == 3 {
            // 3 fingers begin in pending state so quick <260ms/<14pt taps trigger 3F tap,
            // while horizontal movement promotes cleanly to 3F brightness slide (never blocked by Handy/HUD/palm reject).
            switch mode {
            case .idle, .singleFingerCandidate, .mediaScrubbing, .twoFingerPending:
                mode = .threeFingerPending
                let cx = currentCentroidX()
                threeFingerStartCentroidX = cx
                threeFingerMaxMovement = activeTouches.values.map(\.maxDistanceFromStart).max() ?? 0
                lastCentroidX = cx
                lastHapticBrightnessAnchor = nil
            case .multiFingerSettling:
                if !began.isEmpty {
                    mode = .threeFingerPending
                    sessionStartTime = now
                    maxFingerCountInSession = 3
                    let cx = currentCentroidX()
                    threeFingerStartCentroidX = cx
                    threeFingerMaxMovement = 0
                    lastCentroidX = cx
                    lastHapticBrightnessAnchor = nil
                } else {
                    lastCentroidX = currentCentroidX()
                }
            case .twoFingerVolumeSlide:
                // Escalating from an active 2F slide -> promote directly to 3F brightness slide.
                mode = .threeFingerBrightnessSlide
                lastCentroidX = currentCentroidX()
                lastHapticBrightnessAnchor = nil
            case .threeFingerPending, .threeFingerBrightnessSlide, .fourFingerPending:
                lastCentroidX = currentCentroidX()
            }
        } else if count == 2 {
            switch mode {
            case .idle, .singleFingerCandidate, .mediaScrubbing:
                mode = .twoFingerPending
                let cx = currentCentroidX()
                twoFingerStartCentroidX = cx
                twoFingerMaxMovement = activeTouches.values.map(\.maxDistanceFromStart).max() ?? 0
                lastCentroidX = cx
                lastHapticVolumeAnchor = nil
            case .multiFingerSettling:
                if !began.isEmpty {
                    mode = .twoFingerPending
                    sessionStartTime = now
                    maxFingerCountInSession = 2
                    let cx = currentCentroidX()
                    twoFingerStartCentroidX = cx
                    twoFingerMaxMovement = 0
                    lastCentroidX = cx
                    lastHapticVolumeAnchor = nil
                } else {
                    lastCentroidX = currentCentroidX()
                }
            case .twoFingerPending, .twoFingerVolumeSlide, .threeFingerPending, .threeFingerBrightnessSlide, .fourFingerPending:
                lastCentroidX = currentCentroidX()
            }
        } else if count == 1 && mode == .idle {
            if let only = activeTouches.values.first {
                mode = .singleFingerCandidate
                singleTouchStartLocation = only.startLocation
                singleTouchStartTime = now
                singleTouchMaxMovement = 0
                initialSingleTarget = renderer.hitTestAction(at: only.startLocation, state: stateStore.state)
                if case .app(let bundleId) = initialSingleTarget {
                    scheduleAppLongPress(bundleId: bundleId)
                }
            }
        }

        publishTouchState(activeCount: count, centroidX: currentCentroidX(), barWidth: barWidth)
    }

    @MainActor
    public func handleTouchesMoved(with event: NSEvent, in view: NSView) {
        let now = eventTimestamp(event)
        let barWidth = effectiveBarWidth(for: view)
        lastBarWidth = barWidth

        let currentState = stateStore.state
        if Self.isInstrumentSurfaceActive(currentState) {
            handleInstrumentTouchesMoved(with: event, in: view, state: currentState, barWidth: barWidth)
            return
        }
        if hasActiveInstrumentState {
            releaseAllInstrumentTouches()
            mode = .multiFingerSettling
        }
        lastTrackedInstrumentKind = nil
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
                    startTime: now,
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

        maxFingerCountInSession = max(maxFingerCountInSession, count)
        if count > 1 {
            cancelAppLongPress()
        }

        let centroidX = currentCentroidX()
        let sweepWidth = max(120.0, barWidth * Self.sweepWidthFraction)

        switch mode {
        case .idle:
            // Recover gracefully if touchesBegan was missed (e.g. Touch Bar wake or window focus switch).
            sessionStartTime = now
            maxFingerCountInSession = count
            lastCentroidX = centroidX
            if count >= 4 {
                mode = .fourFingerPending
                fourFingerStartCentroidX = centroidX
                fourFingerMaxMovement = 0
            } else if count == 3 {
                mode = .threeFingerPending
                threeFingerStartCentroidX = centroidX
                threeFingerMaxMovement = 0
                lastHapticBrightnessAnchor = nil
            } else if count == 2 {
                mode = .twoFingerPending
                twoFingerStartCentroidX = centroidX
                twoFingerMaxMovement = 0
                lastHapticVolumeAnchor = nil
            } else if count == 1, let only = activeTouches.values.first {
                mode = .singleFingerCandidate
                singleTouchStartLocation = only.startLocation
                singleTouchStartTime = only.startTime
                singleTouchMaxMovement = only.maxDistanceFromStart
                initialSingleTarget = renderer.hitTestAction(at: only.startLocation, state: stateStore.state)
            }

        case .singleFingerCandidate:
            if count == 1, let only = activeTouches.values.first {
                let dx = only.currentLocation.x - singleTouchStartLocation.x
                let dy = only.currentLocation.y - singleTouchStartLocation.y
                let dist = hypot(dx, dy)
                if dist > singleTouchMaxMovement {
                    singleTouchMaxMovement = dist
                }
                if singleTouchMaxMovement >= Self.appLongPressMaxMovement {
                    cancelAppLongPress()
                }
                if case .mediaScrub = initialSingleTarget, abs(dx) >= Self.mediaScrubDragThreshold {
                    cancelAppLongPress()
                    if stateStore.hasTransientAnimation {
                        stateStore.dismissTransientAnimations()
                    }
                    mode = .mediaScrubbing
                    performMediaScrub(at: only.currentLocation, in: view)
                } else if case .mediaPlayPause = initialSingleTarget, abs(dx) >= Self.mediaTrackSwipeThreshold {
                    cancelAppLongPress()
                    if stateStore.hasTransientAnimation {
                        stateStore.dismissTransientAnimations()
                    }
                    triggerMediaTrackSwipe(dx: dx)
                    mode = .multiFingerSettling
                }
            } else if count >= 4 {
                mode = .fourFingerPending
                fourFingerStartCentroidX = centroidX
                fourFingerMaxMovement = activeTouches.values.map(\.maxDistanceFromStart).max() ?? 0
                lastCentroidX = centroidX
            } else if count == 3 {
                mode = .threeFingerPending
                threeFingerStartCentroidX = centroidX
                threeFingerMaxMovement = activeTouches.values.map(\.maxDistanceFromStart).max() ?? 0
                lastCentroidX = centroidX
                lastHapticBrightnessAnchor = nil
            } else if count == 2 {
                mode = .twoFingerPending
                twoFingerStartCentroidX = centroidX
                twoFingerMaxMovement = activeTouches.values.map(\.maxDistanceFromStart).max() ?? 0
                lastCentroidX = centroidX
                lastHapticVolumeAnchor = nil
            }

        case .mediaScrubbing:
            if count == 1, let only = activeTouches.values.first {
                performMediaScrub(at: only.currentLocation, in: view)
            } else if count >= 3 {
                mode = .threeFingerBrightnessSlide
                lastCentroidX = centroidX
                lastHapticBrightnessAnchor = nil
            } else if count == 2 {
                mode = .twoFingerPending
                twoFingerStartCentroidX = centroidX
                twoFingerMaxMovement = activeTouches.values.map(\.maxDistanceFromStart).max() ?? 0
                lastCentroidX = centroidX
                lastHapticVolumeAnchor = nil
            }

        case .twoFingerPending:
            if count >= 4 {
                mode = .fourFingerPending
                fourFingerStartCentroidX = centroidX
                fourFingerMaxMovement = max(twoFingerMaxMovement, activeTouches.values.map(\.maxDistanceFromStart).max() ?? 0)
                lastCentroidX = centroidX
            } else if count == 3 {
                mode = .threeFingerPending
                threeFingerStartCentroidX = centroidX
                threeFingerMaxMovement = max(twoFingerMaxMovement, activeTouches.values.map(\.maxDistanceFromStart).max() ?? 0)
                lastCentroidX = centroidX
                lastHapticBrightnessAnchor = nil
            } else if count == 2 {
                let dxFromStart = centroidX - twoFingerStartCentroidX
                let centroidTravel = abs(dxFromStart)
                let fingerMax = activeTouches.values.map(\.maxDistanceFromStart).max() ?? 0
                twoFingerMaxMovement = max(twoFingerMaxMovement, max(centroidTravel, fingerMax))

                if centroidTravel >= Self.twoFingerSlideThreshold {
                    mode = .twoFingerVolumeSlide
                    lastCentroidX = centroidX
                    lastHapticVolumeAnchor = nil
                    let initialDelta = Float(dxFromStart / sweepWidth)
                    if abs(initialDelta) > 0.0001 {
                        applyVolumeSlide(delta: initialDelta)
                    }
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

        case .threeFingerPending:
            if count >= 4 {
                mode = .fourFingerPending
                fourFingerStartCentroidX = centroidX
                fourFingerMaxMovement = max(threeFingerMaxMovement, activeTouches.values.map(\.maxDistanceFromStart).max() ?? 0)
                lastCentroidX = centroidX
            } else if count == 3 {
                let dxFromStart = centroidX - threeFingerStartCentroidX
                let centroidTravel = abs(dxFromStart)
                let fingerMax = activeTouches.values.map(\.maxDistanceFromStart).max() ?? 0
                threeFingerMaxMovement = max(threeFingerMaxMovement, max(centroidTravel, fingerMax))

                if centroidTravel >= Self.threeFingerSlideThreshold {
                    mode = .threeFingerBrightnessSlide
                    lastCentroidX = centroidX
                    lastHapticBrightnessAnchor = nil
                    let initialDelta = Float(dxFromStart / sweepWidth)
                    if abs(initialDelta) > 0.0001 {
                        applyBrightnessSlide(delta: initialDelta)
                    }
                }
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

        case .fourFingerPending:
            if count >= 4 {
                let dxFromStart = centroidX - fourFingerStartCentroidX
                let centroidTravel = abs(dxFromStart)
                let fingerMax = activeTouches.values.map(\.maxDistanceFromStart).max() ?? 0
                fourFingerMaxMovement = max(fourFingerMaxMovement, max(centroidTravel, fingerMax))
                // If an accidental 4th finger grazed during a horizontal brightness slide, promote cleanly.
                if centroidTravel >= Self.fourFingerSlideFallbackThreshold {
                    mode = .threeFingerBrightnessSlide
                    lastCentroidX = centroidX
                    lastHapticBrightnessAnchor = nil
                    let initialDelta = Float(dxFromStart / sweepWidth)
                    if abs(initialDelta) > 0.0001 {
                        applyBrightnessSlide(delta: initialDelta)
                    }
                }
            } else if count == 3 {
                mode = .threeFingerPending
                threeFingerStartCentroidX = centroidX
                threeFingerMaxMovement = 0
                lastCentroidX = centroidX
                lastHapticBrightnessAnchor = nil
            }

        case .multiFingerSettling:
            // Keep 1-finger lifts suppressed (prevents accidental taps after multi-finger gestures),
            // but immediately re-engage 2F volume or 3F brightness slides if fingers slide again.
            if count == 2 {
                let dx = centroidX - lastCentroidX
                if abs(dx) >= Self.twoFingerSlideThreshold {
                    mode = .twoFingerVolumeSlide
                    lastCentroidX = centroidX
                    lastHapticVolumeAnchor = nil
                    let delta = Float(dx / sweepWidth)
                    if abs(delta) > 0.0001 {
                        applyVolumeSlide(delta: delta)
                    }
                }
            } else if count >= 3 {
                let dx = centroidX - lastCentroidX
                if abs(dx) >= Self.threeFingerSlideThreshold {
                    mode = .threeFingerBrightnessSlide
                    lastCentroidX = centroidX
                    lastHapticBrightnessAnchor = nil
                    let delta = Float(dx / sweepWidth)
                    if abs(delta) > 0.0001 {
                        applyBrightnessSlide(delta: delta)
                    }
                }
            }
        }

        publishTouchState(activeCount: count, centroidX: centroidX, barWidth: barWidth)
    }

    @MainActor
    public func handleTouchesEnded(with event: NSEvent, in view: NSView) {
        let now = eventTimestamp(event)
        let barWidth = effectiveBarWidth(for: view)
        lastBarWidth = barWidth

        let currentState = stateStore.state
        if Self.isInstrumentSurfaceActive(currentState) {
            handleInstrumentTouchesEnded(with: event, in: view, state: currentState, barWidth: barWidth)
            return
        }
        if hasActiveInstrumentState {
            releaseAllInstrumentTouches()
            mode = .multiFingerSettling
        }
        lastTrackedInstrumentKind = nil
        let endedTouches = directTouches(from: event, matching: .ended, in: view)

        var lastEndedLocation: CGPoint?
        for touch in endedTouches {
            let id = TouchID(touch.identity)
            let loc = touch.location(in: view)
            lastEndedLocation = loc
            if let tracked = activeTouches[id] {
                let dist = hypot(loc.x - tracked.startLocation.x, loc.y - tracked.startLocation.y)
                switch mode {
                case .singleFingerCandidate:
                    singleTouchMaxMovement = max(singleTouchMaxMovement, dist)
                case .twoFingerPending:
                    twoFingerMaxMovement = max(twoFingerMaxMovement, dist)
                case .threeFingerPending:
                    threeFingerMaxMovement = max(threeFingerMaxMovement, dist)
                case .fourFingerPending:
                    fourFingerMaxMovement = max(fourFingerMaxMovement, dist)
                default:
                    break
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
                cancelAppLongPress()
                let releasePoint = lastEndedLocation ?? singleTouchStartLocation
                let dx = releasePoint.x - singleTouchStartLocation.x
                if case .mediaPlayPause = initialSingleTarget, abs(dx) >= Self.mediaTrackSwipeThreshold {
                    triggerMediaTrackSwipe(dx: dx)
                } else {
                    handleSingleFingerTapRelease(at: releasePoint, barWidth: barWidth, now: now)
                }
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

        case .threeFingerPending:
            if remainingCount < 3 {
                let duration = now - sessionStartTime
                if maxFingerCountInSession == 3,
                   duration < Self.threeFingerTapMaxDuration,
                   threeFingerMaxMovement < Self.threeFingerTapMaxMovement {
                    triggerThreeFingerTap()
                }
                if remainingCount == 0 {
                    resetSessionFields()
                } else {
                    mode = .multiFingerSettling
                }
            }

        case .threeFingerBrightnessSlide:
            if remainingCount == 0 {
                resetSessionFields()
            } else if remainingCount < 3 {
                mode = .multiFingerSettling
            }

        case .fourFingerPending:
            if remainingCount < 4 {
                let duration = now - sessionStartTime
                if maxFingerCountInSession >= 4,
                   duration < Self.fourFingerTapMaxDuration,
                   fourFingerMaxMovement < Self.fourFingerTapMaxMovement {
                    triggerFourFingerTap()
                }
                if remainingCount == 0 {
                    resetSessionFields()
                } else {
                    mode = .multiFingerSettling
                }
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
        cancelAppLongPress()
        let barWidth = effectiveBarWidth(for: view)
        lastBarWidth = barWidth

        let currentState = stateStore.state
        let instrumentVisible = Self.isInstrumentSurfaceActive(currentState)
        if instrumentVisible || hasActiveInstrumentState {
            handleInstrumentTouchesCancelled(
                with: event,
                in: view,
                isInstrumentActive: instrumentVisible,
                barWidth: barWidth
            )
            return
        }
        lastTrackedInstrumentKind = nil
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

    // MARK: - Polyphonic Multi-Touch Musical Instruments Mode (Main Actor)

    @MainActor
    private var hasActiveInstrumentState: Bool {
        !instrumentPianoNotes.isEmpty
            || !instrumentDrumPads.isEmpty
            || !instrumentGuitarFrets.isEmpty
            || !instrumentThereminIDs.isEmpty
            || !instrumentDJPads.isEmpty
            || !instrumentPlayingTouchIDs.isEmpty
            || instrumentPendingControlTouch != nil
    }

    @MainActor
    private func allocateThereminVoiceID() -> UInt64 {
        let id = nextThereminVoiceID
        nextThereminVoiceID &+= 1
        if nextThereminVoiceID == 0 {
            nextThereminVoiceID = 1
        }
        return id
    }

    @MainActor
    private func handleInstrumentTouchesBegan(
        with event: NSEvent,
        in view: NSView,
        state: BarRenderState,
        now: TimeInterval,
        barWidth: CGFloat
    ) {
        if mode != .idle {
            resetSessionFields()
        }

        if let prevKind = lastTrackedInstrumentKind, prevKind != state.instrument.kind {
            releaseAllInstrumentTouches()
        }
        lastTrackedInstrumentKind = state.instrument.kind

        // Reconcile against AppKit's authoritative active touching set to avoid ghost touches / stuck voices.
        let touchingSet = directTouches(from: event, matching: .touching, in: view)
        let touchingIDs = Set(touchingSet.map { TouchID($0.identity) })
        activeTouches = activeTouches.filter { touchingIDs.contains($0.key) }
        pruneStaleInstrumentTouches(keeping: touchingIDs)

        let began = directTouches(from: event, matching: .began, in: view)
        var liveState = state
        if !began.isEmpty && stateStore.hasTransientAnimation {
            // Tap-to-skip any instrument switch / Autotune / Jam Sync toast immediately so the
            // very first touch plays the note/pad/control with zero waiting.
            stateStore.dismissTransientAnimations()
            liveState = stateStore.state
        }
        var didTriggerHaptic = false

        for touch in began {
            let id = TouchID(touch.identity)
            let loc = touch.location(in: view)
            activeTouches[id] = TrackedTouch(
                startLocation: loc,
                currentLocation: loc,
                startTime: now,
                maxDistanceFromStart: 0
            )

            // Guard against any reused TouchID holding a prior instrument voice or control.
            releaseActivePlayingTouch(for: id)
            if instrumentPendingControlTouch?.id == id {
                instrumentPendingControlTouch = nil
            }

            let target = renderer.hitTestAction(at: loc, state: liveState)
            switch target {
            case .pianoKey(let note):
                instrumentPlayingTouchIDs.insert(id)
                instrumentPianoNotes[id] = note
                stateStore.systemDelegate?.pianoNoteOn(midiNote: note, velocity: 0.92)
                didTriggerHaptic = true
            case .drumPad(let index):
                instrumentPlayingTouchIDs.insert(id)
                instrumentDrumPads[id] = index
                stateStore.systemDelegate?.drumPadHit(index: index, velocity: 0.95)
                didTriggerHaptic = true
            case .guitarFret(let index):
                instrumentPlayingTouchIDs.insert(id)
                instrumentGuitarFrets[id] = index
                stateStore.systemDelegate?.guitarPluck(fret: index, velocity: 0.92)
                didTriggerHaptic = true
            case .thereminSurface(let normX, let normY):
                instrumentPlayingTouchIDs.insert(id)
                let voiceID = allocateThereminVoiceID()
                instrumentThereminIDs[id] = voiceID
                let clampedX = max(0.0, min(1.0, normX))
                let clampedY = max(0.0, min(1.0, normY))
                stateStore.systemDelegate?.thereminVoiceBegan(id: voiceID, normX: clampedX, normY: clampedY)
                didTriggerHaptic = true
            case .djPad(let index):
                instrumentPlayingTouchIDs.insert(id)
                instrumentDJPads[id] = index
                stateStore.systemDelegate?.djPadPress(index: index, velocity: 0.95)
                didTriggerHaptic = true
            case .instrumentExit,
                 .instrumentSelect,
                 .instrumentOctaveDown,
                 .instrumentOctaveUp,
                 .instrumentToneCycle,
                 .instrumentJamSyncToggle,
                 .instrumentAutoTuneToggle:
                instrumentPendingControlTouch = (id: id, target: target)
            default:
                break
            }
        }

        if didTriggerHaptic && stateStore.systemDelegate != nil {
            performLightHaptic()
        }

        // Keep activeTouches synced with any other touching fingers (e.g. stationary fingers).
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
        let centroid: CGFloat? = count > 0 ? currentCentroidX() : nil
        publishTouchState(activeCount: count, centroidX: centroid, barWidth: barWidth)
    }

    @MainActor
    private func handleInstrumentTouchesMoved(
        with event: NSEvent,
        in view: NSView,
        state: BarRenderState,
        barWidth: CGFloat
    ) {
        if mode != .idle {
            resetSessionFields()
        }

        if let prevKind = lastTrackedInstrumentKind, prevKind != state.instrument.kind {
            releaseAllInstrumentTouches()
        }
        lastTrackedInstrumentKind = state.instrument.kind

        let touchingSet = directTouches(from: event, matching: .touching, in: view)
        let touchingIDs = Set(touchingSet.map { TouchID($0.identity) })
        activeTouches = activeTouches.filter { touchingIDs.contains($0.key) }
        pruneStaleInstrumentTouches(keeping: touchingIDs)

        let now = eventTimestamp(event)
        var didTriggerSlideHaptic = false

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
                    startTime: now,
                    maxDistanceFromStart: 0
                )
            }

            guard instrumentPlayingTouchIDs.contains(id) else { continue }

            let hit = renderer.hitTestAction(at: loc, state: state)
            switch state.instrument.kind {
            case .piano:
                switch hit {
                case .pianoKey(let newNote):
                    if let oldNote = instrumentPianoNotes[id] {
                        if newNote != oldNote {
                            instrumentPianoNotes[id] = newNote
                            releasePianoNoteIfUnused(oldNote)
                            stateStore.systemDelegate?.pianoNoteOn(midiNote: newNote, velocity: 0.85)
                            didTriggerSlideHaptic = true
                        }
                    } else {
                        instrumentPianoNotes[id] = newNote
                        stateStore.systemDelegate?.pianoNoteOn(midiNote: newNote, velocity: 0.85)
                        didTriggerSlideHaptic = true
                    }
                default:
                    // Finger moved off piano keys (.none or toolbar) -> release cleanly.
                    if let oldNote = instrumentPianoNotes.removeValue(forKey: id) {
                        releasePianoNoteIfUnused(oldNote)
                    }
                }

            case .drums:
                switch hit {
                case .drumPad(let newPad):
                    if let oldPad = instrumentDrumPads[id] {
                        if newPad != oldPad {
                            instrumentDrumPads[id] = newPad
                            releaseDrumPadIfUnused(oldPad)
                            stateStore.systemDelegate?.drumPadHit(index: newPad, velocity: 0.90)
                            didTriggerSlideHaptic = true
                        }
                    } else {
                        instrumentDrumPads[id] = newPad
                        stateStore.systemDelegate?.drumPadHit(index: newPad, velocity: 0.90)
                        didTriggerSlideHaptic = true
                    }
                default:
                    if let oldPad = instrumentDrumPads.removeValue(forKey: id) {
                        releaseDrumPadIfUnused(oldPad)
                    }
                }

            case .guitar:
                switch hit {
                case .guitarFret(let newFret):
                    if let oldFret = instrumentGuitarFrets[id] {
                        if newFret != oldFret {
                            instrumentGuitarFrets[id] = newFret
                            releaseGuitarFretIfUnused(oldFret)
                            stateStore.systemDelegate?.guitarPluck(fret: newFret, velocity: 0.82)
                            didTriggerSlideHaptic = true
                        }
                    } else {
                        instrumentGuitarFrets[id] = newFret
                        stateStore.systemDelegate?.guitarPluck(fret: newFret, velocity: 0.82)
                        didTriggerSlideHaptic = true
                    }
                default:
                    if let oldFret = instrumentGuitarFrets.removeValue(forKey: id) {
                        releaseGuitarFretIfUnused(oldFret)
                    }
                }

            case .theremin:
                if let (normX, normY) = resolveThereminCoordinates(at: loc, hit: hit, in: view, state: state) {
                    if let voiceID = instrumentThereminIDs[id] {
                        stateStore.systemDelegate?.thereminVoiceMoved(id: voiceID, normX: normX, normY: normY)
                    } else {
                        let voiceID = allocateThereminVoiceID()
                        instrumentThereminIDs[id] = voiceID
                        stateStore.systemDelegate?.thereminVoiceBegan(id: voiceID, normX: normX, normY: normY)
                        didTriggerSlideHaptic = true
                    }
                } else if let voiceID = instrumentThereminIDs.removeValue(forKey: id) {
                    stateStore.systemDelegate?.thereminVoiceEnded(id: voiceID)
                }

            case .dj:
                switch hit {
                case .djPad(let newPad):
                    if let oldPad = instrumentDJPads[id] {
                        if newPad != oldPad {
                            instrumentDJPads[id] = newPad
                            releaseDJPadIfUnused(oldPad)
                            stateStore.systemDelegate?.djPadPress(index: newPad, velocity: 0.90)
                            didTriggerSlideHaptic = true
                        }
                    } else {
                        instrumentDJPads[id] = newPad
                        stateStore.systemDelegate?.djPadPress(index: newPad, velocity: 0.90)
                        didTriggerSlideHaptic = true
                    }
                default:
                    if let oldPad = instrumentDJPads.removeValue(forKey: id) {
                        releaseDJPadIfUnused(oldPad)
                    }
                }
            }
        }

        if didTriggerSlideHaptic && stateStore.systemDelegate != nil {
            performLightHaptic()
        }

        let count = activeTouches.count
        let centroid: CGFloat? = count > 0 ? currentCentroidX() : nil
        publishTouchState(activeCount: count, centroidX: centroid, barWidth: barWidth)
    }

    @MainActor
    private func handleInstrumentTouchesEnded(
        with event: NSEvent,
        in view: NSView,
        state: BarRenderState,
        barWidth: CGFloat
    ) {
        let endedTouches = directTouches(from: event, matching: .ended, in: view)
        var didExitInstrument = false

        for touch in endedTouches {
            let id = TouchID(touch.identity)
            let loc = touch.location(in: view)
            let tracked = activeTouches.removeValue(forKey: id)

            if releaseActivePlayingTouch(for: id) {
                continue
            } else if let pending = instrumentPendingControlTouch, pending.id == id {
                instrumentPendingControlTouch = nil
                let endTarget = renderer.hitTestAction(at: loc, state: state)
                let dist = tracked.map { hypot(loc.x - $0.startLocation.x, loc.y - $0.startLocation.y) } ?? 0
                if endTarget == pending.target || (endTarget == .none && dist < 12.0) {
                    if pending.target == .instrumentExit {
                        didExitInstrument = true
                    }
                    triggerInstrumentControl(pending.target)
                }
            }
        }

        let remainingTouching = directTouches(from: event, matching: .touching, in: view)
        let remainingIDs = Set(remainingTouching.map { TouchID($0.identity) })
        activeTouches = activeTouches.filter { remainingIDs.contains($0.key) }
        pruneStaleInstrumentTouches(keeping: remainingIDs)

        let remainingCount = activeTouches.count
        if didExitInstrument {
            if remainingCount > 0 {
                mode = .multiFingerSettling
            } else {
                resetSessionFields()
            }
        } else if remainingCount == 0 {
            resetSessionFields()
        }

        let centroid: CGFloat? = remainingCount > 0 ? currentCentroidX() : nil
        publishTouchState(activeCount: remainingCount, centroidX: centroid, barWidth: barWidth)
    }

    @MainActor
    private func handleInstrumentTouchesCancelled(
        with event: NSEvent,
        in view: NSView,
        isInstrumentActive: Bool,
        barWidth: CGFloat
    ) {
        let cancelled = directTouches(from: event, matching: .cancelled, in: view)
        for touch in cancelled {
            let id = TouchID(touch.identity)
            activeTouches.removeValue(forKey: id)
            releaseActivePlayingTouch(for: id)
            if instrumentPendingControlTouch?.id == id {
                instrumentPendingControlTouch = nil
            }
        }

        let remainingTouching = directTouches(from: event, matching: .touching, in: view)
        let remainingIDs = Set(remainingTouching.map { TouchID($0.identity) })
        activeTouches = activeTouches.filter { remainingIDs.contains($0.key) }
        if isInstrumentActive {
            pruneStaleInstrumentTouches(keeping: remainingIDs)
        } else {
            releaseAllInstrumentTouches()
            lastTrackedInstrumentKind = nil
        }

        let remainingCount = activeTouches.count
        if remainingCount == 0 {
            resetSessionFields()
        } else if !isInstrumentActive {
            mode = .multiFingerSettling
        }

        let centroid: CGFloat? = remainingCount > 0 ? currentCentroidX() : nil
        publishTouchState(activeCount: remainingCount, centroidX: centroid, barWidth: barWidth)
    }

    @MainActor
    private func resolveThereminCoordinates(
        at loc: CGPoint,
        hit: BarHitTarget,
        in view: NSView,
        state: BarRenderState
    ) -> (normX: Float, normY: Float)? {
        if case .thereminSurface(let normX, let normY) = hit {
            return (max(0.0, min(1.0, normX)), max(0.0, min(1.0, normY)))
        }
        // Preserve continuous glide if the finger grazes vertically past the 30pt edge while still over the ribbon.
        if hit == .none && loc.x >= 0 && loc.x <= view.bounds.width {
            let probe = CGPoint(x: loc.x, y: view.bounds.midY)
            if case .thereminSurface(let normX, _) = renderer.hitTestAction(at: probe, state: state) {
                let normY = Float(max(0.0, min(1.0, loc.y / max(1.0, view.bounds.height))))
                return (max(0.0, min(1.0, normX)), normY)
            }
        }
        return nil
    }

    @MainActor
    private func triggerInstrumentControl(_ target: BarHitTarget) {
        switch target {
        case .instrumentExit:
            releaseAllInstrumentTouches()
            lastTrackedInstrumentKind = nil
            guard let delegate = stateStore.systemDelegate else { return }
            delegate.exitInstrumentMode()
            performLightHaptic()
        case .instrumentSelect(let kind):
            releaseAllInstrumentTouches()
            lastTrackedInstrumentKind = kind
            guard let delegate = stateStore.systemDelegate else { return }
            delegate.selectInstrument(kind)
            performLightHaptic()
        case .instrumentOctaveDown:
            guard let delegate = stateStore.systemDelegate else { return }
            delegate.instrumentShiftOctave(delta: -1)
            performLightHaptic()
        case .instrumentOctaveUp:
            guard let delegate = stateStore.systemDelegate else { return }
            delegate.instrumentShiftOctave(delta: 1)
            performLightHaptic()
        case .instrumentToneCycle:
            guard let delegate = stateStore.systemDelegate else { return }
            delegate.instrumentCycleTone()
            performLightHaptic()
        case .instrumentJamSyncToggle:
            guard let delegate = stateStore.systemDelegate else { return }
            delegate.instrumentToggleJamSync()
            performLightHaptic()
        case .instrumentAutoTuneToggle:
            guard let delegate = stateStore.systemDelegate else { return }
            delegate.instrumentToggleAutoTune()
            performLightHaptic()
        default:
            break
        }
    }

    @MainActor
    @discardableResult
    private func releaseActivePlayingTouch(for id: TouchID) -> Bool {
        var didRelease = instrumentPlayingTouchIDs.remove(id) != nil
        if let note = instrumentPianoNotes.removeValue(forKey: id) {
            releasePianoNoteIfUnused(note)
            didRelease = true
        }
        if let pad = instrumentDrumPads.removeValue(forKey: id) {
            releaseDrumPadIfUnused(pad)
            didRelease = true
        }
        if let fret = instrumentGuitarFrets.removeValue(forKey: id) {
            releaseGuitarFretIfUnused(fret)
            didRelease = true
        }
        if let voiceID = instrumentThereminIDs.removeValue(forKey: id) {
            stateStore.systemDelegate?.thereminVoiceEnded(id: voiceID)
            didRelease = true
        }
        if let djPad = instrumentDJPads.removeValue(forKey: id) {
            releaseDJPadIfUnused(djPad)
            didRelease = true
        }
        return didRelease
    }

    @MainActor
    private func releasePianoNoteIfUnused(_ note: Int) {
        guard !instrumentPianoNotes.values.contains(note) else { return }
        stateStore.systemDelegate?.pianoNoteOff(midiNote: note)
    }

    @MainActor
    private func releaseDrumPadIfUnused(_ index: Int) {
        guard !instrumentDrumPads.values.contains(index) else { return }
        stateStore.systemDelegate?.drumPadRelease(index: index)
    }

    @MainActor
    private func releaseGuitarFretIfUnused(_ fret: Int) {
        guard !instrumentGuitarFrets.values.contains(fret) else { return }
        stateStore.systemDelegate?.guitarRelease(fret: fret)
    }

    @MainActor
    private func releaseDJPadIfUnused(_ index: Int) {
        guard !instrumentDJPads.values.contains(index) else { return }
        stateStore.systemDelegate?.djPadRelease(index: index)
    }

    @MainActor
    private func pruneStaleInstrumentTouches(keeping validIDs: Set<TouchID>) {
        if let pending = instrumentPendingControlTouch, !validIDs.contains(pending.id) {
            instrumentPendingControlTouch = nil
        }

        if !instrumentPlayingTouchIDs.isEmpty {
            instrumentPlayingTouchIDs = instrumentPlayingTouchIDs.filter { validIDs.contains($0) }
        }

        if !instrumentPianoNotes.isEmpty {
            let staleIDs = instrumentPianoNotes.keys.filter { !validIDs.contains($0) }
            if !staleIDs.isEmpty {
                var orphanedNotes = Set<Int>()
                for id in staleIDs {
                    if let note = instrumentPianoNotes.removeValue(forKey: id) {
                        orphanedNotes.insert(note)
                    }
                }
                if let delegate = stateStore.systemDelegate {
                    for note in orphanedNotes where !instrumentPianoNotes.values.contains(note) {
                        delegate.pianoNoteOff(midiNote: note)
                    }
                }
            }
        }

        if !instrumentDrumPads.isEmpty {
            let staleIDs = instrumentDrumPads.keys.filter { !validIDs.contains($0) }
            if !staleIDs.isEmpty {
                var orphanedPads = Set<Int>()
                for id in staleIDs {
                    if let pad = instrumentDrumPads.removeValue(forKey: id) {
                        orphanedPads.insert(pad)
                    }
                }
                if let delegate = stateStore.systemDelegate {
                    for pad in orphanedPads where !instrumentDrumPads.values.contains(pad) {
                        delegate.drumPadRelease(index: pad)
                    }
                }
            }
        }

        if !instrumentGuitarFrets.isEmpty {
            let staleIDs = instrumentGuitarFrets.keys.filter { !validIDs.contains($0) }
            if !staleIDs.isEmpty {
                var orphanedFrets = Set<Int>()
                for id in staleIDs {
                    if let fret = instrumentGuitarFrets.removeValue(forKey: id) {
                        orphanedFrets.insert(fret)
                    }
                }
                if let delegate = stateStore.systemDelegate {
                    for fret in orphanedFrets where !instrumentGuitarFrets.values.contains(fret) {
                        delegate.guitarRelease(fret: fret)
                    }
                }
            }
        }

        if !instrumentThereminIDs.isEmpty {
            let staleIDs = instrumentThereminIDs.keys.filter { !validIDs.contains($0) }
            if !staleIDs.isEmpty {
                var orphanedVoices: [UInt64] = []
                for id in staleIDs {
                    if let voiceID = instrumentThereminIDs.removeValue(forKey: id) {
                        orphanedVoices.append(voiceID)
                    }
                }
                if let delegate = stateStore.systemDelegate {
                    for voiceID in orphanedVoices {
                        delegate.thereminVoiceEnded(id: voiceID)
                    }
                }
            }
        }

        if !instrumentDJPads.isEmpty {
            let staleIDs = instrumentDJPads.keys.filter { !validIDs.contains($0) }
            if !staleIDs.isEmpty {
                var orphanedDJPads = Set<Int>()
                for id in staleIDs {
                    if let pad = instrumentDJPads.removeValue(forKey: id) {
                        orphanedDJPads.insert(pad)
                    }
                }
                if let delegate = stateStore.systemDelegate {
                    for pad in orphanedDJPads where !instrumentDJPads.values.contains(pad) {
                        delegate.djPadRelease(index: pad)
                    }
                }
            }
        }
    }

    @MainActor
    private func releaseAllInstrumentTouches() {
        instrumentPendingControlTouch = nil
        instrumentPlayingTouchIDs.removeAll()

        let notesToRelease = Set(instrumentPianoNotes.values)
        instrumentPianoNotes.removeAll()

        let padsToRelease = Set(instrumentDrumPads.values)
        instrumentDrumPads.removeAll()

        let fretsToRelease = Set(instrumentGuitarFrets.values)
        instrumentGuitarFrets.removeAll()

        let thereminVoicesToRelease = Array(instrumentThereminIDs.values)
        instrumentThereminIDs.removeAll()

        let djPadsToRelease = Set(instrumentDJPads.values)
        instrumentDJPads.removeAll()

        guard let delegate = stateStore.systemDelegate else { return }
        for note in notesToRelease {
            delegate.pianoNoteOff(midiNote: note)
        }
        for pad in padsToRelease {
            delegate.drumPadRelease(index: pad)
        }
        for fret in fretsToRelease {
            delegate.guitarRelease(fret: fret)
        }
        for voiceID in thereminVoicesToRelease {
            delegate.thereminVoiceEnded(id: voiceID)
        }
        for pad in djPadsToRelease {
            delegate.djPadRelease(index: pad)
        }
    }

    // MARK: - Gesture Actions

    @MainActor
    private func clearDemoAuroraIfActive() {
        if stateStore.state.demoAuroraActive {
            stateStore.update { $0.demoAuroraActive = false }
        }
    }

    @MainActor
    private func applyVolumeSlide(delta: Float) {
        clearDemoAuroraIfActive()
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
        clearDemoAuroraIfActive()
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
        clearDemoAuroraIfActive()
        let currentMedia = stateStore.state.media
        stateStore.systemDelegate?.togglePlayPause()
        performLightHaptic()

        let toastText: String
        if !currentMedia.title.isEmpty {
            toastText = currentMedia.isPlaying ? "PAUSE" : "PLAY"
        } else {
            toastText = "PLAY · PAUSE"
        }
        stateStore.showHUD(.toast(text: toastText, accentHex: stateStore.state.theme.accentHex), holdSeconds: 0.75)
    }

    @MainActor
    private func triggerThreeFingerTap() {
        clearDemoAuroraIfActive()
        guard let delegate = stateStore.systemDelegate else { return }
        delegate.handleThreeFingerTap()
        performLightHaptic()
    }

    @MainActor
    private func triggerFourFingerTap() {
        clearDemoAuroraIfActive()
        guard let delegate = stateStore.systemDelegate else { return }
        delegate.handleFourFingerTap()
        performLightHaptic()
    }

    @MainActor
    internal func triggerMediaTrackSwipe(dx: CGFloat) {
        guard let delegate = stateStore.systemDelegate else { return }
        let accentHex = stateStore.state.theme.accentHex
        if dx > 0 {
            delegate.nextTrack()
            performLightHaptic()
            stateStore.showHUD(.toast(text: "Next Track", accentHex: accentHex), holdSeconds: 0.85)
        } else {
            delegate.previousTrack()
            performLightHaptic()
            stateStore.showHUD(.toast(text: "Prev Track", accentHex: accentHex), holdSeconds: 0.85)
        }
    }

    @MainActor
    internal func triggerAppLongPress(bundleId: String, at point: CGPoint, barWidth: CGFloat) {
        let normalizedX = Float(max(0.0, min(1.0, point.x / max(1.0, barWidth))))
        stateStore.triggerTouchRipple(normalizedX: normalizedX)
        guard let delegate = stateStore.systemDelegate else { return }
        delegate.handleAppLongPress(bundleId: bundleId)
        performLightHaptic()
    }

    @MainActor
    private func scheduleAppLongPress(bundleId: String) {
        cancelAppLongPress()
        let token = singleTouchSessionToken
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.fireAppLongPressIfValid(bundleId: bundleId, sessionToken: token)
            }
        }
        appLongPressWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.appLongPressDuration, execute: workItem)
    }

    private func cancelAppLongPress() {
        singleTouchSessionToken &+= 1
        appLongPressWorkItem?.cancel()
        appLongPressWorkItem = nil
    }

    @MainActor
    private func fireAppLongPressIfValid(bundleId: String, sessionToken: UInt64) {
        guard sessionToken == singleTouchSessionToken,
              mode == .singleFingerCandidate,
              activeTouches.count == 1,
              singleTouchMaxMovement < Self.appLongPressMaxMovement else {
            return
        }
        appLongPressWorkItem = nil
        // Suppress release tap once long-press fires.
        mode = .multiFingerSettling
        triggerAppLongPress(bundleId: bundleId, at: singleTouchStartLocation, barWidth: lastBarWidth)
    }

    @MainActor
    internal func performMediaScrub(at location: CGPoint, in view: NSView) {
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
    public func executeHitTarget(
        _ target: BarHitTarget,
        at point: CGPoint,
        barWidth: CGFloat,
        triggerRipple: Bool = true
    ) {
        guard target != .none else { return }
        if triggerRipple {
            let normalizedX = Float(max(0.0, min(1.0, point.x / max(1.0, barWidth))))
            stateStore.triggerTouchRipple(normalizedX: normalizedX)
        }
        guard let delegate = stateStore.systemDelegate else { return }

        switch target {
        case .none:
            break
        case .virtualEsc:
            delegate.pressEscape()
            performLightHaptic()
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
        case .agent(let source):
            delegate.openAgentApp(source)
            performLightHaptic()
        case .micGuardToggle:
            delegate.toggleMicMute()
            performLightHaptic()
        case .telemetryPeek:
            delegate.showTelemetryPeek()
            performLightHaptic()
        case .instrumentToggle:
            delegate.toggleInstrumentMode()
            performLightHaptic()
        case .instrumentExit:
            releaseAllInstrumentTouches()
            lastTrackedInstrumentKind = nil
            delegate.exitInstrumentMode()
            performLightHaptic()
        case .instrumentSelect(let kind):
            releaseAllInstrumentTouches()
            lastTrackedInstrumentKind = kind
            delegate.selectInstrument(kind)
            performLightHaptic()
        case .instrumentOctaveDown:
            delegate.instrumentShiftOctave(delta: -1)
            performLightHaptic()
        case .instrumentOctaveUp:
            delegate.instrumentShiftOctave(delta: 1)
            performLightHaptic()
        case .instrumentToneCycle:
            delegate.instrumentCycleTone()
            performLightHaptic()
        case .instrumentJamSyncToggle:
            delegate.instrumentToggleJamSync()
            performLightHaptic()
        case .instrumentAutoTuneToggle:
            delegate.instrumentToggleAutoTune()
            performLightHaptic()
        case .pianoKey, .drumPad, .guitarFret, .thereminSurface, .djPad:
            // Instrument playing surfaces are driven via press-drag-release lifecycle.
            break
        case .handyControl(let action):
            delegate.handleHandyControl(action)
            performLightHaptic()
        case .actionSlot(let id):
            delegate.executeAction(id: id)
            performLightHaptic()
        }
    }

    @MainActor
    private func handleSingleFingerTapRelease(at releasePoint: CGPoint, barWidth: CGFloat, now: TimeInterval) {
        let contactDuration = now - singleTouchStartTime
        let hasTransient = stateStore.hasTransientAnimation

        // Anti-typo palm rejection (1-finger taps ONLY; never blocks multi-finger gestures).
        // When skipping an active transient HUD / animation, use a lighter graze floor and don't
        // suppress intentional taps right after shortcuts or hotkeys.
        let minDuration = hasTransient ? Self.minSkipTapDuration : Self.minSingleTapDuration
        if contactDuration < minDuration {
            return
        }
        if !hasTransient && isSuppressedByRecentTyping(touchStart: singleTouchStartTime, touchEnd: now) {
            return
        }
        if singleTouchMaxMovement > Self.singleTapMaxMovement {
            return
        }

        // Tap-to-skip: immediately dismiss any active HUD overlay or Demo Aurora, then pass
        // straight through to execute the underlying target at the same tap coordinate.
        let dismissed = hasTransient ? stateStore.dismissTransientAnimations() : TransientAnimationSnapshot()

        let settledState = stateStore.state
        var target = renderer.hitTestAction(at: releasePoint, state: settledState)
        if target == .none && singleTouchMaxMovement < 12.0 {
            target = initialSingleTarget
        }

        // Toggle-close ergonomics: if tapping the telemetry strip while Telemetry Peek is open,
        // dismissing the peek IS the desired action (avoid immediately re-opening it).
        if case .telemetryPeek = dismissed.hadHUD, target == .telemetryPeek {
            let normalizedX = Float(max(0.0, min(1.0, releasePoint.x / max(1.0, barWidth))))
            stateStore.triggerTouchRipple(normalizedX: normalizedX)
            performLightHaptic()
            return
        }

        if target == .none {
            if dismissed.wasActive {
                let normalizedX = Float(max(0.0, min(1.0, releasePoint.x / max(1.0, barWidth))))
                stateStore.triggerTouchRipple(normalizedX: normalizedX)
                performLightHaptic()
            }
            return
        }

        executeHitTarget(target, at: releasePoint, barWidth: barWidth, triggerRipple: true)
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
        cancelAppLongPress()
        mode = .idle
        sessionStartTime = 0
        maxFingerCountInSession = 0
        initialSingleTarget = .none
        singleTouchStartLocation = .zero
        singleTouchStartTime = 0
        singleTouchMaxMovement = 0
        twoFingerStartCentroidX = 0
        twoFingerMaxMovement = 0
        threeFingerStartCentroidX = 0
        threeFingerMaxMovement = 0
        fourFingerStartCentroidX = 0
        fourFingerMaxMovement = 0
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
