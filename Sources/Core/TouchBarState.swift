import Foundation
import CoreGraphics
import AppKit
import QuartzCore

// MARK: - Section 1: Shared Data Types

public enum BarLayer: String, Equatable, Sendable {
    case base
    case fn
    case cmd
    case opt
}

public enum HUDFeedback: Equatable, Sendable {
    case none
    case volume(level: Float, muted: Bool)        // 0.0...1.0
    case brightness(level: Float)                // 0.0...1.0
    case toast(text: String, accentHex: String)
}

public enum HandyMode: String, Equatable, Sendable {
    case hidden
    case recording
    case transcribing
    case processing
}

public struct HandyVisualState: Equatable, Sendable {
    public var mode: HandyMode = .hidden
    public var levels: [Float] = Array(repeating: 0, count: 16)

    public init() {}

    public init(mode: HandyMode, levels: [Float] = Array(repeating: 0, count: 16)) {
        self.mode = mode
        self.levels = levels
    }
}

public struct HardwareSnapshot: Equatable, Sendable {
    public var cpuTempC: Double = 0          // 0 if unavailable
    public var fanRPM: Int = 0
    public var batteryWatts: Double = 0      // positive = discharge watts
    public var batteryPct: Int = 0
    public var isCharging: Bool = false
    public var cpuLoadPct: Int = 0
    public var dgpuActive: Bool = false
    public var timeString: String = ""       // "16:45"

    public init() {}

    public init(
        cpuTempC: Double,
        fanRPM: Int = 0,
        batteryWatts: Double = 0,
        batteryPct: Int = 0,
        isCharging: Bool = false,
        cpuLoadPct: Int = 0,
        dgpuActive: Bool = false,
        timeString: String = ""
    ) {
        self.cpuTempC = cpuTempC
        self.fanRPM = fanRPM
        self.batteryWatts = batteryWatts
        self.batteryPct = batteryPct
        self.isCharging = isCharging
        self.cpuLoadPct = cpuLoadPct
        self.dgpuActive = dgpuActive
        self.timeString = timeString
    }
}

public struct MediaSnapshot: Equatable, Sendable {
    public var title: String = ""
    public var artist: String = ""
    public var appName: String = ""
    public var isPlaying: Bool = false
    public var progress: Double = 0          // 0.0...1.0
    public var duration: Double = 0          // seconds

    public init() {}

    public init(
        title: String,
        artist: String = "",
        appName: String = "",
        isPlaying: Bool = false,
        progress: Double = 0,
        duration: Double = 0
    ) {
        self.title = title
        self.artist = artist
        self.appName = appName
        self.isPlaying = isPlaying
        self.progress = progress
        self.duration = duration
    }
}

public struct BarNotification: Equatable, Sendable {
    public var app: String                   // e.g. "telegram"
    public var title: String                 // e.g. "TG · 3" or sender preview
    public var unread: Int
    public var accentHex: String             // e.g. "#2AABEE"
    /// Arrival timestamp in Unix epoch seconds (`Date().timeIntervalSince1970`).
    public var timestamp: TimeInterval

    public init(
        app: String,
        title: String,
        unread: Int,
        accentHex: String,
        timestamp: TimeInterval
    ) {
        self.app = app
        self.title = title
        self.unread = unread
        self.accentHex = accentHex
        self.timestamp = timestamp
    }
}

public struct BarProgress: Equatable, Sendable {
    public var source: String
    public var label: String
    public var value: Double                 // 0.0...1.0
    public var accentHex: String

    public init(source: String, label: String, value: Double, accentHex: String) {
        self.source = source
        self.label = label
        self.value = value
        self.accentHex = accentHex
    }
}

public struct QuickAppItem: Equatable, Sendable {
    public var bundleId: String
    public var name: String                  // short 3-8 char display label
    public var isActive: Bool
    public var unreadBadge: Int

    public init(bundleId: String, name: String, isActive: Bool, unreadBadge: Int = 0) {
        self.bundleId = bundleId
        self.name = name
        self.isActive = isActive
        self.unreadBadge = unreadBadge
    }
}

public struct BarActionSlot: Equatable, Sendable {
    public var id: String                    // action identifier passed to ActionHandler
    public var label: String                 // short crisp OLED label
    public var accentHex: String             // "#FFFFFF", "#38BDF8", "#F59E0B", "#EF4444", "#22C55E"
    public var isActive: Bool

    public init(
        id: String,
        label: String,
        accentHex: String = "#E5E7EB",
        isActive: Bool = false
    ) {
        self.id = id
        self.label = label
        self.accentHex = accentHex
        self.isActive = isActive
    }
}

/// Complete immutable render snapshot passed from Core -> Renderer on MainActor/MainThread.
public struct BarRenderState: Equatable, Sendable {
    public var activeLayer: BarLayer = .base
    public var hud: HUDFeedback = .none
    public var hudAlpha: Float = 0           // 0..1 fade envelope
    public var handy: HandyVisualState = HandyVisualState()
    public var hardware: HardwareSnapshot = HardwareSnapshot()
    public var media: MediaSnapshot = MediaSnapshot()
    public var notification: BarNotification? = nil
    public var progress: BarProgress? = nil
    public var apps: [QuickAppItem] = []
    public var fnSlots: [BarActionSlot] = []
    public var cmdSlots: [BarActionSlot] = []
    public var optSlots: [BarActionSlot] = []
    public var frontmostAppName: String = ""
    public var touchX: Float = -1            // normalized 0..1 active finger X, or -1 if none
    public var touchCount: Int = 0
    public var demoAuroraActive: Bool = false
    public var animationTime: Double = 0     // monotonically increasing seconds while animating

    public init() {}
}

// MARK: - Section 3: Renderer Contract Protocols & Hit Targets

public enum BarHitTarget: Equatable, Sendable {
    case none
    case app(bundleId: String)
    case mediaScrub(normalizedProgress: Double)
    case mediaPlayPause
    case notification(app: String)
    case actionSlot(id: String)
}

public protocol BarRendererProtocol: AnyObject {
    func attach(to view: NSView)
    func layout(bounds: CGRect)
    func render(state: BarRenderState, dt: Double)
    /// Returns hit-target metadata for 1-finger tap/drag at view-local point (x in 0..1004, y in 0..30).
    func hitTestAction(at point: CGPoint, state: BarRenderState) -> BarHitTarget
}

// MARK: - System Delegate & Thread-Safe State Store

public protocol BarSystemDelegate: AnyObject {
    func adjustVolume(delta: Float) -> (level: Float, muted: Bool)
    func adjustBrightness(delta: Float) -> Float
    func togglePlayPause()
    func seekMedia(normalizedProgress: Double)
    func activateApp(bundleId: String)
    func executeAction(id: String)
    func openNotificationApp(_ app: String)
}

private struct UncheckedStateMutator: @unchecked Sendable {
    let apply: (inout BarRenderState) -> Void
}

public final class BarStateStore: @unchecked Sendable {
    public static let shared = BarStateStore()

    /// Duration (seconds) over which HUD alpha smoothly eases from 1.0 to 0.0 after holdSeconds.
    public static let hudFadeDuration: TimeInterval = 0.28

    /// Duration (seconds) after arrival during which an unread notification runs its edge-pulse.
    public static let notificationPulseDuration: TimeInterval = 8.0

    private let lock = NSLock()
    private var _state = BarRenderState()

    // Main-thread-only HUD envelope bookkeeping.
    private var hudEnvelopeActive: Bool = false
    private var hudHoldUntil: CFTimeInterval = 0
    private var hudFallbackScheduled: Bool = false
    private var hudFallbackWorkItem: DispatchWorkItem?

    public var state: BarRenderState {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    public weak var systemDelegate: BarSystemDelegate?

    /// Called on main thread whenever visual state changes (drives 0-FPS idle / on-demand redraw).
    public var onStateChanged: ((_ needsContinuousAnimation: Bool) -> Void)?

    public init() {}

    /// Thread-safe state mutation. Executes synchronously if already on the main thread,
    /// otherwise dispatches asynchronously onto the main queue.
    public func update(_ mutate: @escaping (inout BarRenderState) -> Void) {
        if Thread.isMainThread {
            performUpdateOnMain(mutate)
        } else {
            let box = UncheckedStateMutator(apply: mutate)
            DispatchQueue.main.async { [weak self] in
                self?.performUpdateOnMain(box.apply)
            }
        }
    }

    /// Displays a transient HUD overlay at full opacity for `holdSeconds`, then smoothly
    /// decays `hudAlpha` to 0 and clears `hud = .none`.
    public func showHUD(_ hud: HUDFeedback, holdSeconds: Double = 1.1) {
        if Thread.isMainThread {
            performShowHUDOnMain(hud, holdSeconds: holdSeconds)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.performShowHUDOnMain(hud, holdSeconds: holdSeconds)
            }
        }
    }

    /// Returns `true` ONLY while a live animation requires 60 FPS rendering:
    /// active HUD fade/hold, Handy voice visualizer, aurora demo, active touch gesture,
    /// or an unread notification edge-pulse within 8 seconds of arrival.
    /// Returns `false` when idle so the display loop suspends to 0 FPS.
    public func needsContinuousAnimation() -> Bool {
        let current = state
        return Self.evaluateContinuousAnimation(for: current)
    }

    /// Advances `animationTime` and the HUD fade-out envelope on the main thread for one render tick.
    /// Called by `BarCanvasView` on each 60 Hz frame right before calling `renderer.render`.
    internal func advanceAnimation(dt: Double) -> BarRenderState {
        let clampedDt = max(0.0, min(dt, 0.1))

        lock.lock()
        var next = _state
        lock.unlock()

        next.animationTime += clampedDt

        if hudEnvelopeActive {
            let now = CACurrentMediaTime()
            if now < hudHoldUntil {
                next.hudAlpha = 1.0
            } else {
                let fadeElapsed = now - hudHoldUntil
                if fadeElapsed >= Self.hudFadeDuration {
                    next.hudAlpha = 0
                    next.hud = .none
                    hudEnvelopeActive = false
                    cancelHUDFallback()
                } else {
                    let t = Float(fadeElapsed / Self.hudFadeDuration)
                    let remaining = max(0.0, 1.0 - t)
                    // Smoothstep ease-out: crisp hold followed by silky melt to true OLED black.
                    next.hudAlpha = remaining * remaining * (3.0 - 2.0 * remaining)
                }
            }
        }

        lock.lock()
        _state = next
        lock.unlock()

        return next
    }

    // MARK: - Private Helpers (Main Thread)

    private func performUpdateOnMain(_ mutate: (inout BarRenderState) -> Void) {
        lock.lock()
        let previous = _state
        var next = previous
        lock.unlock()

        mutate(&next)

        // Keep HUD envelope consistent if caller manually cleared HUD or zeroed hudAlpha.
        if next.hud == .none || next.hudAlpha <= 0 {
            if previous.hud != next.hud || previous.hudAlpha != next.hudAlpha {
                next.hudAlpha = 0
                next.hud = .none
                hudEnvelopeActive = false
                cancelHUDFallback()
            }
        }

        guard next != previous else { return }

        lock.lock()
        _state = next
        lock.unlock()

        let needsAnim = Self.evaluateContinuousAnimation(for: next)
        onStateChanged?(needsAnim)
    }

    private func performShowHUDOnMain(_ hud: HUDFeedback, holdSeconds: Double) {
        lock.lock()
        var next = _state
        lock.unlock()

        if hud == .none {
            next.hud = .none
            next.hudAlpha = 0
            hudEnvelopeActive = false
            cancelHUDFallback()
        } else {
            next.hud = hud
            next.hudAlpha = 1.0
            hudEnvelopeActive = true
            hudHoldUntil = CACurrentMediaTime() + max(0.0, holdSeconds)
            scheduleHUDFallbackIfNeeded()
        }

        lock.lock()
        _state = next
        lock.unlock()

        let needsAnim = Self.evaluateContinuousAnimation(for: next)
        onStateChanged?(needsAnim)
    }

    /// Fallback deadline cleanup in case the canvas view is paused/dismissed during a HUD hold.
    /// Avoids per-frame work-item churn during rapid 60 Hz volume/brightness slides by reusing
    /// one scheduled check that reschedules itself if `hudHoldUntil` was extended.
    private func scheduleHUDFallbackIfNeeded() {
        guard !hudFallbackScheduled else { return }
        let deadlineOffset = max(0.05, (hudHoldUntil + Self.hudFadeDuration + 0.05) - CACurrentMediaTime())
        hudFallbackScheduled = true

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hudFallbackScheduled = false
            self.hudFallbackWorkItem = nil

            guard self.hudEnvelopeActive else { return }
            let now = CACurrentMediaTime()
            let finishTime = self.hudHoldUntil + Self.hudFadeDuration
            if now < finishTime {
                self.scheduleHUDFallbackIfNeeded()
                return
            }

            self.hudEnvelopeActive = false
            self.lock.lock()
            var next = self._state
            next.hudAlpha = 0
            next.hud = .none
            self._state = next
            self.lock.unlock()

            self.onStateChanged?(Self.evaluateContinuousAnimation(for: next))
        }
        hudFallbackWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + deadlineOffset, execute: workItem)
    }

    private func cancelHUDFallback() {
        hudFallbackWorkItem?.cancel()
        hudFallbackWorkItem = nil
        hudFallbackScheduled = false
    }

    private static func evaluateContinuousAnimation(for state: BarRenderState) -> Bool {
        if state.hudAlpha > 0 { return true }
        if state.handy.mode != .hidden { return true }
        if state.demoAuroraActive { return true }
        if state.touchCount > 0 { return true }
        if let notification = state.notification, notification.unread > 0 {
            let age = Date().timeIntervalSince1970 - notification.timestamp
            if age >= -1.0 && age < notificationPulseDuration {
                return true
            }
        }
        return false
    }
}
