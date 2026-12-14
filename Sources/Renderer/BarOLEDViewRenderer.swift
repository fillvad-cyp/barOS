import Foundation
import AppKit
import CoreGraphics
import QuartzCore
import Metal
import simd

// MARK: - Internal Color & Geometry Helpers

private struct BarRGBA: Equatable {
    let r: CGFloat
    let g: CGFloat
    let b: CGFloat
    let a: CGFloat

    init(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    var simd3: SIMD3<Float> {
        SIMD3<Float>(Float(r), Float(g), Float(b))
    }

    var nsColor: NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    func withAlpha(_ alpha: CGFloat) -> BarRGBA {
        BarRGBA(r, g, b, alpha)
    }

    static let black      = BarRGBA(0.000, 0.000, 0.000, 1.0)
    static let white      = BarRGBA(1.000, 1.000, 1.000, 1.0)
    static let crispWhite = BarRGBA(0.973, 0.980, 0.988, 1.0) // #F8FAFC
    static let secondary  = BarRGBA(0.796, 0.835, 0.882, 1.0) // #CBD5E1
    static let mutedText  = BarRGBA(0.580, 0.639, 0.722, 1.0) // #94A3B8
    static let dimmed     = BarRGBA(0.443, 0.443, 0.478, 1.0) // #71717A
    static let separator  = BarRGBA(0.247, 0.247, 0.275, 1.0) // #3F3F46
    static let hairline   = BarRGBA(0.122, 0.161, 0.216, 1.0) // #1F2937
    static let trackDark  = BarRGBA(0.118, 0.161, 0.231, 1.0) // #1E293B

    static let cyan       = BarRGBA(0.220, 0.741, 0.973, 1.0) // #38BDF8
    static let green      = BarRGBA(0.133, 0.773, 0.369, 1.0) // #22C55E
    static let amber      = BarRGBA(0.961, 0.620, 0.043, 1.0) // #F59E0B
    static let red        = BarRGBA(0.937, 0.267, 0.267, 1.0) // #EF4444
    static let violet     = BarRGBA(0.659, 0.333, 0.969, 1.0) // #A855F7
    static let coral      = BarRGBA(1.000, 0.220, 0.420, 1.0)

    static func parseHex(_ raw: String, fallback: BarRGBA = .cyan) -> BarRGBA {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let hex = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        let chars = Array(hex)

        if chars.count == 3 {
            let expanded = String([chars[0], chars[0], chars[1], chars[1], chars[2], chars[2]])
            return parseHex(expanded, fallback: fallback)
        }

        if chars.count == 6 || chars.count == 8 {
            var value: UInt64 = 0
            guard Scanner(string: hex).scanHexInt64(&value) else { return fallback }
            if chars.count == 6 {
                let r = CGFloat((value >> 16) & 0xFF) / 255.0
                let g = CGFloat((value >> 8) & 0xFF) / 255.0
                let b = CGFloat(value & 0xFF) / 255.0
                return BarRGBA(r, g, b, 1.0)
            } else {
                let r = CGFloat((value >> 24) & 0xFF) / 255.0
                let g = CGFloat((value >> 16) & 0xFF) / 255.0
                let b = CGFloat((value >> 8) & 0xFF) / 255.0
                let a = CGFloat(value & 0xFF) / 255.0
                return BarRGBA(r, g, b, a)
            }
        }

        return fallback
    }
}

private struct StoredHitZone {
    let rect: CGRect
    let target: BarHitTarget
    let mediaScrubBarMinX: CGFloat
    let mediaScrubBarMaxX: CGFloat

    init(rect: CGRect, target: BarHitTarget) {
        self.rect = rect
        self.target = target
        self.mediaScrubBarMinX = 0
        self.mediaScrubBarMaxX = 0
    }

    init(mediaScrubRect: CGRect, barMinX: CGFloat, barMaxX: CGFloat) {
        self.rect = mediaScrubRect
        self.target = .mediaScrub(normalizedProgress: 0)
        self.mediaScrubBarMinX = barMinX
        self.mediaScrubBarMaxX = barMaxX
    }
}

private struct BaseZoneLayout {
    let leftZone: CGRect
    let centerZone: CGRect
    let rightZone: CGRect
    let modifierTagWidth: CGFloat
}

// MARK: - Dirty-Check Keys (Equatable only — zero Hashable requirement on Core structs)

private struct MediaRenderKey: Equatable {
    let title: String
    let artist: String
    let isPlaying: Bool
    let quantizedProgress: Int
}

private struct NotificationRenderKey: Equatable {
    let app: String
    let title: String
    let unread: Int
    let accentHex: String
}

private struct ProgressRenderKey: Equatable {
    let label: String
    let quantizedPct: Int
    let accentHex: String
}

private enum TextContentKey: Equatable {
    case aurora(mode: HandyMode, demo: Bool)
    case modifier(layer: BarLayer, slots: [BarActionSlot])
    case base(
        apps: [QuickAppItem],
        notification: NotificationRenderKey?,
        media: MediaRenderKey?,
        progress: ProgressRenderKey?,
        hardware: HardwareSnapshot
    )
}

private struct TextOverlayKey: Equatable {
    let widthPx: Int
    let heightPx: Int
    let driftHalfPx: Int
    let content: TextContentKey
}

private struct HUDTextKey: Equatable {
    let widthPx: Int
    let heightPx: Int
    let hud: HUDFeedback
}

private struct HitLayoutSignature: Equatable {
    let widthPt: Int
    let heightPt: Int
    let hudBlocking: Bool
    let auroraBlocking: Bool
    let activeLayer: BarLayer
    let apps: [QuickAppItem]
    let notificationApp: String?
    let hasMedia: Bool
    let fnSlotIDs: [String]
    let cmdSlotIDs: [String]
    let optSlotIDs: [String]
}

// MARK: - BarOLEDMetalRenderer

/// True-black OLED Metal + CoreGraphics layered renderer for BarOS (1004x30 pt / 2008x60 px @2x).
///
/// Architecture:
/// - Bottom layer: `CAMetalLayer` (runtime-compiled MSL shaders, `bgra8Unorm`, `framebufferOnly = true`,
///   `presentsWithTransaction = false`) with automatic CoreGraphics fallback when Metal is unavailable.
/// - Middle layer: Transparent `@2x` `CALayer` (`textLayer`) rasterized via CoreGraphics / `NSAttributedString`
///   ONLY when discrete UI state changes (dirty-key check = 0 text redraws during 60 FPS GPU animations).
/// - Top layer: Transparent `@2x` `CALayer` (`hudTextLayer`) for centered HUD readouts (`VOL 64%`, `MUTED`,
///   `BRI 80%`, toasts) whose `opacity` tracks `state.hudAlpha` directly without CoreGraphics redraws during fade.
public final class BarOLEDMetalRenderer: BarRendererProtocol, @unchecked Sendable {

    // MARK: - Layer Hierarchy

    private weak var hostLayer: CALayer?
    private var metalLayer: CAMetalLayer?
    private var fallbackLayer: CALayer?
    private let textLayer: CALayer = CALayer()
    private let hudTextLayer: CALayer = CALayer()

    // MARK: - Metal Pipeline State

    private var metalDevice: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var isMetalReady: Bool = false

    // MARK: - Geometry & Caching

    private var currentBounds: CGRect = CGRect(x: 0, y: 0, width: 1004, height: 30)
    private var backingScale: CGFloat = 2.0
    private let srgbColorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private var lastTextOverlayKey: TextOverlayKey?
    private var lastHUDTextKey: HUDTextKey?
    private var lastHitLayoutSignature: HitLayoutSignature?
    private var cachedHitZones: [StoredHitZone] = []

    // MARK: - Live Shader Animation State

    private var forceMetalFrame: Bool = true
    private var lastSubmittedUniforms: BarShaderUniforms?
    private var smoothBins: [Float] = Array(repeating: 0, count: 16)
    private var smoothEnergy: Float = 0
    private var auroraFade: Float = 0
    private var wasAuroraVisible: Bool = false
    private var lastTouchX: Float = -1
    private var touchIntensity: Float = 0

    // MARK: - Cached Fonts & Styles

    private let appActiveFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
    private let appInactiveFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
    private let mediaArtistFont = NSFont.systemFont(ofSize: 10.5, weight: .regular)
    private let mediaTitleFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)
    private let notifFont = NSFont.systemFont(ofSize: 11.0, weight: .medium)
    private let progressLabelFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)
    private let hwFont = NSFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .medium)
    private let hwClockFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
    private let hwBadgeFont = NSFont.systemFont(ofSize: 10.0, weight: .semibold)
    private let modifierTagFont = NSFont.systemFont(ofSize: 10.5, weight: .bold)
    private let slotFont = NSFont.systemFont(ofSize: 11.0, weight: .medium)
    private let slotActiveFont = NSFont.systemFont(ofSize: 11.0, weight: .semibold)
    private let auroraLabelFont = NSFont.systemFont(ofSize: 10.0, weight: .semibold)
    private let hudLabelFont = NSFont.systemFont(ofSize: 12.0, weight: .semibold)
    private let hudValueFont = NSFont.monospacedDigitSystemFont(ofSize: 13.0, weight: .bold)
    private let hudToastFont = NSFont.systemFont(ofSize: 12.0, weight: .medium)

    // MARK: - Init

    public init() {
        configureOverlayLayer(textLayer)
        configureOverlayLayer(hudTextLayer)
        hudTextLayer.opacity = 0
        setupMetalPipeline()
    }

    // MARK: - BarRendererProtocol

    public func attach(to view: NSView) {
        MainActor.assumeIsolated {
            self.attachOnMain(to: view)
        }
    }

    public func layout(bounds: CGRect) {
        guard bounds.width > 1 && bounds.height > 1 else { return }
        let changed = bounds != currentBounds
        currentBounds = bounds

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyLayerFrames(bounds: bounds)
        CATransaction.commit()

        if changed {
            lastTextOverlayKey = nil
            lastHUDTextKey = nil
            lastHitLayoutSignature = nil
            forceMetalFrame = true
            lastSubmittedUniforms = nil
        }
    }

    public func render(state: BarRenderState, dt: Double) {
        guard currentBounds.width > 1 && currentBounds.height > 1 else { return }

        let safeDt = dt.isFinite ? max(0.0, min(dt, 0.05)) : 0.0
        let hudActive = isHUDActive(state)
        let auroraActive = isAuroraActive(state)
        let notifState = evaluateNotification(state.notification)

        // 1. Update hit-test cache whenever interactive geometry changed
        syncHitZonesIfNeeded(for: state)

        // 2. Advance internal smoothing envelopes (FFT bins, aurora fade, touch spotlight)
        updateAnimationEnvelopes(state: state, dt: safeDt, auroraActive: auroraActive)

        // 3. Determine active GPU shader mode
        let shaderMode: BarShaderMode
        if hudActive {
            shaderMode = .hudSlider
        } else if auroraActive {
            shaderMode = .aurora
        } else {
            shaderMode = .ambient
        }

        // 4. Submit GPU Metal (or CoreGraphics fallback) background frame ONLY when needed
        let uniforms = buildUniforms(
            state: state,
            mode: shaderMode,
            notifState: notifState
        )
        let needsBackgroundFrame = forceMetalFrame || (lastSubmittedUniforms != uniforms)

        if needsBackgroundFrame {
            if isMetalReady {
                renderMetalFrame(uniforms: uniforms)
            } else {
                renderFallbackBackgroundFrame(mode: shaderMode, uniforms: uniforms)
            }
            forceMetalFrame = false
            lastSubmittedUniforms = uniforms
        }

        // 5. Update discrete Retina text overlay (dirty-checked -> 0 redraws during 60 FPS animations)
        let textKey = makeTextOverlayKey(
            state: state,
            auroraActive: auroraActive,
            notifVisible: notifState.visible
        )
        if textKey != lastTextOverlayKey {
            lastTextOverlayKey = textKey
            redrawTextOverlay(
                state: state,
                auroraActive: auroraActive,
                notifVisible: notifState.visible,
                driftX: CGFloat(textKey.driftHalfPx) * 0.5
            )
        }

        // 6. Update HUD text overlay (dirty-checked on HUD content, NOT hudAlpha!)
        let hudKey = HUDTextKey(
            widthPx: max(1, Int(round(currentBounds.width * backingScale))),
            heightPx: max(1, Int(round(currentBounds.height * backingScale))),
            hud: state.hud
        )
        if hudKey != lastHUDTextKey {
            lastHUDTextKey = hudKey
            if state.hud == .none {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                hudTextLayer.contents = nil
                CATransaction.commit()
            } else {
                redrawHUDTextOverlay(hud: state.hud)
            }
        }

        // 7. Smooth GPU-composited layer cross-fade between base/aurora text and HUD text
        let hudOpacity: Float = (state.hud == .none) ? 0.0 : min(1.0, max(0.0, state.hudAlpha))
        let baseTextOpacity: Float = hudOpacity > 0.05 ? max(0.0, 1.0 - hudOpacity * 1.45) : 1.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if abs(hudTextLayer.opacity - hudOpacity) > 0.001 {
            hudTextLayer.opacity = hudOpacity
        }
        if abs(textLayer.opacity - baseTextOpacity) > 0.001 {
            textLayer.opacity = baseTextOpacity
        }
        CATransaction.commit()
    }

    public func hitTestAction(at point: CGPoint, state: BarRenderState) -> BarHitTarget {
        guard currentBounds.width > 1 && currentBounds.height > 1 else { return .none }
        guard point.x >= 0, point.x <= currentBounds.width,
              point.y >= 0, point.y <= currentBounds.height else {
            return .none
        }

        syncHitZonesIfNeeded(for: state)

        for zone in cachedHitZones {
            if zone.rect.contains(point) {
                if case .mediaScrub = zone.target {
                    let span = max(1.0, zone.mediaScrubBarMaxX - zone.mediaScrubBarMinX)
                    let norm = Double((point.x - zone.mediaScrubBarMinX) / span)
                    return .mediaScrub(normalizedProgress: min(1.0, max(0.0, norm)))
                }
                return zone.target
            }
        }
        return .none
    }

    // MARK: - Main-Actor Attachment & Metal Setup

    @MainActor
    private func attachOnMain(to view: NSView) {
        view.wantsLayer = true
        let root: CALayer
        if let existing = view.layer {
            root = existing
        } else {
            let created = CALayer()
            view.layer = created
            root = created
        }

        // Detach prior sublayers if re-attaching
        metalLayer?.removeFromSuperlayer()
        fallbackLayer?.removeFromSuperlayer()
        textLayer.removeFromSuperlayer()
        hudTextLayer.removeFromSuperlayer()

        let scale = view.window?.backingScaleFactor ?? 2.0
        backingScale = scale > 0 ? scale : 2.0

        let initialBounds = (view.bounds.width > 1 && view.bounds.height > 1)
            ? view.bounds
            : CGRect(x: 0, y: 0, width: 1004, height: 30)
        currentBounds = initialBounds
        hostLayer = root

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        root.backgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        root.isOpaque = true

        if isMetalReady, let device = metalDevice {
            let ml = CAMetalLayer()
            ml.device = device
            ml.pixelFormat = .bgra8Unorm
            ml.framebufferOnly = true
            ml.presentsWithTransaction = false
            ml.displaySyncEnabled = false
            ml.isOpaque = true
            ml.backgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
            ml.contentsScale = backingScale
            ml.actions = disabledLayerActions()
            root.addSublayer(ml)
            metalLayer = ml
            fallbackLayer = nil
        } else {
            let fb = CALayer()
            fb.isOpaque = true
            fb.backgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
            fb.contentsScale = backingScale
            fb.actions = disabledLayerActions()
            root.addSublayer(fb)
            fallbackLayer = fb
            metalLayer = nil
        }

        textLayer.contentsScale = backingScale
        hudTextLayer.contentsScale = backingScale
        root.addSublayer(textLayer)
        root.addSublayer(hudTextLayer)

        applyLayerFrames(bounds: initialBounds)
        CATransaction.commit()

        lastTextOverlayKey = nil
        lastHUDTextKey = nil
        lastHitLayoutSignature = nil
        forceMetalFrame = true
        lastSubmittedUniforms = nil
    }

    private func setupMetalPipeline() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            isMetalReady = false
            return
        }

        do {
            let library = try device.makeLibrary(source: BarMetalShaders.source, options: nil)
            guard let vertexFn = library.makeFunction(name: BarMetalShaders.vertexFunctionName),
                  let fragmentFn = library.makeFunction(name: BarMetalShaders.fragmentFunctionName) else {
                isMetalReady = false
                return
            }

            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFn
            desc.fragmentFunction = fragmentFn
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm

            let pipeline = try device.makeRenderPipelineState(descriptor: desc)
            self.metalDevice = device
            self.commandQueue = queue
            self.pipelineState = pipeline
            self.isMetalReady = true
        } catch {
            // Automatic graceful fallback to CoreGraphics if shader compilation fails
            self.metalDevice = nil
            self.commandQueue = nil
            self.pipelineState = nil
            self.isMetalReady = false
        }
    }

    private func configureOverlayLayer(_ layer: CALayer) {
        layer.isOpaque = false
        layer.backgroundColor = nil
        layer.contentsScale = backingScale
        layer.contentsGravity = .resize
        layer.actions = disabledLayerActions()
    }

    private func disabledLayerActions() -> [String: any CAAction] {
        [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "contents": NSNull(),
            "opacity": NSNull(),
            "hidden": NSNull()
        ]
    }

    private func applyLayerFrames(bounds: CGRect) {
        let localRect = CGRect(origin: .zero, size: bounds.size)
        if let ml = metalLayer {
            ml.frame = localRect
            ml.contentsScale = backingScale
            ml.drawableSize = CGSize(
                width: max(1, round(bounds.width * backingScale)),
                height: max(1, round(bounds.height * backingScale))
            )
        }
        if let fb = fallbackLayer {
            fb.frame = localRect
            fb.contentsScale = backingScale
        }
        textLayer.frame = localRect
        textLayer.contentsScale = backingScale
        hudTextLayer.frame = localRect
        hudTextLayer.contentsScale = backingScale
    }

    // MARK: - Animation Envelopes & Frame Gating (0 FPS Idle)

    private func isHUDActive(_ state: BarRenderState) -> Bool {
        state.hud != .none && state.hudAlpha > 0.05
    }

    private func isAuroraActive(_ state: BarRenderState) -> Bool {
        state.handy.mode != .hidden || state.demoAuroraActive
    }

    private struct NotificationEval {
        let visible: Bool
        let isPulsing: Bool
        let intensity: Float
        let accent: BarRGBA
    }

    private func evaluateNotification(_ notification: BarNotification?) -> NotificationEval {
        guard let notif = notification else {
            return NotificationEval(visible: false, isPulsing: false, intensity: 0, accent: .cyan)
        }
        let nowEpoch = Date().timeIntervalSince1970
        let age: TimeInterval
        if notif.timestamp <= 0 {
            age = 0
        } else if notif.timestamp > 1_000_000_000 {
            age = nowEpoch - notif.timestamp
        } else {
            age = CACurrentMediaTime() - notif.timestamp
        }

        let recent = age >= -2.0 && age < 30.0
        let visible = notif.unread > 0 || recent
        guard visible else {
            return NotificationEval(visible: false, isPulsing: false, intensity: 0, accent: .cyan)
        }

        let pulsing = (notif.unread > 0 || recent) && age >= -2.0 && age < 8.0
        let intensity: Float = pulsing ? 1.0 : 0.36
        let accent = BarRGBA.parseHex(notif.accentHex, fallback: .cyan)
        return NotificationEval(visible: true, isPulsing: pulsing, intensity: intensity, accent: accent)
    }

    private func updateAnimationEnvelopes(state: BarRenderState, dt: Double, auroraActive: Bool) {
        let dtScale = dt > 0 ? Float(dt * 60.0) : 1.0

        // 1. Aurora fade-in + 16-bin FFT smoothing
        if auroraActive {
            if !wasAuroraVisible {
                auroraFade = 0.20
                wasAuroraVisible = true
            } else if auroraFade < 1.0 {
                let step = dt > 0 ? Float(dt * 6.0) : 0.20
                auroraFade = min(1.0, auroraFade + step)
            }

            let rawLevels = state.handy.levels
            let hasLiveFFT = rawLevels.contains { $0 > 0.008 }
            let t = Float(state.animationTime)

            var energySum: Float = 0
            for i in 0..<16 {
                let target: Float
                if hasLiveFFT && i < rawLevels.count {
                    let clamped = min(1.0, max(0.0, rawLevels[i]))
                    target = powf(clamped, 0.72)
                } else if state.demoAuroraActive {
                    // Lush organic synthetic vocal spectrum for Aurora Demo mode
                    let fi = Float(i)
                    let centerWeight = 1.0 - (fi / 16.0) * 0.42
                    let waveA = 0.5 + 0.5 * sinf(t * 2.9 - fi * 0.42)
                    let waveB = 0.5 + 0.5 * sinf(t * 4.7 + fi * 0.68)
                    let swell = 0.55 + 0.45 * sinf(t * 1.45)
                    target = min(1.0, max(0.08, (0.24 + 0.58 * waveA * waveB * swell) * centerWeight))
                } else {
                    target = 0
                }

                let baseAlpha: Float = (target > smoothBins[i]) ? 0.45 : 0.14
                let alpha = dt > 0 ? (1.0 - powf(1.0 - baseAlpha, dtScale)) : baseAlpha
                smoothBins[i] += (target - smoothBins[i]) * alpha
                energySum += smoothBins[i]
            }

            let avgEnergy = energySum / 16.0
            let eBaseAlpha: Float = (avgEnergy > smoothEnergy) ? 0.40 : 0.12
            let eAlpha = dt > 0 ? (1.0 - powf(1.0 - eBaseAlpha, dtScale)) : eBaseAlpha
            smoothEnergy += (avgEnergy - smoothEnergy) * eAlpha
        } else if wasAuroraVisible {
            wasAuroraVisible = false
            auroraFade = 0
            smoothEnergy = 0
            for i in 0..<16 { smoothBins[i] = 0 }
        }

        // 2. Touch-follow luminous spotlight
        // Clears immediately when finger lifts so the final settled frame before 0-FPS idle is pure #000000.
        if state.touchX >= 0 && state.touchCount > 0 {
            lastTouchX = min(1.0, max(0.0, state.touchX))
            touchIntensity = dt > 0 ? min(1.0, touchIntensity + Float(dt * 16.0)) : 1.0
        } else {
            touchIntensity = 0
            lastTouchX = -1
        }
    }

    private func buildUniforms(
        state: BarRenderState,
        mode: BarShaderMode,
        notifState: NotificationEval
    ) -> BarShaderUniforms {
        let pxW = Float(max(1.0, round(currentBounds.width * backingScale)))
        let pxH = Float(max(1.0, round(currentBounds.height * backingScale)))
        let animTime = Float(state.animationTime)

        // When ambient mode is settled (not pulsing), freeze time at 0.55 so uniforms stay
        // byte-identical across idle ticks (0 FPS GPU submission).
        let effectiveTime: Float = (mode == .ambient && !notifState.isPulsing) ? 0.55 : animTime

        var u = BarShaderUniforms(
            resolution: SIMD2<Float>(pxW, pxH),
            time: effectiveTime,
            mode: mode
        )

        switch mode {
        case .ambient:
            let progressVal: Float = state.progress.map { Float(min(1.0, max(0.0, $0.value))) } ?? -1
            let progressCol = state.progress.map { BarRGBA.parseHex($0.accentHex, fallback: .cyan) } ?? .cyan
            u.params2 = SIMD4<Float>(lastTouchX, touchIntensity, progressVal, notifState.intensity)
            u.notifyColor = SIMD4<Float>(notifState.accent.simd3, 0)
            u.progressColor = SIMD4<Float>(progressCol.simd3, 0)

        case .aurora:
            let subMode: Float
            switch state.handy.mode {
            case .transcribing:
                subMode = 1.0
            case .processing:
                subMode = 2.0
            case .recording, .hidden:
                subMode = 0.0
            }
            u.params1 = SIMD4<Float>(subMode, 0, 0, 0)
            u.notifyColor = SIMD4<Float>(0, 0, 0, auroraFade)
            u.progressColor = SIMD4<Float>(0, 0, 0, smoothEnergy)
            u.setLevels(smoothBins)

        case .hudSlider:
            let clampedAlpha = min(1.0, max(0.0, state.hudAlpha))
            switch state.hud {
            case .volume(let level, let muted):
                u.params1 = SIMD4<Float>(0.0, min(1.0, max(0.0, level)), clampedAlpha, muted ? 1.0 : 0.0)
                u.hudAccent = SIMD4<Float>((muted ? BarRGBA.red : BarRGBA.cyan).simd3, 0)
            case .brightness(let level):
                u.params1 = SIMD4<Float>(1.0, min(1.0, max(0.0, level)), clampedAlpha, 0.0)
                u.hudAccent = SIMD4<Float>(BarRGBA.amber.simd3, 0)
            case .toast(_, let accentHex):
                let accent = BarRGBA.parseHex(accentHex, fallback: .cyan)
                u.params1 = SIMD4<Float>(2.0, 0.5, clampedAlpha, 0.0)
                u.hudAccent = SIMD4<Float>(accent.simd3, 0)
            case .none:
                u.params1 = SIMD4<Float>(0.0, 0.0, 0.0, 0.0)
            }
        }

        return u
    }

    // MARK: - Metal Submission

    private func renderMetalFrame(uniforms: BarShaderUniforms) {
        guard let metalLayer,
              let commandQueue,
              let pipelineState else { return }

        autoreleasepool {
            guard let drawable = metalLayer.nextDrawable(),
                  let commandBuffer = commandQueue.makeCommandBuffer() else {
                return
            }

            let passDesc = MTLRenderPassDescriptor()
            passDesc.colorAttachments[0].texture = drawable.texture
            passDesc.colorAttachments[0].loadAction = .clear
            passDesc.colorAttachments[0].storeAction = .store
            passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
                return
            }

            var localUniforms = uniforms
            encoder.setRenderPipelineState(pipelineState)
            encoder.setFragmentBytes(
                &localUniforms,
                length: MemoryLayout<BarShaderUniforms>.stride,
                index: 0
            )
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()

            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }

    // MARK: - CoreGraphics Fallback Renderer (when MTLCreateSystemDefaultDevice() is nil)

    private func renderFallbackBackgroundFrame(
        mode: BarShaderMode,
        uniforms: BarShaderUniforms
    ) {
        guard let fallbackLayer else { return }
        let pxW = max(1, Int(round(currentBounds.width * backingScale)))
        let pxH = max(1, Int(round(currentBounds.height * backingScale)))
        guard let ctx = makeBitmapContext(widthPx: pxW, heightPx: pxH) else { return }

        let w = currentBounds.width
        let h = currentBounds.height
        ctx.scaleBy(x: backingScale, y: backingScale)

        // Pure #000000 OLED black base
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        let t = Double(uniforms.params0.z)

        switch mode {
        case .ambient:
            // 1. Right-edge notification breath
            let notifyIntensity = CGFloat(uniforms.params2.w)
            if notifyIntensity > 0.001 {
                let breath = CGFloat(0.52 + 0.48 * sin(t * 2.8)) * notifyIntensity
                let nr = CGFloat(uniforms.notifyColor.x)
                let ng = CGFloat(uniforms.notifyColor.y)
                let nb = CGFloat(uniforms.notifyColor.z)
                let comps: [CGFloat] = [
                    nr, ng, nb, 0.55 * breath,
                    nr, ng, nb, 0.14 * breath,
                    nr, ng, nb, 0.0
                ]
                let locs: [CGFloat] = [0.0, 0.35, 1.0]
                if let grad = CGGradient(colorSpace: srgbColorSpace, colorComponents: comps, locations: locs, count: 3) {
                    ctx.drawLinearGradient(
                        grad,
                        start: CGPoint(x: w, y: h * 0.5),
                        end: CGPoint(x: w - min(110, w * 0.12), y: h * 0.5),
                        options: []
                    )
                }
                ctx.setFillColor(red: nr, green: ng, blue: nb, alpha: 0.92 * breath)
                ctx.fill(CGRect(x: w - 1.5, y: 2, width: 1.5, height: h - 4))
            }

            // 2. Touch spotlight
            let touchInt = CGFloat(uniforms.params2.y)
            if touchInt > 0.001 && uniforms.params2.x >= 0 {
                let cx = CGFloat(uniforms.params2.x) * w
                let comps: [CGFloat] = [
                    0.26, 0.78, 1.0, 0.24 * touchInt,
                    0.26, 0.78, 1.0, 0.0
                ]
                let locs: [CGFloat] = [0.0, 1.0]
                if let grad = CGGradient(colorSpace: srgbColorSpace, colorComponents: comps, locations: locs, count: 2) {
                    ctx.saveGState()
                    ctx.translateBy(x: cx, y: h * 0.5)
                    ctx.scaleBy(x: 2.6, y: 1.0)
                    ctx.drawRadialGradient(grad, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 24, options: [])
                    ctx.restoreGState()
                }
            }

            // 3. 2px bottom neon progress bar
            let progressVal = CGFloat(uniforms.params2.z)
            if progressVal >= 0 {
                let pr = CGFloat(uniforms.progressColor.x)
                let pg = CGFloat(uniforms.progressColor.y)
                let pb = CGFloat(uniforms.progressColor.z)
                ctx.setFillColor(red: pr, green: pg, blue: pb, alpha: 0.10)
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: 1.0))
                let fillW = w * min(1, max(0, progressVal))
                ctx.setFillColor(red: pr, green: pg, blue: pb, alpha: 0.95)
                ctx.fill(CGRect(x: 0, y: 0, width: fillW, height: 1.5))
            }

        case .aurora:
            drawFallbackAurora(in: ctx, width: w, height: h, time: t, subMode: uniforms.params1.x)

        case .hudSlider:
            drawFallbackHUDSlider(in: ctx, width: w, height: h, time: t, uniforms: uniforms)
        }

        if let image = ctx.makeImage() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fallbackLayer.contents = image
            CATransaction.commit()
        }
    }

    private func drawFallbackAurora(in ctx: CGContext, width w: CGFloat, height h: CGFloat, time t: Double, subMode: Float) {
        let fade = CGFloat(auroraFade)
        guard fade > 0.001 else { return }

        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)

        if subMode < 0.5 {
            // Recording / Demo Aurora: Cyan / Magenta / Violet
            let breathe = 0.5 + 0.5 * sin(t * 3.0)
            let energy = Double(smoothEnergy)
            drawFallbackRibbon(in: ctx, w: w, h: h, t: t, color: BarRGBA(1.0, 0.18, 0.52), alpha: 0.95 * fade, freq: 3.6, speed: 5.2, phaseOff: 0.0, amp: CGFloat(3.4 + breathe * 1.4 + energy * Double(h) * 0.44), useBins: true)
            drawFallbackRibbon(in: ctx, w: w, h: h, t: t, color: BarRGBA(0.60, 0.28, 1.0), alpha: 0.88 * fade, freq: 4.8, speed: -4.1, phaseOff: 2.1, amp: CGFloat(2.7 + breathe * 1.1 + energy * Double(h) * 0.36), useBins: true)
            drawFallbackRibbon(in: ctx, w: w, h: h, t: t, color: BarRGBA(0.0, 0.90, 1.0), alpha: 0.84 * fade, freq: 6.2, speed: 6.4, phaseOff: 4.2, amp: CGFloat(2.2 + breathe * 0.9 + energy * Double(h) * 0.31), useBins: true)
        } else if subMode < 1.5 {
            // Transcribing: Warm Gold / Amber Sweep
            let pos = 0.5 + 0.43 * sin(t * 4.2)
            let cx = CGFloat(pos) * w
            let comps: [CGFloat] = [
                1.0, 0.92, 0.65, 0.95 * fade,
                0.96, 0.60, 0.05, 0.45 * fade,
                0.96, 0.44, 0.04, 0.0
            ]
            let locs: [CGFloat] = [0.0, 0.45, 1.0]
            if let grad = CGGradient(colorSpace: srgbColorSpace, colorComponents: comps, locations: locs, count: 3) {
                ctx.saveGState()
                ctx.translateBy(x: cx, y: h * 0.5)
                ctx.scaleBy(x: (w * 0.22) / 12.0, y: 1.0)
                ctx.drawRadialGradient(grad, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 12, options: [])
                ctx.restoreGState()
            }
            drawFallbackRibbon(in: ctx, w: w, h: h, t: t, color: BarRGBA(1.0, 0.76, 0.16), alpha: 0.90 * fade, freq: 4.8, speed: 8.6, phaseOff: 0.0, amp: h * 0.25, useBins: false)
            drawFallbackRibbon(in: ctx, w: w, h: h, t: t, color: BarRGBA(0.96, 0.44, 0.04), alpha: 0.78 * fade, freq: 3.2, speed: -6.8, phaseOff: 1.8, amp: h * 0.21, useBins: false)
        } else {
            // Processing: Emerald / Teal Pulse
            let pulse = 0.70 + 0.30 * sin(t * 3.8)
            drawFallbackRibbon(in: ctx, w: w, h: h, t: t, color: BarRGBA(0.13, 0.77, 0.37), alpha: 0.92 * fade, freq: 3.2, speed: 4.4, phaseOff: 0.0, amp: h * CGFloat(0.28 * pulse), useBins: false)
            drawFallbackRibbon(in: ctx, w: w, h: h, t: t, color: BarRGBA(0.08, 0.72, 0.66), alpha: 0.85 * fade, freq: 4.6, speed: -3.6, phaseOff: 2.2, amp: h * CGFloat(0.24 * pulse), useBins: false)
            drawFallbackRibbon(in: ctx, w: w, h: h, t: t, color: BarRGBA(0.24, 0.94, 0.74), alpha: 0.74 * fade, freq: 6.2, speed: 5.6, phaseOff: 4.0, amp: h * 0.18, useBins: false)
        }

        ctx.restoreGState()
    }

    private func drawFallbackRibbon(
        in ctx: CGContext,
        w: CGFloat,
        h: CGFloat,
        t: Double,
        color: BarRGBA,
        alpha: CGFloat,
        freq: Double,
        speed: Double,
        phaseOff: Double,
        amp: CGFloat,
        useBins: Bool
    ) {
        let steps = 110
        let path = CGMutablePath()
        let midY = h * 0.5
        for i in 0...steps {
            let u = Double(i) / Double(steps)
            let x = CGFloat(u) * w
            let env = pow(max(0.0, sin(.pi * u)), 1.55)
            var localMod = 1.0
            if useBins {
                let dist = abs(u - 0.5) * 2.0
                let idx = min(15, max(0, Int(dist * 15.0)))
                localMod = 0.55 + 1.15 * Double(smoothBins[idx])
            }
            let wave = sin(u * .pi * freq + t * speed + phaseOff) * 0.64
                + sin(u * .pi * (freq * 1.85) - t * (speed * 1.35) + phaseOff * 1.7) * 0.36
            let y = midY + CGFloat(wave * env * localMod) * amp
            if i == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }

        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        // Wide halo
        ctx.addPath(path)
        ctx.setStrokeColor(red: color.r, green: color.g, blue: color.b, alpha: alpha * 0.24)
        ctx.setLineWidth(9.5)
        ctx.strokePath()

        // Medium glow
        ctx.addPath(path)
        ctx.setStrokeColor(red: color.r, green: color.g, blue: color.b, alpha: alpha * 0.54)
        ctx.setLineWidth(4.4)
        ctx.strokePath()

        // Hot core
        ctx.addPath(path)
        ctx.setStrokeColor(
            red: min(1.0, color.r + 0.35),
            green: min(1.0, color.g + 0.35),
            blue: min(1.0, color.b + 0.35),
            alpha: alpha * 0.95
        )
        ctx.setLineWidth(1.5)
        ctx.strokePath()
    }

    private func drawFallbackHUDSlider(
        in ctx: CGContext,
        width w: CGFloat,
        height h: CGFloat,
        time t: Double,
        uniforms: BarShaderUniforms
    ) {
        let alpha = CGFloat(min(1, max(0, uniforms.params1.z)))
        guard alpha > 0.001 else { return }

        let subMode = uniforms.params1.x
        let level = CGFloat(min(1, max(0, uniforms.params1.y)))
        let muted = uniforms.params1.w > 0.5
        let col = BarRGBA(
            CGFloat(uniforms.hudAccent.x),
            CGFloat(uniforms.hudAccent.y),
            CGFloat(uniforms.hudAccent.z),
            1.0
        )

        if subMode >= 1.5 {
            // Toast subtle glow
            let comps: [CGFloat] = [col.r, col.g, col.b, 0.24 * alpha, col.r, col.g, col.b, 0.0]
            let locs: [CGFloat] = [0.0, 1.0]
            if let grad = CGGradient(colorSpace: srgbColorSpace, colorComponents: comps, locations: locs, count: 2) {
                ctx.saveGState()
                ctx.translateBy(x: w * 0.5, y: h * 0.5)
                ctx.scaleBy(x: (w * 0.38) / 15.0, y: 1.0)
                ctx.drawRadialGradient(grad, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 15, options: [])
                ctx.restoreGState()
            }
            ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: 0.72 * alpha)
            ctx.fill(CGRect(x: w * 0.14, y: 1.0, width: w * 0.72, height: 1.5))
            return
        }

        let pulse: CGFloat = muted ? CGFloat(0.55 + 0.45 * sin(t * 6.5)) : 1.0
        let margin = w * 0.025
        let trackW = w - margin * 2.0
        let fillX = margin + trackW * level

        // Track hairline
        ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: 0.14 * alpha * pulse)
        ctx.fill(CGRect(x: margin, y: 1.5, width: trackW, height: 1.5))

        // Filled neon rail
        ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: 0.92 * alpha * pulse)
        ctx.fill(CGRect(x: margin, y: 1.5, width: max(0, fillX - margin), height: 2.0))

        // Luminous bloom centered at fillX
        let comps: [CGFloat] = [col.r, col.g, col.b, 0.55 * alpha * pulse, col.r, col.g, col.b, 0.0]
        let locs: [CGFloat] = [0.0, 1.0]
        if let grad = CGGradient(colorSpace: srgbColorSpace, colorComponents: comps, locations: locs, count: 2) {
            ctx.saveGState()
            ctx.translateBy(x: fillX, y: h * 0.5)
            ctx.scaleBy(x: 2.8, y: 1.0)
            ctx.drawRadialGradient(grad, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 22, options: [])
            ctx.restoreGState()
        }

        // Crisp vertical beacon at fillX
        ctx.setFillColor(red: min(1, col.r + 0.4), green: min(1, col.g + 0.4), blue: min(1, col.b + 0.4), alpha: 0.95 * alpha * pulse)
        ctx.fill(CGRect(x: fillX - 1.0, y: 3.0, width: 2.0, height: h - 6.0))
    }

    // MARK: - Layout Computation & Hit-Testing Cache

    private func computeZones(for bounds: CGRect) -> BaseZoneLayout {
        let w = bounds.width
        let h = bounds.height
        let scale = w / 1004.0

        let leftEnd = (abs(w - 1004.0) < 1.5) ? 320.0 : round(320.0 * scale)
        let centerStart = (abs(w - 1004.0) < 1.5) ? 330.0 : round(330.0 * scale)
        let centerEnd = (abs(w - 1004.0) < 1.5) ? 710.0 : round(710.0 * scale)
        let rightStart = (abs(w - 1004.0) < 1.5) ? 720.0 : round(720.0 * scale)

        return BaseZoneLayout(
            leftZone: CGRect(x: 0, y: 0, width: leftEnd, height: h),
            centerZone: CGRect(x: centerStart, y: 0, width: max(0, centerEnd - centerStart), height: h),
            rightZone: CGRect(x: rightStart, y: 0, width: max(0, w - rightStart), height: h),
            modifierTagWidth: min(82.0, max(64.0, round(78.0 * scale)))
        )
    }

    private func computeAppRects(in leftZone: CGRect, count: Int) -> [CGRect] {
        guard count > 0 else { return [] }
        let startX: CGFloat = leftZone.minX + 6.0
        let usableW = max(1.0, leftZone.width - 12.0)
        let slotW = min(74.0, usableW / CGFloat(count))
        return (0..<count).map { idx in
            CGRect(
                x: startX + CGFloat(idx) * slotW,
                y: 0,
                width: slotW,
                height: leftZone.height
            )
        }
    }

    private func computeModifierSlotRects(in bounds: CGRect, tagWidth: CGFloat, count: Int) -> [CGRect] {
        guard count > 0 else { return [] }
        let startX = tagWidth + 4.0
        let usableW = max(1.0, bounds.width - startX - 6.0)
        let slotW = usableW / CGFloat(count)
        return (0..<count).map { idx in
            CGRect(
                x: startX + CGFloat(idx) * slotW,
                y: 0,
                width: slotW,
                height: bounds.height
            )
        }
    }

    private func slotsForLayer(_ layer: BarLayer, state: BarRenderState) -> [BarActionSlot] {
        switch layer {
        case .fn: return state.fnSlots
        case .cmd: return state.cmdSlots
        case .opt: return state.optSlots
        case .base: return []
        }
    }

    private func syncHitZonesIfNeeded(for state: BarRenderState) {
        let notifEval = evaluateNotification(state.notification)
        let sig = HitLayoutSignature(
            widthPt: Int(round(currentBounds.width)),
            heightPt: Int(round(currentBounds.height)),
            hudBlocking: isHUDActive(state),
            auroraBlocking: isAuroraActive(state),
            activeLayer: state.activeLayer,
            apps: Array(state.apps.prefix(5)),
            notificationApp: notifEval.visible ? state.notification?.app : nil,
            hasMedia: !state.media.title.isEmpty,
            fnSlotIDs: state.fnSlots.map(\.id),
            cmdSlotIDs: state.cmdSlots.map(\.id),
            optSlotIDs: state.optSlots.map(\.id)
        )
        guard sig != lastHitLayoutSignature else { return }
        lastHitLayoutSignature = sig

        var zones: [StoredHitZone] = []
        guard !sig.hudBlocking, !sig.auroraBlocking else {
            cachedHitZones = []
            return
        }

        let layout = computeZones(for: currentBounds)

        if state.activeLayer != .base {
            let slots = slotsForLayer(state.activeLayer, state: state)
            let rects = computeModifierSlotRects(
                in: currentBounds,
                tagWidth: layout.modifierTagWidth,
                count: slots.count
            )
            for (slot, rect) in zip(slots, rects) {
                zones.append(StoredHitZone(rect: rect, target: .actionSlot(id: slot.id)))
            }
            cachedHitZones = zones
            return
        }

        // Base layer — Left zone: Quick-Switch Apps (up to 5)
        let visibleApps = Array(state.apps.prefix(5))
        let appRects = computeAppRects(in: layout.leftZone, count: visibleApps.count)
        for (app, rect) in zip(visibleApps, appRects) {
            zones.append(StoredHitZone(rect: rect, target: .app(bundleId: app.bundleId)))
        }

        // Base layer — Center zone: Notification OR Media
        if notifEval.visible, let notif = state.notification {
            zones.append(StoredHitZone(rect: layout.centerZone, target: .notification(app: notif.app)))
        } else if !state.media.title.isEmpty {
            let playW: CGFloat = 36.0
            let playRect = CGRect(
                x: layout.centerZone.minX,
                y: 0,
                width: min(playW, layout.centerZone.width),
                height: layout.centerZone.height
            )
            zones.append(StoredHitZone(rect: playRect, target: .mediaPlayPause))

            let scrubStartX = playRect.maxX
            let scrubW = max(0, layout.centerZone.maxX - scrubStartX)
            if scrubW > 8 {
                let scrubRect = CGRect(x: scrubStartX, y: 0, width: scrubW, height: layout.centerZone.height)
                zones.append(StoredHitZone(
                    mediaScrubRect: scrubRect,
                    barMinX: scrubRect.minX + 4.0,
                    barMaxX: scrubRect.maxX - 4.0
                ))
            }
        }

        cachedHitZones = zones
    }

    // MARK: - Dirty Key Generation & OLED Anti-Burn-In Drift

    private func computeAntiBurnInDriftHalfPx() -> Int {
        // Subtle ±1.5 pt horizontal micro-drift over 120 seconds, quantized to 0.5pt (1 physical @2x pixel)
        // so static HUD glyphs remain razor-sharp while preventing OLED burn-in.
        let phase = CACurrentMediaTime() * (2.0 * .pi / 120.0)
        let driftPt = sin(phase) * 1.5
        return Int(round(driftPt * 2.0))
    }

    private func makeTextOverlayKey(
        state: BarRenderState,
        auroraActive: Bool,
        notifVisible: Bool
    ) -> TextOverlayKey {
        let pxW = max(1, Int(round(currentBounds.width * backingScale)))
        let pxH = max(1, Int(round(currentBounds.height * backingScale)))

        if auroraActive {
            // Zero drift & zero frame-varying fields -> 0 CG redraws during 60 FPS Aurora!
            return TextOverlayKey(
                widthPx: pxW,
                heightPx: pxH,
                driftHalfPx: 0,
                content: .aurora(mode: state.handy.mode, demo: state.demoAuroraActive)
            )
        }

        let driftHalfPx = computeAntiBurnInDriftHalfPx()

        if state.activeLayer != .base {
            return TextOverlayKey(
                widthPx: pxW,
                heightPx: pxH,
                driftHalfPx: driftHalfPx,
                content: .modifier(layer: state.activeLayer, slots: slotsForLayer(state.activeLayer, state: state))
            )
        }

        let notifKey: NotificationRenderKey?
        if notifVisible, let n = state.notification {
            notifKey = NotificationRenderKey(
                app: n.app,
                title: n.title,
                unread: n.unread,
                accentHex: n.accentHex
            )
        } else {
            notifKey = nil
        }

        let mediaKey: MediaRenderKey?
        if notifKey == nil && !state.media.title.isEmpty {
            let clampedProg = min(1.0, max(0.0, state.media.progress))
            mediaKey = MediaRenderKey(
                title: state.media.title,
                artist: state.media.artist,
                isPlaying: state.media.isPlaying,
                quantizedProgress: Int(round(clampedProg * 340.0))
            )
        } else {
            mediaKey = nil
        }

        let progressKey: ProgressRenderKey?
        if notifKey == nil && mediaKey == nil, let p = state.progress, !p.label.isEmpty {
            let pct = Int(round(min(1.0, max(0.0, p.value)) * 100.0))
            progressKey = ProgressRenderKey(label: p.label, quantizedPct: pct, accentHex: p.accentHex)
        } else {
            progressKey = nil
        }

        return TextOverlayKey(
            widthPx: pxW,
            heightPx: pxH,
            driftHalfPx: driftHalfPx,
            content: .base(
                apps: Array(state.apps.prefix(5)),
                notification: notifKey,
                media: mediaKey,
                progress: progressKey,
                hardware: state.hardware
            )
        )
    }

    // MARK: - Crisp Retina Text Layer Drawing

    private func makeBitmapContext(widthPx: Int, heightPx: Int) -> CGContext? {
        guard widthPx > 0, heightPx > 0 else { return nil }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: widthPx,
            height: heightPx,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: srgbColorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setShouldSubpixelPositionFonts(true)
        return ctx
    }

    private func withAppKitContext(_ ctx: CGContext, _ body: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        body()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func redrawTextOverlay(
        state: BarRenderState,
        auroraActive: Bool,
        notifVisible: Bool,
        driftX: CGFloat
    ) {
        let pxW = max(1, Int(round(currentBounds.width * backingScale)))
        let pxH = max(1, Int(round(currentBounds.height * backingScale)))
        guard let ctx = makeBitmapContext(widthPx: pxW, heightPx: pxH) else { return }

        ctx.scaleBy(x: backingScale, y: backingScale)
        ctx.clear(CGRect(origin: .zero, size: currentBounds.size))

        withAppKitContext(ctx) {
            if auroraActive {
                drawAuroraLabel(in: ctx, state: state)
            } else if state.activeLayer != .base {
                drawModifierLayer(in: ctx, state: state, driftX: driftX)
            } else {
                drawBaseLayer(in: ctx, state: state, notifVisible: notifVisible, driftX: driftX)
            }
        }

        if let cgImage = ctx.makeImage() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            textLayer.contents = cgImage
            CATransaction.commit()
        }
    }

    // MARK: - Aurora Translucent Edge Label

    private func drawAuroraLabel(in ctx: CGContext, state: BarRenderState) {
        let label: String
        let dotColor: BarRGBA
        switch state.handy.mode {
        case .recording:
            label = "REC"
            dotColor = .coral
        case .transcribing:
            label = "TRANSCRIBING"
            dotColor = .amber
        case .processing:
            label = "PROCESSING"
            dotColor = .green
        case .hidden:
            label = "AURORA DEMO"
            dotColor = .cyan
        }

        let midY = currentBounds.height * 0.5
        let dotX: CGFloat = 15.0
        let dotR: CGFloat = 3.0

        // Soft glowing indicator dot
        ctx.setFillColor(red: dotColor.r, green: dotColor.g, blue: dotColor.b, alpha: 0.30)
        ctx.fillEllipse(in: CGRect(x: dotX - dotR * 2.2, y: midY - dotR * 2.2, width: dotR * 4.4, height: dotR * 4.4))
        ctx.setFillColor(red: dotColor.r, green: dotColor.g, blue: dotColor.b, alpha: 0.92)
        ctx.fillEllipse(in: CGRect(x: dotX - dotR, y: midY - dotR, width: dotR * 2.0, height: dotR * 2.0))

        let shadow = makeLegibilityShadow(blur: 4.0, alpha: 0.85)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: auroraLabelFont,
            .foregroundColor: BarRGBA.crispWhite.withAlpha(0.84).nsColor,
            .kern: 1.2 as NSNumber,
            .shadow: shadow
        ]
        let attr = NSAttributedString(string: label, attributes: attrs)
        drawSingleLine(attr, in: CGRect(x: dotX + 9.0, y: 0, width: 150.0, height: currentBounds.height), alignment: .left)
    }

    // MARK: - Base Layer (Left: Quick Apps | Center: Notif/Media | Right: Hardware Pulse)

    private func drawBaseLayer(
        in ctx: CGContext,
        state: BarRenderState,
        notifVisible: Bool,
        driftX: CGFloat
    ) {
        let zones = computeZones(for: currentBounds)

        // 1. Left Zone (0..320 pt): Quick-Switch App Strip
        drawQuickApps(in: ctx, apps: Array(state.apps.prefix(5)), zone: zones.leftZone, driftX: driftX)

        // 2. Center Zone (330..710 pt): Notification OR Media OR Progress label OR pure #000000
        if notifVisible, let notif = state.notification {
            drawNotificationIndicator(in: ctx, notification: notif, zone: zones.centerZone, driftX: driftX)
        } else if !state.media.title.isEmpty {
            drawMediaWidget(in: ctx, media: state.media, zone: zones.centerZone, driftX: driftX)
        } else if let progress = state.progress, !progress.label.isEmpty {
            drawProgressLabel(in: ctx, progress: progress, zone: zones.centerZone, driftX: driftX)
        }

        // 3. Right Zone (720..1004 pt): Live Hardware Pulse (monospaced tabular digits)
        drawHardwarePulse(in: ctx, hardware: state.hardware, zone: zones.rightZone, driftX: driftX)
    }

    private func drawQuickApps(in ctx: CGContext, apps: [QuickAppItem], zone: CGRect, driftX: CGFloat) {
        guard !apps.isEmpty else { return }
        let rects = computeAppRects(in: zone, count: apps.count)

        for (app, rect) in zip(apps, rects) {
            let font = app.isActive ? appActiveFont : appInactiveFont
            let textColor = app.isActive ? BarRGBA.white : BarRGBA.dimmed

            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: textColor.nsColor,
                .paragraphStyle: makeTruncatingParagraphStyle(alignment: .center)
            ]
            if app.isActive {
                let glow = NSShadow()
                glow.shadowColor = BarRGBA.cyan.withAlpha(0.55).nsColor
                glow.shadowBlurRadius = 5.0
                glow.shadowOffset = .zero
                attrs[.shadow] = glow
            }

            let attr = NSAttributedString(string: app.name, attributes: attrs)
            let measuredW = min(rect.width - 10.0, ceil(attr.size().width))
            let textRect = CGRect(
                x: rect.minX + 4.0 + driftX,
                y: app.isActive ? 1.0 : 0.0,
                width: max(8.0, rect.width - 8.0),
                height: rect.height
            )
            drawSingleLine(attr, in: textRect, alignment: .center)

            // Active app: razor-thin 1.5px luminous cyan underline (ZERO gray pills!)
            if app.isActive {
                let lineW = max(18.0, min(rect.width - 12.0, measuredW + 10.0))
                let lineX = snapHalfPt(rect.midX - lineW * 0.5 + driftX)
                let lineY: CGFloat = 3.0

                // Subtle neon bloom underneath the 1.5pt indicator
                ctx.saveGState()
                ctx.setShadow(
                    offset: .zero,
                    blur: 4.0,
                    color: BarRGBA.cyan.withAlpha(0.75).nsColor.cgColor
                )
                ctx.setFillColor(red: BarRGBA.cyan.r, green: BarRGBA.cyan.g, blue: BarRGBA.cyan.b, alpha: 0.98)
                let underlinePath = CGPath(
                    roundedRect: CGRect(x: lineX, y: lineY, width: lineW, height: 1.5),
                    cornerWidth: 0.75,
                    cornerHeight: 0.75,
                    transform: nil
                )
                ctx.addPath(underlinePath)
                ctx.fillPath()
                ctx.restoreGState()
            }

            // Unread badge indicator dot
            if app.unreadBadge > 0 {
                let dotR: CGFloat = 2.0
                let dotX = min(rect.maxX - 5.0, rect.midX + measuredW * 0.5 + 5.0) + driftX
                let dotY = rect.height * 0.5 + 4.5
                ctx.setFillColor(red: BarRGBA.cyan.r, green: BarRGBA.cyan.g, blue: BarRGBA.cyan.b, alpha: 0.32)
                ctx.fillEllipse(in: CGRect(x: dotX - dotR * 2.0, y: dotY - dotR * 2.0, width: dotR * 4.0, height: dotR * 4.0))
                ctx.setFillColor(red: BarRGBA.cyan.r, green: BarRGBA.cyan.g, blue: BarRGBA.cyan.b, alpha: 1.0)
                ctx.fillEllipse(in: CGRect(x: dotX - dotR, y: dotY - dotR, width: dotR * 2.0, height: dotR * 2.0))
            }
        }
    }

    private func drawNotificationIndicator(
        in ctx: CGContext,
        notification: BarNotification,
        zone: CGRect,
        driftX: CGFloat
    ) {
        let accent = BarRGBA.parseHex(notification.accentHex, fallback: .cyan)
        let displayTitle: String
        let trimmedTitle = notification.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            if notification.unread > 0 && !trimmedTitle.contains("\(notification.unread)") && trimmedTitle.count < 28 {
                displayTitle = "\(trimmedTitle) · \(notification.unread)"
            } else {
                displayTitle = trimmedTitle
            }
        } else {
            let lowered = notification.app.lowercased()
            let appTag: String
            if lowered == "telegram" {
                appTag = "TG"
            } else if notification.app.isEmpty {
                appTag = "NOTIFY"
            } else {
                appTag = notification.app.uppercased()
            }
            displayTitle = notification.unread > 0 ? "\(appTag) · \(notification.unread)" : appTag
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: notifFont,
            .foregroundColor: BarRGBA.crispWhite.nsColor,
            .paragraphStyle: makeTruncatingParagraphStyle(alignment: .left)
        ]
        let attr = NSAttributedString(string: displayTitle, attributes: attrs)
        let maxTextW = max(40.0, zone.width - 42.0)
        let textW = min(maxTextW, ceil(attr.size().width))

        // Ultra-sleek translucent neon-hairline capsule (NOT an opaque Apple gray pill!)
        let contentW = 14.0 + textW
        let pillW = min(zone.width - 8.0, contentW + 22.0)
        let pillH: CGFloat = 21.0
        let pillX = snapHalfPt(zone.midX - pillW * 0.5 + driftX)
        let pillY = snapHalfPt((zone.height - pillH) * 0.5)
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillH * 0.5, cornerHeight: pillH * 0.5, transform: nil)

        // Whisper-dark accent wash (8% opacity over pure black) + razor-thin luminous hairline border
        ctx.saveGState()
        ctx.addPath(pillPath)
        ctx.setFillColor(red: accent.r, green: accent.g, blue: accent.b, alpha: 0.09)
        ctx.fillPath()

        ctx.addPath(pillPath)
        ctx.setStrokeColor(red: accent.r, green: accent.g, blue: accent.b, alpha: 0.42)
        ctx.setLineWidth(0.75)
        ctx.strokePath()
        ctx.restoreGState()

        // Glowing accent dot
        let dotR: CGFloat = 2.75
        let dotX = pillRect.minX + 12.5
        let dotY = pillRect.midY
        ctx.setFillColor(red: accent.r, green: accent.g, blue: accent.b, alpha: 0.30)
        ctx.fillEllipse(in: CGRect(x: dotX - dotR * 2.1, y: dotY - dotR * 2.1, width: dotR * 4.2, height: dotR * 4.2))
        ctx.setFillColor(red: accent.r, green: accent.g, blue: accent.b, alpha: 1.0)
        ctx.fillEllipse(in: CGRect(x: dotX - dotR, y: dotY - dotR, width: dotR * 2.0, height: dotR * 2.0))

        // Notification text
        let textRect = CGRect(x: dotX + 8.5, y: 0, width: max(20.0, pillRect.maxX - (dotX + 18.0)), height: zone.height)
        drawSingleLine(attr, in: textRect, alignment: .left)
    }

    private func drawMediaWidget(in ctx: CGContext, media: MediaSnapshot, zone: CGRect, driftX: CGFloat) {
        let playW: CGFloat = 36.0
        let playCenterX = zone.minX + playW * 0.5 + driftX
        let midY = zone.height * 0.5

        // 1. Crisp vector Play / Pause glyph
        ctx.saveGState()
        if media.isPlaying {
            ctx.setShadow(offset: .zero, blur: 4.0, color: BarRGBA.cyan.withAlpha(0.45).nsColor.cgColor)
            ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)
            let barW: CGFloat = 2.5
            let barH: CGFloat = 10.0
            let gap: CGFloat = 3.0
            let leftBar = CGRect(x: snapHalfPt(playCenterX - gap * 0.5 - barW), y: snapHalfPt(midY - barH * 0.5), width: barW, height: barH)
            let rightBar = CGRect(x: snapHalfPt(playCenterX + gap * 0.5), y: snapHalfPt(midY - barH * 0.5), width: barW, height: barH)
            ctx.addPath(CGPath(roundedRect: leftBar, cornerWidth: 1.0, cornerHeight: 1.0, transform: nil))
            ctx.addPath(CGPath(roundedRect: rightBar, cornerWidth: 1.0, cornerHeight: 1.0, transform: nil))
            ctx.fillPath()
        } else {
            ctx.setFillColor(red: BarRGBA.secondary.r, green: BarRGBA.secondary.g, blue: BarRGBA.secondary.b, alpha: 0.90)
            let tri = CGMutablePath()
            let halfH: CGFloat = 5.2
            let leftX = playCenterX - 3.5
            let rightX = playCenterX + 5.0
            tri.move(to: CGPoint(x: leftX, y: midY - halfH))
            tri.addLine(to: CGPoint(x: leftX, y: midY + halfH))
            tri.addLine(to: CGPoint(x: rightX, y: midY))
            tri.closeSubpath()
            ctx.addPath(tri)
            ctx.fillPath()
        }
        ctx.restoreGState()

        // 2. Artist — Title line (top portion of the 30pt strip)
        let scrubMinX = zone.minX + playW + 4.0 + driftX
        let scrubMaxX = zone.maxX - 4.0 + driftX
        let scrubW = max(20.0, scrubMaxX - scrubMinX)

        let combined = NSMutableAttributedString()
        let pStyle = makeTruncatingParagraphStyle(alignment: .left)
        if !media.artist.isEmpty {
            combined.append(NSAttributedString(string: media.artist, attributes: [
                .font: mediaArtistFont,
                .foregroundColor: BarRGBA.mutedText.nsColor,
                .paragraphStyle: pStyle
            ]))
            combined.append(NSAttributedString(string: " — ", attributes: [
                .font: mediaArtistFont,
                .foregroundColor: BarRGBA.separator.nsColor,
                .paragraphStyle: pStyle
            ]))
        }
        combined.append(NSAttributedString(string: media.title, attributes: [
            .font: mediaTitleFont,
            .foregroundColor: BarRGBA.crispWhite.nsColor,
            .paragraphStyle: pStyle
        ]))

        let textLineH = ceil(combined.size().height)
        let textY = snapHalfPt(11.5 + max(0, (16.0 - textLineH) * 0.5))
        combined.draw(
            with: CGRect(x: scrubMinX, y: textY, width: scrubW, height: textLineH),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        )

        // 3. Razor-thin luminous scrubber bar underneath
        let barY: CGFloat = 5.0
        let barH: CGFloat = 2.0
        let progress = CGFloat(min(1.0, max(0.0, media.progress)))

        // Track
        ctx.setFillColor(red: BarRGBA.trackDark.r, green: BarRGBA.trackDark.g, blue: BarRGBA.trackDark.b, alpha: 0.95)
        ctx.addPath(CGPath(roundedRect: CGRect(x: scrubMinX, y: barY, width: scrubW, height: barH), cornerWidth: 1.0, cornerHeight: 1.0, transform: nil))
        ctx.fillPath()

        // Filled progress + glowing playhead dot
        let accent = media.isPlaying ? BarRGBA.cyan : BarRGBA.mutedText
        let fillW = scrubW * progress
        if fillW > 0.5 {
            ctx.saveGState()
            if media.isPlaying {
                ctx.setShadow(offset: .zero, blur: 4.0, color: accent.withAlpha(0.70).nsColor.cgColor)
            }
            ctx.setFillColor(red: accent.r, green: accent.g, blue: accent.b, alpha: 0.98)
            ctx.addPath(CGPath(roundedRect: CGRect(x: scrubMinX, y: barY, width: fillW, height: barH), cornerWidth: 1.0, cornerHeight: 1.0, transform: nil))
            ctx.fillPath()
            ctx.restoreGState()
        }

        let headX = scrubMinX + fillW
        let headY = barY + barH * 0.5
        let headR: CGFloat = 2.25
        ctx.setFillColor(red: accent.r, green: accent.g, blue: accent.b, alpha: 0.35)
        ctx.fillEllipse(in: CGRect(x: headX - headR * 1.9, y: headY - headR * 1.9, width: headR * 3.8, height: headR * 3.8))
        ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)
        ctx.fillEllipse(in: CGRect(x: headX - headR, y: headY - headR, width: headR * 2.0, height: headR * 2.0))
    }

    private func drawProgressLabel(in ctx: CGContext, progress: BarProgress, zone: CGRect, driftX: CGFloat) {
        let accent = BarRGBA.parseHex(progress.accentHex, fallback: .cyan)
        let pct = Int(round(min(1.0, max(0.0, progress.value)) * 100.0))

        let combined = NSMutableAttributedString()
        combined.append(NSAttributedString(string: progress.label, attributes: [
            .font: progressLabelFont,
            .foregroundColor: BarRGBA.mutedText.nsColor
        ]))
        combined.append(NSAttributedString(string: " · ", attributes: [
            .font: progressLabelFont,
            .foregroundColor: BarRGBA.separator.nsColor
        ]))
        combined.append(NSAttributedString(string: "\(pct)%", attributes: [
            .font: hwFont,
            .foregroundColor: accent.nsColor
        ]))

        let textW = min(zone.width - 24.0, ceil(combined.size().width))
        let startX = snapHalfPt(zone.midX - textW * 0.5 + driftX)
        let dotR: CGFloat = 2.0
        let dotX = startX - 8.0
        let dotY = zone.height * 0.5
        ctx.setFillColor(red: accent.r, green: accent.g, blue: accent.b, alpha: 0.95)
        ctx.fillEllipse(in: CGRect(x: dotX - dotR, y: dotY - dotR, width: dotR * 2.0, height: dotR * 2.0))

        drawSingleLine(combined, in: CGRect(x: startX, y: 0, width: textW + 2.0, height: zone.height), alignment: .left)
    }

    private func drawHardwarePulse(in ctx: CGContext, hardware: HardwareSnapshot, zone: CGRect, driftX: CGFloat) {
        let str = NSMutableAttributedString()
        var dgpuRange: NSRange?

        func appendSepIfNeeded() {
            if str.length > 0 {
                str.append(NSAttributedString(string: " · ", attributes: [
                    .font: hwFont,
                    .foregroundColor: BarRGBA.separator.nsColor
                ]))
            }
        }

        // 1. CPU Temperature: white (<70°C), amber (70–84°C), red (>=85°C)
        if hardware.cpuTempC > 0.5 {
            appendSepIfNeeded()
            let tempInt = Int(round(hardware.cpuTempC))
            let tempColor: BarRGBA
            if tempInt >= 85 {
                tempColor = .red
            } else if tempInt >= 70 {
                tempColor = .amber
            } else {
                tempColor = .crispWhite
            }
            str.append(NSAttributedString(string: "\(tempInt)°C", attributes: [
                .font: hwFont,
                .foregroundColor: tempColor.nsColor
            ]))
        }

        // 2. Battery / System Power Watts
        if abs(hardware.batteryWatts) > 0.05 {
            appendSepIfNeeded()
            let wattsText = String(format: "%.1fW", abs(hardware.batteryWatts))
            let wattsColor: BarRGBA = hardware.isCharging ? .green : .secondary
            str.append(NSAttributedString(string: wattsText, attributes: [
                .font: hwFont,
                .foregroundColor: wattsColor.nsColor
            ]))
        }

        // 3. GPU Badge (dGPU highlighted in amber + luminous underline!)
        if hardware.cpuTempC > 0.5 || hardware.batteryPct > 0 || !hardware.timeString.isEmpty || hardware.dgpuActive {
            appendSepIfNeeded()
            let gpuLabel = hardware.dgpuActive ? "dGPU" : "iGPU"
            let gpuColor: BarRGBA = hardware.dgpuActive ? .amber : .dimmed
            let startIdx = str.length
            str.append(NSAttributedString(string: gpuLabel, attributes: [
                .font: hwBadgeFont,
                .foregroundColor: gpuColor.nsColor
            ]))
            if hardware.dgpuActive {
                dgpuRange = NSRange(location: startIdx, length: gpuLabel.count)
            }
        }

        // 4. Battery Percentage (green if charging, red <= 10%, amber <= 20%)
        if hardware.batteryPct > 0 || hardware.isCharging {
            appendSepIfNeeded()
            let pctColor: BarRGBA
            if hardware.isCharging {
                pctColor = .green
            } else if hardware.batteryPct <= 10 {
                pctColor = .red
            } else if hardware.batteryPct <= 20 {
                pctColor = .amber
            } else {
                pctColor = .secondary
            }
            str.append(NSAttributedString(string: "\(hardware.batteryPct)%", attributes: [
                .font: hwFont,
                .foregroundColor: pctColor.nsColor
            ]))
        }

        // 5. Clock
        if !hardware.timeString.isEmpty {
            appendSepIfNeeded()
            str.append(NSAttributedString(string: hardware.timeString, attributes: [
                .font: hwClockFont,
                .foregroundColor: BarRGBA.white.nsColor
            ]))
        }

        guard str.length > 0 else { return }

        let totalW = min(zone.width - 10.0, ceil(str.size().width))
        let rightEdge = zone.maxX - 8.0 + driftX
        let originX = snapHalfPt(max(zone.minX + 2.0, rightEdge - totalW))
        let drawRect = CGRect(x: originX, y: 0, width: totalW + 2.0, height: zone.height)
        drawSingleLine(str, in: drawRect, alignment: .left)

        // Subtle razor-thin amber alert underline beneath "dGPU" badge when discrete Radeon GPU is awake
        if let range = dgpuRange {
            let prefix = str.attributedSubstring(from: NSRange(location: 0, length: range.location))
            let badge = str.attributedSubstring(from: range)
            let badgeX = snapHalfPt(originX + prefix.size().width)
            let badgeW = ceil(badge.size().width)
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 3.5, color: BarRGBA.amber.withAlpha(0.75).nsColor.cgColor)
            ctx.setFillColor(red: BarRGBA.amber.r, green: BarRGBA.amber.g, blue: BarRGBA.amber.b, alpha: 0.95)
            ctx.fill(CGRect(x: badgeX, y: 4.5, width: badgeW, height: 1.5))
            ctx.restoreGState()
        }
    }

    // MARK: - Modifier Layers (.fn / .cmd / .opt)

    private func drawModifierLayer(in ctx: CGContext, state: BarRenderState, driftX: CGFloat) {
        let zones = computeZones(for: currentBounds)
        let tagW = zones.modifierTagWidth
        let h = currentBounds.height

        let tagLabel: String
        let tagAccent: BarRGBA
        let emptyPlaceholder: String
        switch state.activeLayer {
        case .fn:
            tagLabel = "FN"
            tagAccent = .cyan
            emptyPlaceholder = "No FN actions"
        case .cmd:
            tagLabel = "⌘ CLIP"
            tagAccent = .violet
            emptyPlaceholder = "Clipboard empty"
        case .opt:
            tagLabel = "⌥ APP"
            tagAccent = .amber
            emptyPlaceholder = "No app actions"
        case .base:
            return
        }

        // Far-left luminous vertical accent bar (2pt x 14pt)
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 4.0, color: tagAccent.withAlpha(0.75).nsColor.cgColor)
        ctx.setFillColor(red: tagAccent.r, green: tagAccent.g, blue: tagAccent.b, alpha: 0.98)
        ctx.addPath(CGPath(roundedRect: CGRect(x: 4.0, y: (h - 14.0) * 0.5, width: 2.0, height: 14.0), cornerWidth: 1.0, cornerHeight: 1.0, transform: nil))
        ctx.fillPath()
        ctx.restoreGState()

        // Left layer tag label
        let tagAttr = NSAttributedString(string: tagLabel, attributes: [
            .font: modifierTagFont,
            .foregroundColor: tagAccent.nsColor,
            .kern: 0.6 as NSNumber
        ])
        drawSingleLine(tagAttr, in: CGRect(x: 11.0 + driftX * 0.5, y: 0, width: tagW - 14.0, height: h), alignment: .left)

        // 1px (#1F2937) vertical hairline separating tag from slots
        drawHairlineDivider(in: ctx, x: tagW, height: h)

        let slots = slotsForLayer(state.activeLayer, state: state)
        guard !slots.isEmpty else {
            let emptyAttr = NSAttributedString(string: emptyPlaceholder, attributes: [
                .font: slotFont,
                .foregroundColor: BarRGBA.dimmed.nsColor
            ])
            drawSingleLine(emptyAttr, in: CGRect(x: tagW + 12.0, y: 0, width: currentBounds.width - tagW - 24.0, height: h), alignment: .center)
            return
        }

        let slotRects = computeModifierSlotRects(in: currentBounds, tagWidth: tagW, count: slots.count)
        for (index, pair) in zip(slots, slotRects).enumerated() {
            let (slot, rect) = pair
            let slotAccent = BarRGBA.parseHex(slot.accentHex, fallback: .crispWhite)

            // Ultra-thin 1px #1F2937 hairline between slots (NO gray boxes!)
            if index > 0 {
                drawHairlineDivider(in: ctx, x: rect.minX, height: h)
            }

            let textColor = slot.isActive ? BarRGBA.white : slotAccent
            var attrs: [NSAttributedString.Key: Any] = [
                .font: slot.isActive ? slotActiveFont : slotFont,
                .foregroundColor: textColor.nsColor,
                .paragraphStyle: makeTruncatingParagraphStyle(alignment: .center)
            ]
            if slot.isActive {
                let glow = NSShadow()
                glow.shadowColor = slotAccent.withAlpha(0.60).nsColor
                glow.shadowBlurRadius = 5.0
                glow.shadowOffset = .zero
                attrs[.shadow] = glow
            }

            let attr = NSAttributedString(string: slot.label, attributes: attrs)
            let pad: CGFloat = 8.0
            let textRect = CGRect(
                x: rect.minX + pad + driftX * 0.5,
                y: slot.isActive ? 1.0 : 0.0,
                width: max(8.0, rect.width - pad * 2.0),
                height: h
            )
            drawSingleLine(attr, in: textRect, alignment: .center)

            // Active toggle slot: razor-thin luminous bottom neon underline
            if slot.isActive {
                let measuredW = min(rect.width - 16.0, ceil(attr.size().width))
                let lineW = max(20.0, min(rect.width - 16.0, measuredW + 12.0))
                let lineX = snapHalfPt(rect.midX - lineW * 0.5 + driftX * 0.5)
                ctx.saveGState()
                ctx.setShadow(offset: .zero, blur: 4.5, color: slotAccent.withAlpha(0.80).nsColor.cgColor)
                ctx.setFillColor(red: slotAccent.r, green: slotAccent.g, blue: slotAccent.b, alpha: 0.98)
                ctx.addPath(CGPath(roundedRect: CGRect(x: lineX, y: 3.0, width: lineW, height: 1.5), cornerWidth: 0.75, cornerHeight: 0.75, transform: nil))
                ctx.fillPath()
                ctx.restoreGState()
            }
        }
    }

    private func drawHairlineDivider(in ctx: CGContext, x: CGFloat, height h: CGFloat) {
        let snappedX = snapHalfPt(x)
        ctx.setFillColor(red: BarRGBA.hairline.r, green: BarRGBA.hairline.g, blue: BarRGBA.hairline.b, alpha: 0.95)
        ctx.fill(CGRect(x: snappedX, y: (h - 14.0) * 0.5, width: 0.5, height: 14.0))
    }

    // MARK: - HUD Centered Text Layer (Zero Redraws During Alpha Fade)

    private func redrawHUDTextOverlay(hud: HUDFeedback) {
        let pxW = max(1, Int(round(currentBounds.width * backingScale)))
        let pxH = max(1, Int(round(currentBounds.height * backingScale)))
        guard let ctx = makeBitmapContext(widthPx: pxW, heightPx: pxH) else { return }

        ctx.scaleBy(x: backingScale, y: backingScale)
        ctx.clear(CGRect(origin: .zero, size: currentBounds.size))

        let shadow = makeLegibilityShadow(blur: 6.0, alpha: 0.95)
        let str = NSMutableAttributedString()
        var leadingDotColor: BarRGBA?

        switch hud {
        case .none:
            break

        case .volume(let level, let muted):
            if muted {
                leadingDotColor = .red
                str.append(NSAttributedString(string: "MUTED", attributes: [
                    .font: hudValueFont,
                    .foregroundColor: BarRGBA(1.0, 0.72, 0.76).nsColor,
                    .kern: 1.4 as NSNumber,
                    .shadow: shadow
                ]))
            } else {
                let pct = Int(round(min(1.0, max(0.0, level)) * 100.0))
                str.append(NSAttributedString(string: "VOL  ", attributes: [
                    .font: hudLabelFont,
                    .foregroundColor: BarRGBA.cyan.nsColor,
                    .kern: 1.0 as NSNumber,
                    .shadow: shadow
                ]))
                str.append(NSAttributedString(string: "\(pct)%", attributes: [
                    .font: hudValueFont,
                    .foregroundColor: BarRGBA.white.nsColor,
                    .shadow: shadow
                ]))
            }

        case .brightness(let level):
            let pct = Int(round(min(1.0, max(0.0, level)) * 100.0))
            str.append(NSAttributedString(string: "BRI  ", attributes: [
                .font: hudLabelFont,
                .foregroundColor: BarRGBA.amber.nsColor,
                .kern: 1.0 as NSNumber,
                .shadow: shadow
            ]))
            str.append(NSAttributedString(string: "\(pct)%", attributes: [
                .font: hudValueFont,
                .foregroundColor: BarRGBA.white.nsColor,
                .shadow: shadow
            ]))

        case .toast(let text, let accentHex):
            leadingDotColor = BarRGBA.parseHex(accentHex, fallback: .cyan)
            str.append(NSAttributedString(string: text, attributes: [
                .font: hudToastFont,
                .foregroundColor: BarRGBA.white.nsColor,
                .kern: 0.4 as NSNumber,
                .shadow: shadow
            ]))
        }

        if str.length > 0 {
            withAppKitContext(ctx) {
                let maxW = currentBounds.width - 48.0
                let measuredW = min(maxW, ceil(str.size().width))
                let dotOffset: CGFloat = leadingDotColor != nil ? 12.0 : 0.0
                let totalW = measuredW + dotOffset
                let startX = snapHalfPt((currentBounds.width - totalW) * 0.5)

                if let dotCol = leadingDotColor {
                    let dotR: CGFloat = 2.75
                    let dotX = startX + dotR
                    let dotY = currentBounds.height * 0.5
                    ctx.setFillColor(red: dotCol.r, green: dotCol.g, blue: dotCol.b, alpha: 0.35)
                    ctx.fillEllipse(in: CGRect(x: dotX - dotR * 2.0, y: dotY - dotR * 2.0, width: dotR * 4.0, height: dotR * 4.0))
                    ctx.setFillColor(red: dotCol.r, green: dotCol.g, blue: dotCol.b, alpha: 1.0)
                    ctx.fillEllipse(in: CGRect(x: dotX - dotR, y: dotY - dotR, width: dotR * 2.0, height: dotR * 2.0))
                }

                drawSingleLine(
                    str,
                    in: CGRect(x: startX + dotOffset, y: 0, width: measuredW + 2.0, height: currentBounds.height),
                    alignment: .left
                )
            }
        }

        if let cgImage = ctx.makeImage() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hudTextLayer.contents = cgImage
            CATransaction.commit()
        }
    }

    // MARK: - Text Drawing Utilities

    private func drawSingleLine(_ attr: NSAttributedString, in rect: CGRect, alignment: NSTextAlignment) {
        let size = attr.size()
        let lineH = ceil(size.height)
        let y = snapHalfPt(rect.minY + (rect.height - lineH) * 0.5)
        let drawW = max(1.0, rect.width)

        let drawRect: CGRect
        if alignment == .center && size.width < drawW {
            let x = snapHalfPt(rect.minX + (drawW - ceil(size.width)) * 0.5)
            drawRect = CGRect(x: x, y: y, width: ceil(size.width) + 1.0, height: lineH)
        } else {
            drawRect = CGRect(x: snapHalfPt(rect.minX), y: y, width: drawW, height: lineH)
        }

        attr.draw(with: drawRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func makeTruncatingParagraphStyle(alignment: NSTextAlignment) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        return style
    }

    private func makeLegibilityShadow(blur: CGFloat, alpha: CGFloat) -> NSShadow {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: alpha)
        shadow.shadowBlurRadius = blur
        shadow.shadowOffset = .zero
        return shadow
    }

    @inline(__always)
    private func snapHalfPt(_ v: CGFloat) -> CGFloat {
        floor(v * 2.0 + 0.5) * 0.5
    }
}
