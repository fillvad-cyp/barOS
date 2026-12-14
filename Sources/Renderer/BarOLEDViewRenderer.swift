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
    static let orange     = BarRGBA(0.976, 0.451, 0.086, 1.0) // #F97316
    static let red        = BarRGBA(0.937, 0.267, 0.267, 1.0) // #EF4444
    static let violet     = BarRGBA(0.659, 0.333, 0.969, 1.0) // #A855F7
    static let sakura     = BarRGBA(0.957, 0.447, 0.714, 1.0) // #F472B6
    static let coral      = BarRGBA(1.000, 0.220, 0.420, 1.0)

    static func themeAccent(for theme: BarTheme) -> BarRGBA {
        switch theme {
        case .cyberCyan:     return .cyan
        case .pureMono:      return .crispWhite
        case .amberCRT:      return .amber
        case .emeraldMatrix: return .green
        case .sakuraNeon:    return .sakura
        }
    }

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
    let rangeMinX: CGFloat
    let rangeMaxX: CGFloat

    init(rect: CGRect, target: BarHitTarget) {
        self.rect = rect
        self.target = target
        self.rangeMinX = 0
        self.rangeMaxX = 0
    }

    init(mediaScrubRect: CGRect, barMinX: CGFloat, barMaxX: CGFloat) {
        self.rect = mediaScrubRect
        self.target = .mediaScrub(normalizedProgress: 0)
        self.rangeMinX = barMinX
        self.rangeMaxX = barMaxX
    }

    init(thereminHitRect: CGRect, ribbonMinX: CGFloat, ribbonMaxX: CGFloat) {
        self.rect = thereminHitRect
        self.target = .thereminSurface(normX: 0, normY: 0)
        self.rangeMinX = ribbonMinX
        self.rangeMaxX = ribbonMaxX
    }
}

private struct BaseZoneLayout {
    let escZone: CGRect?
    let leftZone: CGRect
    let edgeHandyBadgeRect: CGRect?
    let centerZone: CGRect
    let micGuardRect: CGRect?
    let rightZone: CGRect
    let instrumentButtonRect: CGRect?
    let modifierTagWidth: CGFloat
}

private struct PianoKeyGeometry {
    let semitoneOffset: Int // 0..23
    let isBlack: Bool
    let rect: CGRect        // Visual drawing rect
    let hitRect: CGRect     // Interactive hit-test rect
    let rootLabel: String?  // Subtle "C4" / "C5" label on C keys
}

private struct InstrumentPadGeometry {
    let index: Int
    let rect: CGRect        // Visual drawing rect
    let hitRect: CGRect     // Contiguous interactive hit-test rect
}

private struct InstrumentSwitcherPill {
    let kind: InstrumentKind
    let rect: CGRect
}

private struct InstrumentLayout {
    let exitRect: CGRect
    let switcherPills: [InstrumentSwitcherPill]
    let jamSyncRect: CGRect
    let autoTuneRect: CGRect
    let toneRect: CGRect
    let octDownRect: CGRect?
    let octUpRect: CGRect?
    let toolbarEndX: CGFloat
    let surfaceMinX: CGFloat
    let surfaceMaxX: CGFloat
    let surfaceRect: CGRect
    let clockRect: CGRect?
    let whiteKeys: [PianoKeyGeometry]
    let blackKeys: [PianoKeyGeometry]
    let drumPads: [InstrumentPadGeometry]
    let guitarFrets: [InstrumentPadGeometry]
    let djPads: [InstrumentPadGeometry]
}

private struct InstrumentShaderPayload {
    let subMode: Float
    let toneVariant: Float
    let glows: [Float]
    let thereminPoints: [SIMD4<Float>]
    let jamBeatPulse: Float
    let jamIsDownbeat: Bool
    let hasActiveOrDecaying: Bool

    static let empty = InstrumentShaderPayload(
        subMode: 0,
        toneVariant: 0,
        glows: [],
        thereminPoints: [],
        jamBeatPulse: 0,
        jamIsDownbeat: false,
        hasActiveOrDecaying: false
    )
}

private struct HandySplitLayout {
    let cancelRect: CGRect
    let styleRect: CGRect
    let islandRect: CGRect
    let presetRect: CGRect
    let doneRect: CGRect
}

private struct HandyFullLayout {
    let cancelRect: CGRect
    let badgeRect: CGRect
    let partialRect: CGRect
    let styleRect: CGRect
    let doneRect: CGRect
}

private struct PostActionLayout {
    let previewRect: CGRect
    let undoRect: CGRect
    let copyRect: CGRect
}

// MARK: - Dirty-Check Keys (Equatable only — zero Hashable requirement on Core structs)

private struct TelemetryMeasureKey: Equatable {
    let hardware: HardwareSnapshot
    let config: TelemetryVisibility
    let useFahrenheit: Bool
    let theme: BarTheme
}

private struct EdgeHandyRenderKey: Equatable {
    let mode: HandyMode
    let elapsedSec: Int
}

private struct NotificationRenderKey: Equatable {
    let app: String
    let title: String
    let unread: Int
    let accentHex: String
}

private struct AgentRenderKey: Equatable {
    let source: String
    let name: String
    let state: AgentActivityState
    let detail: String
    let activeCount: Int
    let accentHex: String
}

private struct MediaRenderKey: Equatable {
    let title: String
    let artist: String
    let isPlaying: Bool
    let quantizedProgress: Int
}

private struct ProgressRenderKey: Equatable {
    let label: String
    let quantizedPct: Int
    let accentHex: String
}

private enum CenterWidgetRenderKey: Equatable {
    case none
    case postAction(preview: String)
    case notification(NotificationRenderKey)
    case agent(AgentRenderKey)
    case media(MediaRenderKey)
    case progress(ProgressRenderKey)
}

private enum TextContentKey: Equatable {
    case auroraDemo(theme: BarTheme)
    case handyAurora(
        mode: HandyMode,
        style: HandyDisplayStyle,
        elapsedSec: Int,
        activePreset: String,
        partialText: String,
        theme: BarTheme
    )
    case instrument(
        kind: InstrumentKind,
        baseOctave: Int,
        pianoPatch: PianoPatch,
        drumKit: DrumKit,
        guitarTone: GuitarTone,
        thereminTone: ThereminTone,
        jamSyncEnabled: Bool,
        jamAutoTuneEnabled: Bool,
        jamMusicDetected: Bool,
        jamBPMInt: Int,
        jamKeyRoot: Int,
        jamIsMinor: Bool,
        activeIndices: [Int],
        clockText: String,
        theme: BarTheme
    )
    case modifier(layer: BarLayer, theme: BarTheme, slots: [BarActionSlot], clockText: String)
    case base(
        theme: BarTheme,
        needsVirtualEsc: Bool,
        showInstrumentButton: Bool,
        apps: [QuickAppItem],
        edgeHandy: EdgeHandyRenderKey?,
        center: CenterWidgetRenderKey,
        micInUse: Bool,
        micMuted: Bool,
        hardware: HardwareSnapshot,
        telemetryConfig: TelemetryVisibility,
        useFahrenheit: Bool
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
    let theme: BarTheme
    let hud: HUDFeedback
}

private enum CenterHitKind: Equatable {
    case none
    case postAction
    case notification(app: String)
    case agent(source: String)
    case media
    case progress
}

private struct HitLayoutSignature: Equatable {
    let widthPt: Int
    let heightPt: Int
    let hudBlocking: Bool
    let demoAuroraBlocking: Bool
    let handyAuroraStyle: HandyDisplayStyle?
    let instrumentActive: Bool
    let instrumentKind: InstrumentKind
    let instrumentBaseOctave: Int
    let edgeHandyActive: Bool
    let activeLayer: BarLayer
    let needsVirtualEsc: Bool
    let showInstrumentButton: Bool
    let pinnedClockWidthPt: Int
    let apps: [QuickAppItem]
    let centerHit: CenterHitKind
    let micInUse: Bool
    let rightZoneWidthPt: Int
    let ctrlSlotIDs: [String]
    let fnSlotIDs: [String]
    let cmdSlotIDs: [String]
    let optSlotIDs: [String]
}

// MARK: - BarOLEDMetalRenderer

/// True-black OLED Metal + CoreGraphics layered renderer for BarOS (1004x30 pt / 2008x60 px @2x).
///
/// Architecture:
/// - Bottom layer: `CAMetalLayer` (runtime-compiled MSL shaders, `bgra8Unorm`, `framebufferOnly = true`,
///   `presentsWithTransaction = false`, preferring low-power iGPU) with automatic CoreGraphics fallback.
/// - Middle layer: Transparent `@2x` `CALayer` (`textLayer`) rasterized via CoreGraphics / `NSAttributedString`
///   ONLY when discrete UI state changes (dirty-key check = 0 text redraws during 60 FPS GPU animations).
/// - Top layer: Transparent `@2x` `CALayer` (`hudTextLayer`) for centered HUD readouts (`VOL`, `MUTED`,
///   `BRI`, toasts, charging wave, telemetry peek) whose `opacity` tracks `state.hudAlpha` directly.
public final class BarOLEDMetalRenderer: BarRendererProtocol, @unchecked Sendable {

    // MARK: - Public Diagnostics

    /// Human-readable active Metal GPU name (or `"CoreGraphics Fallback"` when Metal is unavailable).
    public var activeGPUName: String {
        metalDevice?.name ?? "CoreGraphics Fallback"
    }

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
    private var lastTelemetryMeasureKey: TelemetryMeasureKey?
    private var cachedTelemetryWidth: CGFloat = 0
    private var lastDriftHalfPx: Int = 0

    // MARK: - Live Shader Animation State

    private var forceMetalFrame: Bool = true
    private var lastSubmittedUniforms: BarShaderUniforms?
    private var lastSubmittedMode: BarShaderMode = .ambient
    private var smoothBins: [Float] = Array(repeating: 0, count: 16)
    private var smoothEnergy: Float = 0
    private var auroraFade: Float = 0
    private var wasFFTActive: Bool = false
    private var lastTouchX: Float = -1
    private var touchIntensity: Float = 0
    private var chargingSweepProgress: Float = 0
    private var wasChargingHUD: Bool = false
    private var audioWavePhase: Float = 0
    private var wasAudioOutputHUD: Bool = false
    private var lastThereminY: Float = 0.55

    // MARK: - Cached Fonts & Styles

    private let escFont = NSFont.systemFont(ofSize: 11.0, weight: .medium)
    private let appActiveFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
    private let appInactiveFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
    private let mediaArtistFont = NSFont.systemFont(ofSize: 10.5, weight: .regular)
    private let mediaTitleFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)
    private let notifFont = NSFont.systemFont(ofSize: 11.0, weight: .medium)
    private let progressLabelFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)
    private let hwFont = NSFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .medium)
    private let hwClockFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
    private let hwBadgeFont = NSFont.systemFont(ofSize: 10.0, weight: .semibold)
    private let hwUnitFont = NSFont.systemFont(ofSize: 9.0, weight: .medium)
    private let micBadgeFont = NSFont.systemFont(ofSize: 9.5, weight: .bold)
    private let modifierTagFont = NSFont.systemFont(ofSize: 10.5, weight: .bold)
    private let slotFont = NSFont.systemFont(ofSize: 11.0, weight: .medium)
    private let slotActiveFont = NSFont.systemFont(ofSize: 11.0, weight: .semibold)
    private let auroraLabelFont = NSFont.systemFont(ofSize: 10.0, weight: .semibold)
    private let handyTimerFont = NSFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .semibold)
    private let handyControlFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
    private let handyPartialFont = NSFont.systemFont(ofSize: 11.0, weight: .medium)
    private let postChipFont = NSFont.systemFont(ofSize: 10.0, weight: .semibold)
    private let pianoPatchFont = NSFont.systemFont(ofSize: 9.0, weight: .bold)
    private let jamSyncFont = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .bold)
    private let autoTuneFont = NSFont.systemFont(ofSize: 8.5, weight: .bold)
    private let pianoRootLabelFont = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium)
    private let drumPadFont = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .semibold)
    private let guitarNoteFont = NSFont.monospacedSystemFont(ofSize: 8.5, weight: .medium)
    private let thereminTickFont = NSFont.monospacedDigitSystemFont(ofSize: 8.0, weight: .medium)
    private let thereminHintFont = NSFont.systemFont(ofSize: 8.5, weight: .semibold)
    private let hudLabelFont = NSFont.systemFont(ofSize: 12.0, weight: .semibold)
    private let hudValueFont = NSFont.monospacedDigitSystemFont(ofSize: 13.0, weight: .bold)
    private let hudToastFont = NSFont.systemFont(ofSize: 12.0, weight: .medium)
    private let hudPeekFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)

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
        let auroraCanvasActive = isAuroraCanvasActive(state)
        let instrumentActive = state.instrument.isActive && !auroraCanvasActive
        let edgeWaveActive = isEdgeWaveActive(state)
        let fftActive = isFFTActive(state)
        let notifState = evaluateNotification(state.notification)
        let edgeGlow = evaluateEdgeGlow(state: state, notifState: notifState)
        let ripple = evaluateTouchRipple(state)
        let layoutFlash = evaluateLayoutFlash(state)
        let activeFX = evaluateActiveMicroFX(state)
        let instrumentPayload = instrumentActive ? evaluateInstrumentVisuals(state) : InstrumentShaderPayload.empty

        // 1. Update hit-test cache whenever interactive geometry changed
        syncHitZonesIfNeeded(for: state, notifVisible: notifState.visible)

        // 2. Advance internal smoothing envelopes (FFT bins, aurora/edge fade, touch spotlight, charging/audio waves)
        updateAnimationEnvelopes(state: state, dt: safeDt, fftActive: fftActive, hudActive: hudActive)

        // 3. Determine active GPU shader mode
        let shaderMode: BarShaderMode
        if hudActive {
            shaderMode = .hudSlider
        } else if auroraCanvasActive {
            shaderMode = .aurora
        } else if instrumentActive {
            shaderMode = .instrument
        } else {
            shaderMode = .ambient
        }

        // 4. Submit GPU Metal (or CoreGraphics fallback) background frame ONLY when uniforms changed
        let uniforms = buildUniforms(
            state: state,
            mode: shaderMode,
            edgeGlow: edgeGlow,
            ripple: ripple,
            layoutFlash: layoutFlash,
            activeFX: activeFX,
            instrumentPayload: instrumentPayload,
            edgeWaveActive: edgeWaveActive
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
            lastSubmittedMode = shaderMode
        }

        // 5. Update discrete Retina text overlay (dirty-checked -> 0 redraws during 60 FPS animations)
        let fastAnimating = hudActive || fftActive || touchIntensity > 0.001
            || ripple.progress >= 0 || layoutFlash.progress >= 0 || edgeGlow.isPulsing
            || !activeFX.isEmpty || instrumentPayload.hasActiveOrDecaying
        let textKey = makeTextOverlayKey(
            state: state,
            auroraCanvasActive: auroraCanvasActive,
            instrumentActive: instrumentActive,
            edgeWaveActive: edgeWaveActive,
            notifVisible: notifState.visible,
            freezeDrift: fastAnimating
        )
        if textKey != lastTextOverlayKey {
            lastTextOverlayKey = textKey
            redrawTextOverlay(
                state: state,
                auroraCanvasActive: auroraCanvasActive,
                instrumentActive: instrumentActive,
                edgeWaveActive: edgeWaveActive,
                notifVisible: notifState.visible,
                driftX: CGFloat(textKey.driftHalfPx) * 0.5
            )
        }

        // 6. Update HUD text overlay (dirty-checked on HUD content & theme, NOT hudAlpha!)
        let hudKey = HUDTextKey(
            widthPx: max(1, Int(round(currentBounds.width * backingScale))),
            heightPx: max(1, Int(round(currentBounds.height * backingScale))),
            theme: state.theme,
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
                redrawHUDTextOverlay(hud: state.hud, theme: state.theme)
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

        let notifEval = evaluateNotification(state.notification)
        syncHitZonesIfNeeded(for: state, notifVisible: notifEval.visible)

        for zone in cachedHitZones {
            if zone.rect.contains(point) {
                switch zone.target {
                case .mediaScrub:
                    let span = max(1.0, zone.rangeMaxX - zone.rangeMinX)
                    let norm = Double((point.x - zone.rangeMinX) / span)
                    return .mediaScrub(normalizedProgress: min(1.0, max(0.0, norm)))
                case .thereminSurface:
                    let spanW = max(1.0, zone.rangeMaxX - zone.rangeMinX)
                    let spanH = max(1.0, currentBounds.height)
                    let nx = Float(min(1.0, max(0.0, (point.x - zone.rangeMinX) / spanW)))
                    let ny = Float(min(1.0, max(0.0, point.y / spanH)))
                    return .thereminSurface(normX: nx, normY: ny)
                default:
                    return zone.target
                }
            }
        }
        return .none
    }

    // MARK: - Snapshot Capture (Desktop Preview "Save PNG")

    /// Composites the current OLED background (Metal shader or CoreGraphics fallback) + `textLayer` +
    /// `hudTextLayer` into a crisp `@2x` `CGImage` suitable for PNG export.
    public func captureSnapshotImage() -> CGImage? {
        let pxW = max(1, Int(round(currentBounds.width * backingScale)))
        let pxH = max(1, Int(round(currentBounds.height * backingScale)))
        guard let ctx = makeBitmapContext(widthPx: pxW, heightPx: pxH) else { return nil }

        // 1. Background (pure #000000 base -> Metal offscreen readback or fallback layer)
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: pxW, height: pxH))

        var backgroundRendered = false
        if isMetalReady, let uniforms = lastSubmittedUniforms {
            backgroundRendered = renderMetalBackgroundIntoBitmap(ctx: ctx, widthPx: pxW, heightPx: pxH, uniforms: uniforms)
        }
        if !backgroundRendered {
            if let fbImg = extractCGImage(from: fallbackLayer?.contents) {
                ctx.draw(fbImg, in: CGRect(x: 0, y: 0, width: pxW, height: pxH))
                backgroundRendered = true
            } else if let uniforms = lastSubmittedUniforms {
                ctx.saveGState()
                ctx.scaleBy(x: backingScale, y: backingScale)
                drawFallbackBackground(
                    in: ctx,
                    width: currentBounds.width,
                    height: currentBounds.height,
                    mode: lastSubmittedMode,
                    uniforms: uniforms
                )
                ctx.restoreGState()
                backgroundRendered = true
            }
        }
        _ = backgroundRendered

        // 2. Composite crisp Retina text overlay
        let textAlpha = CGFloat(textLayer.opacity)
        if textAlpha > 0.001, let textImg = extractCGImage(from: textLayer.contents) {
            ctx.saveGState()
            ctx.setAlpha(textAlpha)
            ctx.draw(textImg, in: CGRect(x: 0, y: 0, width: pxW, height: pxH))
            ctx.restoreGState()
        }

        // 3. Composite centered HUD text overlay
        let hudAlpha = CGFloat(hudTextLayer.opacity)
        if hudAlpha > 0.001, let hudImg = extractCGImage(from: hudTextLayer.contents) {
            ctx.saveGState()
            ctx.setAlpha(hudAlpha)
            ctx.draw(hudImg, in: CGRect(x: 0, y: 0, width: pxW, height: pxH))
            ctx.restoreGState()
        }

        return ctx.makeImage()
    }

    /// Renders `state` at the requested backing `scale` and returns a composited `CGImage`.
    public func renderSnapshotImage(state: BarRenderState, scale: CGFloat = 2.0) -> CGImage? {
        let targetScale = scale > 0 ? scale : 2.0
        let previousScale = backingScale
        let scaleChanged = abs(previousScale - targetScale) > 0.001
        if scaleChanged {
            backingScale = targetScale
            lastTextOverlayKey = nil
            lastHUDTextKey = nil
            forceMetalFrame = true
        }

        // For one-shot headless snapshots, prime visual envelopes so aurora & HUD waves capture at full beauty.
        if hostLayer == nil {
            if isFFTActive(state) {
                wasFFTActive = true
                auroraFade = 1.0
            }
            if case .charging = state.hud {
                wasChargingHUD = true
                chargingSweepProgress = 0.55
            }
            if case .audioOutput = state.hud {
                wasAudioOutputHUD = true
                audioWavePhase = 0.42
            }
        }

        render(state: state, dt: 0)
        let snapshot = captureSnapshotImage()

        if scaleChanged {
            backingScale = previousScale
            lastTextOverlayKey = nil
            lastHUDTextKey = nil
            forceMetalFrame = true
            lastSubmittedUniforms = nil
        }
        return snapshot
    }

    // MARK: - Main-Actor Attachment & Safe Low-Power Metal Setup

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
        // Prefer low-power integrated GPU on dual-GPU Intel Macs so AMD Radeon dGPU stays asleep.
        guard let device = MTLCopyAllDevices().first(where: { $0.isLowPower }) ?? MTLCreateSystemDefaultDevice(),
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

    private func isEdgeWaveActive(_ state: BarRenderState) -> Bool {
        state.handy.mode != .hidden && state.handy.displayStyle == .edge && !state.demoAuroraActive && !state.instrument.isActive
    }

    private func isAuroraCanvasActive(_ state: BarRenderState) -> Bool {
        if state.handy.mode != .hidden {
            return state.handy.displayStyle != .edge
        }
        return state.demoAuroraActive
    }

    private func isFFTActive(_ state: BarRenderState) -> Bool {
        state.handy.mode != .hidden || state.demoAuroraActive
    }

    private func elapsedSince(_ timestamp: TimeInterval) -> TimeInterval {
        if timestamp <= 0 { return 0 }
        if timestamp > 1_000_000_000 {
            return Date().timeIntervalSince1970 - timestamp
        }
        return CACurrentMediaTime() - timestamp
    }

    private func computeHandyElapsedSeconds(_ startedAt: TimeInterval) -> Int {
        guard startedAt > 0 else { return 0 }
        return max(0, min(5999, Int(floor(elapsedSince(startedAt)))))
    }

    private func isPostActionVisible(_ state: BarRenderState) -> Bool {
        guard state.handy.mode == .hidden, let post = state.handy.postAction else { return false }
        if post.timestamp <= 0 { return true }
        let age = elapsedSince(post.timestamp)
        return age >= -1.0 && age < (BarStateStore.handyPostActionDuration + 0.5)
    }

    private struct NotificationEval {
        let visible: Bool
        let isPulsing: Bool
        let intensity: Float
        let accent: BarRGBA
    }

    private struct EdgeGlowEval {
        let isPulsing: Bool
        let intensity: Float
        let accent: BarRGBA
    }

    private func evaluateNotification(_ notification: BarNotification?) -> NotificationEval {
        guard let notif = notification else {
            return NotificationEval(visible: false, isPulsing: false, intensity: 0, accent: .cyan)
        }
        let age = elapsedSince(notif.timestamp)
        let recent = age >= -2.0 && age < 30.0
        let visible = notif.unread > 0 || recent
        guard visible else {
            return NotificationEval(visible: false, isPulsing: false, intensity: 0, accent: .cyan)
        }

        let pulsing = (notif.unread > 0 || recent) && age >= -2.0 && age < BarStateStore.notificationPulseDuration
        let intensity: Float = pulsing ? 1.0 : 0.36
        let accent = BarRGBA.parseHex(notif.accentHex, fallback: .cyan)
        return NotificationEval(visible: true, isPulsing: pulsing, intensity: intensity, accent: accent)
    }

    private func agentAccentColor(_ agent: AgentStatusSnapshot, theme: BarTheme) -> BarRGBA {
        switch agent.state {
        case .waiting:
            return .amber
        case .done:
            return .green
        case .error:
            return .red
        case .thinking, .coding, .idle:
            return BarRGBA.parseHex(agent.accentHex, fallback: BarRGBA.themeAccent(for: theme))
        }
    }

    private func evaluateEdgeGlow(state: BarRenderState, notifState: NotificationEval) -> EdgeGlowEval {
        if notifState.visible {
            return EdgeGlowEval(
                isPulsing: notifState.isPulsing,
                intensity: notifState.intensity,
                accent: notifState.accent
            )
        }

        if let agent = state.agent {
            switch agent.state {
            case .waiting, .done, .error:
                let age = elapsedSince(agent.timestamp)
                let pulsing = age >= -1.0 && age < BarStateStore.agentPulseDuration
                let intensity: Float = pulsing ? 1.0 : 0.34
                return EdgeGlowEval(
                    isPulsing: pulsing,
                    intensity: intensity,
                    accent: agentAccentColor(agent, theme: state.theme)
                )
            case .thinking, .coding, .idle:
                break
            }
        }

        return EdgeGlowEval(isPulsing: false, intensity: 0, accent: BarRGBA.themeAccent(for: state.theme))
    }

    private func evaluateTouchRipple(_ state: BarRenderState) -> (x: Float, progress: Float) {
        guard state.enableTouchRipple, state.lastTapX >= 0, state.lastTapTimestamp > 0 else {
            return (-1, -1)
        }
        let age = elapsedSince(state.lastTapTimestamp)
        guard age >= -0.05 && age < BarStateStore.touchRippleDuration else {
            return (-1, -1)
        }
        let p = Float(max(0.0, min(1.0, age / BarStateStore.touchRippleDuration)))
        return (min(1.0, max(0.0, state.lastTapX)), p)
    }

    private func evaluateLayoutFlash(_ state: BarRenderState) -> (progress: Float, color: BarRGBA) {
        guard state.layoutFlashTimestamp > 0 else {
            return (-1, BarRGBA.themeAccent(for: state.theme))
        }
        let age = elapsedSince(state.layoutFlashTimestamp)
        guard age >= -0.05 && age < BarStateStore.layoutFlashDuration else {
            return (-1, BarRGBA.themeAccent(for: state.theme))
        }
        let p = Float(max(0.0, min(1.0, age / BarStateStore.layoutFlashDuration)))
        let col = BarRGBA.parseHex(state.layoutFlashAccentHex, fallback: BarRGBA.themeAccent(for: state.theme))
        return (p, col)
    }

    private func evaluateBottomProgressBar(_ state: BarRenderState) -> (value: Float, color: BarRGBA) {
        let themeCol = BarRGBA.themeAccent(for: state.theme)
        if let p = state.progress {
            let val = Float(min(1.0, max(0.0, p.value)))
            return (val, BarRGBA.parseHex(p.accentHex, fallback: themeCol))
        }
        if let agent = state.agent, agent.state != .idle, let p = agent.progress {
            let val = Float(min(1.0, max(0.0, p)))
            return (val, agentAccentColor(agent, theme: state.theme))
        }
        return (-1, themeCol)
    }

    private struct ActiveFXSlot {
        let kind: MicroFXKind
        let meta: SIMD4<Float>
        let color: SIMD4<Float>
    }

    private func evaluateActiveMicroFX(_ state: BarRenderState) -> [ActiveFXSlot] {
        guard !state.fxPulses.isEmpty else { return [] }
        let themeCol = BarRGBA.themeAccent(for: state.theme)
        var slots: [ActiveFXSlot] = []
        slots.reserveCapacity(min(BarStateStore.maxFXPulses, state.fxPulses.count))

        for pulse in state.fxPulses {
            guard pulse.duration > 0.01 else { continue }
            let age = elapsedSince(pulse.timestamp)
            guard age >= -0.05 && age < pulse.duration else { continue }
            let progress = Float(max(0.0, min(1.0, age / pulse.duration)))
            let col = BarRGBA.parseHex(pulse.accentHex, fallback: themeCol)
            let meta = SIMD4<Float>(
                min(1.0, max(0.0, pulse.x)),
                progress,
                Float(pulse.kind.rawValue),
                min(0.60, max(0.015, pulse.width))
            )
            let color = SIMD4<Float>(col.simd3, 1.0)
            slots.append(ActiveFXSlot(kind: pulse.kind, meta: meta, color: color))
            if slots.count >= BarStateStore.maxFXPulses {
                break
            }
        }
        return slots
    }

    private func evaluateJamBeatPulse(_ state: BarRenderState) -> (pulse: Float, isDownbeat: Bool) {
        let jam = state.instrument.jam
        guard state.instrument.isActive,
              jam.syncEnabled,
              jam.musicDetected,
              jam.lastBeatTimestamp > 0 else {
            return (0.0, false)
        }
        let dur = BarStateStore.jamBeatPulseDuration
        let age = elapsedSince(jam.lastBeatTimestamp)
        guard age >= -0.05 && age < dur else {
            return (0.0, false)
        }
        let t = Float(max(0.0, min(1.0, age / dur)))
        let rem = max(0.0, 1.0 - t)
        // Snappy downbeat attack with smooth OLED decay
        let pulse = rem * rem * (0.45 + 0.55 * rem)
        guard pulse > 0.005 else {
            return (0.0, false)
        }
        let isDownbeat = (((jam.beatIndex % 4) + 4) % 4) == 0
        return (pulse, isDownbeat)
    }

    private func evaluateInstrumentVisuals(_ state: BarRenderState) -> InstrumentShaderPayload {
        let inst = state.instrument
        let decayDur = BarStateStore.instrumentGlowDecayDuration
        let beat = evaluateJamBeatPulse(state)
        let hasBeatPulse = beat.pulse > 0.005

        switch inst.kind {
        case .piano:
            let baseOctave = max(2, min(6, inst.baseOctave))
            let baseMidi = (baseOctave + 1) * 12
            var glows = [Float](repeating: 0, count: 24)
            var hasMotion = false

            for semitone in 0..<24 {
                let midi = baseMidi + semitone
                if inst.activeNotes.contains(midi) {
                    glows[semitone] = 1.0
                    hasMotion = true
                } else if let releaseTime = inst.recentNoteReleases[midi] {
                    let age = elapsedSince(releaseTime)
                    if age >= -0.05 && age < decayDur {
                        let t = Float(max(0.0, min(1.0, age / decayDur)))
                        let rem = max(0.0, 1.0 - t)
                        let easedGlow = rem * rem * rem
                        if easedGlow > 0.005 {
                            glows[semitone] = easedGlow
                            hasMotion = true
                        }
                    }
                }
            }

            return InstrumentShaderPayload(
                subMode: 0.0,
                toneVariant: 0.0,
                glows: glows,
                thereminPoints: [],
                jamBeatPulse: beat.pulse,
                jamIsDownbeat: beat.isDownbeat,
                hasActiveOrDecaying: hasMotion || hasBeatPulse
            )

        case .drums:
            var glows = [Float](repeating: 0, count: 16)
            var hasMotion = false

            for pad in 0..<8 {
                let isActive = inst.activeDrumPads.contains(pad)
                let hitTime = inst.recentDrumHits[pad]
                if isActive {
                    glows[pad] = 1.0
                    if let ht = hitTime {
                        let age = elapsedSince(ht)
                        glows[8 + pad] = Float(max(0.0, min(1.0, age / decayDur)))
                    } else {
                        glows[8 + pad] = 0.28
                    }
                    hasMotion = true
                } else if let ht = hitTime {
                    let age = elapsedSince(ht)
                    if age >= -0.05 && age < decayDur {
                        let t = Float(max(0.0, min(1.0, age / decayDur)))
                        let rem = max(0.0, 1.0 - t)
                        let easedGlow = rem * rem
                        if easedGlow > 0.005 {
                            glows[pad] = easedGlow
                            glows[8 + pad] = t
                            hasMotion = true
                        }
                    }
                }
            }

            return InstrumentShaderPayload(
                subMode: 1.0,
                toneVariant: inst.drumKit == .kit909 ? 1.0 : 0.0,
                glows: glows,
                thereminPoints: [],
                jamBeatPulse: beat.pulse,
                jamIsDownbeat: beat.isDownbeat,
                hasActiveOrDecaying: hasMotion || hasBeatPulse
            )

        case .guitar:
            var glows = [Float](repeating: 0, count: 12)
            var hasMotion = false

            for fret in 0..<12 {
                if inst.activeGuitarFrets.contains(fret) {
                    glows[fret] = 1.0
                    hasMotion = true
                } else if let pluckTime = inst.recentGuitarPlucks[fret] {
                    let age = elapsedSince(pluckTime)
                    if age >= -0.05 && age < decayDur {
                        let t = Float(max(0.0, min(1.0, age / decayDur)))
                        let rem = max(0.0, 1.0 - t)
                        let easedGlow = rem * rem * (0.35 + 0.65 * rem)
                        if easedGlow > 0.005 {
                            glows[fret] = easedGlow
                            hasMotion = true
                        }
                    }
                }
            }

            return InstrumentShaderPayload(
                subMode: 2.0,
                toneVariant: inst.guitarTone == .bass ? 1.0 : 0.0,
                glows: glows,
                thereminPoints: [],
                jamBeatPulse: beat.pulse,
                jamIsDownbeat: beat.isDownbeat,
                hasActiveOrDecaying: hasMotion || hasBeatPulse
            )

        case .theremin:
            var points: [SIMD4<Float>] = []
            points.reserveCapacity(4)
            var hasMotion = false

            for pt in inst.thereminPoints.prefix(4) {
                let nx = pt.x.isFinite ? min(1.0, max(0.0, pt.x)) : 0.5
                let ny = pt.y.isFinite ? min(1.0, max(0.0, pt.y)) : 0.5
                lastThereminY = ny
                points.append(SIMD4<Float>(nx, ny, 1.0, 0.0))
                hasMotion = true
            }

            if points.count < 4, inst.lastThereminReleaseX >= 0, inst.lastThereminReleaseTime > 0 {
                let age = elapsedSince(inst.lastThereminReleaseTime)
                if age >= -0.05 && age < decayDur {
                    let t = Float(max(0.0, min(1.0, age / decayDur)))
                    let rem = max(0.0, 1.0 - t)
                    let eased = rem * rem * rem
                    if eased > 0.005 {
                        let rx = inst.lastThereminReleaseX.isFinite ? min(1.0, max(0.0, inst.lastThereminReleaseX)) : 0.5
                        points.append(SIMD4<Float>(rx, lastThereminY, eased, 0.0))
                        hasMotion = true
                    }
                }
            }

            return InstrumentShaderPayload(
                subMode: 3.0,
                toneVariant: inst.thereminTone == .lead ? 1.0 : 0.0,
                glows: [],
                thereminPoints: points,
                jamBeatPulse: beat.pulse,
                jamIsDownbeat: beat.isDownbeat,
                hasActiveOrDecaying: hasMotion || hasBeatPulse
            )

        case .dj:
            var glows = [Float](repeating: 0, count: 24)
            var hasMotion = false

            for pad in 0..<8 {
                let isActive = inst.activeDJPads.contains(pad)
                let hitTime = inst.recentDJHits[pad]
                if isActive {
                    glows[pad] = 1.0
                    glows[16 + pad] = 1.0
                    if let ht = hitTime {
                        let age = elapsedSince(ht)
                        glows[8 + pad] = Float(max(0.0, min(1.0, age / decayDur)))
                    } else {
                        glows[8 + pad] = 0.25
                    }
                    hasMotion = true
                } else if let ht = hitTime {
                    let age = elapsedSince(ht)
                    if age >= -0.05 && age < decayDur {
                        let t = Float(max(0.0, min(1.0, age / decayDur)))
                        let rem = max(0.0, 1.0 - t)
                        let easedGlow = rem * rem
                        if easedGlow > 0.005 {
                            glows[pad] = easedGlow
                            glows[8 + pad] = t
                            hasMotion = true
                        }
                    }
                }
            }

            return InstrumentShaderPayload(
                subMode: 4.0,
                toneVariant: inst.jam.isMinor ? 1.0 : 0.0,
                glows: glows,
                thereminPoints: [],
                jamBeatPulse: beat.pulse,
                jamIsDownbeat: beat.isDownbeat,
                hasActiveOrDecaying: hasMotion || hasBeatPulse
            )
        }
    }

    private func updateAnimationEnvelopes(
        state: BarRenderState,
        dt: Double,
        fftActive: Bool,
        hudActive: Bool
    ) {
        let dtScale = dt > 0 ? Float(dt * 60.0) : 1.0

        // 1. Aurora / Edge-Wave fade-in + 16-bin FFT smoothing
        if fftActive {
            if !wasFFTActive {
                auroraFade = 0.22
                wasFFTActive = true
            } else if auroraFade < 1.0 {
                let step = dt > 0 ? Float(dt * 6.0) : 0.22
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
        } else if wasFFTActive {
            wasFFTActive = false
            auroraFade = 0
            smoothEnergy = 0
            for i in 0..<16 { smoothBins[i] = 0 }
        }

        // 2. Touch-follow luminous spotlight (clears immediately on finger lift -> #000000 idle)
        if state.touchX >= 0 && state.touchCount > 0 {
            lastTouchX = min(1.0, max(0.0, state.touchX))
            touchIntensity = dt > 0 ? min(1.0, touchIntensity + Float(dt * 16.0)) : 1.0
        } else {
            touchIntensity = 0
            lastTouchX = -1
        }

        // 3. Charging Wave sweep envelope (left USB-C edge 0.0 -> 1.0)
        if hudActive, case .charging = state.hud {
            if !wasChargingHUD {
                chargingSweepProgress = 0.02
                wasChargingHUD = true
            } else {
                let step = dt > 0 ? Float(dt * 1.15) : 0.0
                chargingSweepProgress = min(1.25, chargingSweepProgress + step)
            }
        } else {
            wasChargingHUD = false
            chargingSweepProgress = 0
        }

        // 4. Audio Output pearly cyan concentric acoustic wave envelope
        if hudActive, case .audioOutput = state.hud {
            if !wasAudioOutputHUD {
                audioWavePhase = 0.04
                wasAudioOutputHUD = true
            } else {
                let step = dt > 0 ? Float(dt * 0.95) : 0.0
                audioWavePhase += step
            }
        } else {
            wasAudioOutputHUD = false
            audioWavePhase = 0
        }
    }

    private func buildUniforms(
        state: BarRenderState,
        mode: BarShaderMode,
        edgeGlow: EdgeGlowEval,
        ripple: (x: Float, progress: Float),
        layoutFlash: (progress: Float, color: BarRGBA),
        activeFX: [ActiveFXSlot],
        instrumentPayload: InstrumentShaderPayload,
        edgeWaveActive: Bool
    ) -> BarShaderUniforms {
        let pxW = Float(max(1.0, round(currentBounds.width * backingScale)))
        let pxH = Float(max(1.0, round(currentBounds.height * backingScale)))
        let animTime = Float(state.animationTime)
        let themeCol = BarRGBA.themeAccent(for: state.theme)

        // When ambient or instrument mode is settled (no live animated effect active), freeze time at 0.55 so
        // uniforms stay byte-identical across idle ticks -> 0 FPS GPU submission.
        let ambientHasLiveMotion = edgeGlow.isPulsing
            || edgeWaveActive
            || touchIntensity > 0.001
            || ripple.progress >= 0
            || layoutFlash.progress >= 0
            || !activeFX.isEmpty
        let effectiveTime: Float
        if mode == .ambient && !ambientHasLiveMotion {
            effectiveTime = 0.55
        } else if mode == .instrument && !instrumentPayload.hasActiveOrDecaying {
            effectiveTime = 0.55
        } else {
            effectiveTime = animTime
        }

        var u = BarShaderUniforms(
            resolution: SIMD2<Float>(pxW, pxH),
            time: effectiveTime,
            mode: mode
        )
        u.themeColor = SIMD4<Float>(themeCol.simd3, 0)
        u.layoutFlashColor = SIMD4<Float>(layoutFlash.color.simd3, 0)

        let handySubMode: Float
        switch state.handy.mode {
        case .transcribing: handySubMode = 1.0
        case .processing:   handySubMode = 2.0
        case .recording, .hidden: handySubMode = 0.0
        }

        switch mode {
        case .ambient:
            let progressInfo = evaluateBottomProgressBar(state)
            let micGuardActive: Float = (state.hardware.micInUseByApp && state.hardware.micMuted) ? 1.0 : 0.0
            let hasLanguageSweepFX = activeFX.contains { $0.kind == .languageSweep }
            let effectiveFlashProgress: Float = hasLanguageSweepFX ? -1.0 : layoutFlash.progress

            u.params1 = SIMD4<Float>(handySubMode, 0, 0, 0)
            u.params2 = SIMD4<Float>(lastTouchX, touchIntensity, progressInfo.value, edgeGlow.intensity)
            u.params3 = SIMD4<Float>(ripple.x, ripple.progress, effectiveFlashProgress, micGuardActive)
            u.params4 = SIMD4<Float>(0.0, 1.0, edgeWaveActive ? auroraFade : 0.0, 0.0)
            u.notifyColor = SIMD4<Float>(edgeGlow.accent.simd3, 0)
            u.progressColor = SIMD4<Float>(progressInfo.color.simd3, edgeWaveActive ? smoothEnergy : 0)
            if edgeWaveActive {
                u.setLevels(smoothBins)
            }
            for (slotIdx, fx) in activeFX.prefix(BarStateStore.maxFXPulses).enumerated() {
                u.setMicroFX(slot: slotIdx, meta: fx.meta, color: fx.color)
            }

        case .aurora:
            let isSplit = (state.handy.mode != .hidden && state.handy.displayStyle == .split && !state.demoAuroraActive)
            let spanMin: Float = isSplit ? 0.22 : 0.0
            let spanMax: Float = isSplit ? 0.78 : 1.0

            u.params1 = SIMD4<Float>(handySubMode, 0, 0, 0)
            u.params4 = SIMD4<Float>(spanMin, spanMax, 0.0, 0.0)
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
                let accent = BarRGBA.parseHex(accentHex, fallback: themeCol)
                u.params1 = SIMD4<Float>(2.0, 0.5, clampedAlpha, 0.0)
                u.hudAccent = SIMD4<Float>(accent.simd3, 0)
            case .charging(let pct, _):
                let lvl = Float(min(100, max(0, pct))) / 100.0
                u.params1 = SIMD4<Float>(3.0, lvl, clampedAlpha, 0.0)
                u.hudAccent = SIMD4<Float>(BarRGBA.green.simd3, chargingSweepProgress)
            case .telemetryPeek:
                u.params1 = SIMD4<Float>(4.0, 0.5, clampedAlpha, 0.0)
                u.hudAccent = SIMD4<Float>(themeCol.simd3, 0)
            case .audioOutput:
                u.params1 = SIMD4<Float>(5.0, 0.5, clampedAlpha, 0.0)
                u.hudAccent = SIMD4<Float>(0.32, 0.88, 0.98, audioWavePhase)
            case .none:
                u.params1 = SIMD4<Float>(0.0, 0.0, 0.0, 0.0)
            }

        case .instrument:
            let il = computeInstrumentLayout(
                for: currentBounds,
                kind: state.instrument.kind,
                baseOctave: state.instrument.baseOctave,
                clockReservedWidth: pinnedClockWidth(for: state)
            )
            let w = max(1.0, currentBounds.width)
            let minXNorm = Float(il.surfaceMinX / w)
            let maxXNorm = Float(il.surfaceMaxX / w)
            let beatPulse = instrumentPayload.jamBeatPulse
            let isDownbeat: Float = instrumentPayload.jamIsDownbeat ? 1.0 : 0.0
            u.params1 = SIMD4<Float>(instrumentPayload.subMode, 0, 0, instrumentPayload.toneVariant)
            if state.instrument.kind == .theremin {
                u.setThereminPoints(
                    instrumentPayload.thereminPoints,
                    minXNorm: minXNorm,
                    maxXNorm: maxXNorm,
                    jamBeatPulse: beatPulse,
                    isDownbeat: isDownbeat
                )
            } else {
                u.setInstrumentGlows(
                    instrumentPayload.glows,
                    minXNorm: minXNorm,
                    maxXNorm: maxXNorm,
                    jamBeatPulse: beatPulse,
                    isDownbeat: isDownbeat
                )
            }
        }

        return u
    }

    // MARK: - Metal Submission & Offscreen Readback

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

    private func renderMetalBackgroundIntoBitmap(
        ctx: CGContext,
        widthPx: Int,
        heightPx: Int,
        uniforms: BarShaderUniforms
    ) -> Bool {
        guard let device = metalDevice,
              let commandQueue,
              let pipelineState,
              let dataPtr = ctx.data else {
            return false
        }

        return autoreleasepool {
            let texDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: widthPx,
                height: heightPx,
                mipmapped: false
            )
            texDesc.usage = [.renderTarget]
            texDesc.storageMode = device.hasUnifiedMemory ? .shared : .managed

            guard let texture = device.makeTexture(descriptor: texDesc),
                  let commandBuffer = commandQueue.makeCommandBuffer() else {
                return false
            }

            let passDesc = MTLRenderPassDescriptor()
            passDesc.colorAttachments[0].texture = texture
            passDesc.colorAttachments[0].loadAction = .clear
            passDesc.colorAttachments[0].storeAction = .store
            passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
                return false
            }

            var localUniforms = uniforms
            localUniforms.params0.x = Float(widthPx)
            localUniforms.params0.y = Float(heightPx)
            encoder.setRenderPipelineState(pipelineState)
            encoder.setFragmentBytes(
                &localUniforms,
                length: MemoryLayout<BarShaderUniforms>.stride,
                index: 0
            )
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()

            if !device.hasUnifiedMemory, let blit = commandBuffer.makeBlitCommandEncoder() {
                blit.synchronize(resource: texture)
                blit.endEncoding()
            }

            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()

            guard commandBuffer.status == .completed else { return false }

            texture.getBytes(
                dataPtr,
                bytesPerRow: ctx.bytesPerRow,
                from: MTLRegionMake2D(0, 0, widthPx, heightPx),
                mipmapLevel: 0
            )
            return true
        }
    }

    // MARK: - CoreGraphics Fallback Renderer (when Metal is unavailable)

    private func renderFallbackBackgroundFrame(
        mode: BarShaderMode,
        uniforms: BarShaderUniforms
    ) {
        guard let fallbackLayer else { return }
        let pxW = max(1, Int(round(currentBounds.width * backingScale)))
        let pxH = max(1, Int(round(currentBounds.height * backingScale)))
        guard let ctx = makeBitmapContext(widthPx: pxW, heightPx: pxH) else { return }

        ctx.scaleBy(x: backingScale, y: backingScale)
        drawFallbackBackground(
            in: ctx,
            width: currentBounds.width,
            height: currentBounds.height,
            mode: mode,
            uniforms: uniforms
        )

        if let image = ctx.makeImage() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fallbackLayer.contents = image
            CATransaction.commit()
        }
    }

    private func drawFallbackBackground(
        in ctx: CGContext,
        width w: CGFloat,
        height h: CGFloat,
        mode: BarShaderMode,
        uniforms: BarShaderUniforms
    ) {
        // Pure #000000 OLED black base
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        let t = Double(uniforms.params0.z)
        let themeCol = BarRGBA(
            CGFloat(uniforms.themeColor.x),
            CGFloat(uniforms.themeColor.y),
            CGFloat(uniforms.themeColor.z),
            1.0
        )

        switch mode {
        case .ambient:
            // 1. Right-edge notification / agent breathing glow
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

            // 2. Touch spotlight (theme-tinted)
            let touchInt = CGFloat(uniforms.params2.y)
            if touchInt > 0.001 && uniforms.params2.x >= 0 {
                let cx = CGFloat(uniforms.params2.x) * w
                let comps: [CGFloat] = [
                    themeCol.r, themeCol.g, themeCol.b, 0.24 * touchInt,
                    themeCol.r, themeCol.g, themeCol.b, 0.0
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

            // 3. Localized Touch Ripple
            let rippleP = CGFloat(uniforms.params3.y)
            if uniforms.params3.x >= 0 && rippleP >= 0 && rippleP < 0.94 {
                let cx = CGFloat(uniforms.params3.x) * w
                let eased = 1.0 - pow(max(0.0, 1.0 - rippleP), 2.4)
                let fade = max(0.0, 1.0 - rippleP / 0.94)
                let radius = 6.0 + eased * 88.0
                ctx.saveGState()
                ctx.setStrokeColor(red: themeCol.r, green: themeCol.g, blue: themeCol.b, alpha: 0.55 * fade)
                ctx.setLineWidth(2.0)
                ctx.strokeEllipse(in: CGRect(x: cx - radius, y: h * 0.5 - 12.0, width: radius * 2.0, height: 24.0))
                ctx.restoreGState()
            }

            // 4. Keyboard Layout Switch Flash
            let flashP = CGFloat(uniforms.params3.z)
            if flashP >= 0 && flashP < 0.94 {
                let fade = max(0.0, 1.0 - flashP / 0.94)
                let fr = CGFloat(uniforms.layoutFlashColor.x)
                let fg = CGFloat(uniforms.layoutFlashColor.y)
                let fb = CGFloat(uniforms.layoutFlashColor.z)
                ctx.setFillColor(red: fr, green: fg, blue: fb, alpha: 0.85 * fade)
                ctx.fill(CGRect(x: w * 0.66, y: h - 1.5, width: w * 0.34, height: 1.5))
                ctx.fill(CGRect(x: w - 1.5, y: 2.0, width: 1.5, height: h - 4.0))
            }

            // 5. Micro-FX Engine fallback pulses
            drawFallbackMicroFX(in: ctx, width: w, height: h, uniforms: uniforms)

            // 6. Static Mic Muted Guard (crimson 2px bars on far-left & far-right edges)
            let micGuard = CGFloat(uniforms.params3.w)
            if micGuard > 0.001 {
                ctx.setFillColor(red: 0.94, green: 0.20, blue: 0.26, alpha: 0.90 * micGuard)
                ctx.fill(CGRect(x: 0, y: 2.0, width: 2.0, height: h - 4.0))
                ctx.fill(CGRect(x: w - 2.0, y: 2.0, width: 2.0, height: h - 4.0))
            }

            // 7. Ambient Edge-Wave Handy FFT (bottom 6-10px liquid ribbon)
            let edgeWave = CGFloat(uniforms.params4.z)
            if edgeWave > 0.001 {
                drawFallbackEdgeWave(in: ctx, width: w, height: h, time: t, subMode: uniforms.params1.x, alpha: edgeWave)
            }

            // 8. 2px bottom neon progress bar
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
            let spanMin = CGFloat(uniforms.params4.x)
            let spanMax = CGFloat(uniforms.params4.y > uniforms.params4.x + 0.01 ? uniforms.params4.y : 1.0)
            drawFallbackAurora(
                in: ctx,
                width: w,
                height: h,
                time: t,
                subMode: uniforms.params1.x,
                spanMin: spanMin,
                spanMax: spanMax
            )

        case .hudSlider:
            drawFallbackHUDSlider(in: ctx, width: w, height: h, time: t, uniforms: uniforms)

        case .instrument:
            drawFallbackInstrument(in: ctx, width: w, height: h, time: t, uniforms: uniforms)
        }
    }

    private func drawFallbackMicroFX(
        in ctx: CGContext,
        width w: CGFloat,
        height h: CGFloat,
        uniforms: BarShaderUniforms
    ) {
        let slots: [(SIMD4<Float>, SIMD4<Float>)] = [
            (uniforms.fxMeta0, uniforms.fxCol0),
            (uniforms.fxMeta1, uniforms.fxCol1),
            (uniforms.fxMeta2, uniforms.fxCol2),
            (uniforms.fxMeta3, uniforms.fxCol3),
            (uniforms.fxMeta4, uniforms.fxCol4),
            (uniforms.fxMeta5, uniforms.fxCol5),
            (uniforms.fxMeta6, uniforms.fxCol6),
            (uniforms.fxMeta7, uniforms.fxCol7)
        ]

        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        for (meta, col) in slots {
            let kind = Int(meta.z + 0.5)
            let p = CGFloat(meta.y)
            let intensity = CGFloat(col.w)
            guard kind > 0, p >= 0, p < 0.96, intensity > 0.001 else { continue }

            let ox = CGFloat(min(1, max(0, meta.x))) * w
            let fxW = CGFloat(min(0.6, max(0.015, meta.w))) * w
            let fade = max(0.0, 1.0 - p / 0.96) * intensity
            let r = CGFloat(col.x)
            let g = CGFloat(col.y)
            let b = CGFloat(col.z)

            switch kind {
            case 1, 2: // enterWave / cmdEnterWave
                let eased = 1.0 - pow(max(0.0, 1.0 - p), 2.4)
                let travel = eased * w * 0.95
                ctx.setFillColor(red: r, green: g, blue: b, alpha: 0.34 * fade)
                ctx.fill(CGRect(x: max(0, ox - travel - 24), y: 0, width: 48, height: 10.0))
                ctx.fill(CGRect(x: min(w - 28, ox + travel - 24), y: 0, width: 48, height: 10.0))
                ctx.setFillColor(red: min(1, r + 0.35), green: min(1, g + 0.35), blue: min(1, b + 0.35), alpha: 0.92 * fade)
                ctx.fill(CGRect(x: max(0, ox - travel - 18), y: 0, width: 36, height: 3.5))
                ctx.fill(CGRect(x: min(w - 20, ox + travel - 18), y: 0, width: 36, height: 3.5))
            case 3: // copyIn
                let eased = 1.0 - pow(max(0.0, 1.0 - p), 2.2)
                let pos = eased * (w * 0.5)
                ctx.setFillColor(red: r, green: g, blue: b, alpha: 0.32 * fade)
                ctx.fill(CGRect(x: max(0, pos - 44), y: 0, width: 48, height: 9.0))
                ctx.fill(CGRect(x: min(w - 48, w - pos), y: 0, width: 48, height: 9.0))
                ctx.setFillColor(red: r, green: g, blue: b, alpha: 0.92 * fade)
                ctx.fill(CGRect(x: max(0, pos - 40), y: 0, width: 44, height: 3.5))
                ctx.fill(CGRect(x: min(w - 44, w - pos), y: 0, width: 44, height: 3.5))
            case 4: // pasteOut
                let eased = 1.0 - pow(max(0.0, 1.0 - p), 2.3)
                let rad = eased * w * 0.52
                ctx.setFillColor(red: r, green: g, blue: b, alpha: 0.32 * fade)
                ctx.fill(CGRect(x: w * 0.5 - rad - 16, y: 0, width: 32, height: 9.0))
                ctx.fill(CGRect(x: w * 0.5 + rad - 16, y: 0, width: 32, height: 9.0))
                ctx.setFillColor(red: min(1, r + 0.30), green: min(1, g + 0.30), blue: min(1, b + 0.30), alpha: 0.92 * fade)
                ctx.fill(CGRect(x: w * 0.5 - rad - 12, y: 0, width: 24, height: 3.5))
                ctx.fill(CGRect(x: w * 0.5 + rad - 12, y: 0, width: 24, height: 3.5))
            case 5: // saveGlint
                let head = p * w
                ctx.setFillColor(red: r, green: g, blue: b, alpha: 0.34 * fade)
                ctx.fill(CGRect(x: max(0, head - 72), y: 0, width: 76, height: 8.5))
                ctx.setFillColor(red: min(1, r + 0.30), green: min(1, g + 0.30), blue: min(1, b + 0.30), alpha: 0.95 * fade)
                ctx.fill(CGRect(x: max(0, head - 64), y: 0, width: 68, height: 3.0))
            case 6: // undoSweep
                let head = (1.0 - p) * w
                ctx.setFillColor(red: r, green: g, blue: b, alpha: 0.34 * fade)
                ctx.fill(CGRect(x: head, y: 0, width: 76, height: 8.5))
                ctx.setFillColor(red: min(1, r + 0.30), green: min(1, g + 0.30), blue: min(1, b + 0.30), alpha: 0.95 * fade)
                ctx.fill(CGRect(x: head, y: 0, width: 68, height: 3.0))
            case 7: // closeCollapse
                let halfW = (1.0 - pow(p, 1.45)) * w * 0.46
                ctx.setFillColor(red: r, green: g, blue: b, alpha: 0.90 * fade)
                ctx.fill(CGRect(x: w * 0.5 - halfW, y: h * 0.5 - 1.5, width: halfW * 2.0, height: 3.0))
            case 8: // shutter
                let slitH = max(2.0, (1.0 - p) * h)
                ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.86 * fade)
                ctx.fill(CGRect(x: 0, y: (h - slitH) * 0.5, width: w, height: slitH))
            case 9: // keySpark
                let segW = max(14.0, fxW)
                ctx.setFillColor(red: r, green: g, blue: b, alpha: 0.34 * fade)
                ctx.fill(CGRect(x: ox - segW * 0.65, y: 0, width: segW * 1.3, height: 9.0))
                ctx.setFillColor(red: min(1, r + 0.30), green: min(1, g + 0.30), blue: min(1, b + 0.30), alpha: 0.95 * fade)
                ctx.fill(CGRect(x: ox - segW * 0.5, y: 0, width: segW, height: 3.5))
            case 10: // languageSweep
                let head = (1.0 - p * 0.45) * w
                ctx.setFillColor(red: r, green: g, blue: b, alpha: 0.92 * fade)
                ctx.fill(CGRect(x: head, y: 0, width: w - head, height: 3.0))
                ctx.fill(CGRect(x: head, y: h - 3.0, width: w - head, height: 3.0))
            case 11: // appGlint
                let head = p * w * 0.36
                ctx.setFillColor(red: r, green: g, blue: b, alpha: 0.32 * fade)
                ctx.fill(CGRect(x: max(0, head - 48), y: 0, width: 60, height: 8.5))
                ctx.setFillColor(red: min(1, r + 0.25), green: min(1, g + 0.25), blue: min(1, b + 0.25), alpha: 0.92 * fade)
                ctx.fill(CGRect(x: max(0, head - 42), y: 0, width: 52, height: 3.0))
            default:
                break
            }
        }
        ctx.restoreGState()
    }

    private func pianoFallbackPitchColor(semitone: Int) -> BarRGBA {
        let p = CGFloat(max(0, min(23, semitone))) / 23.0
        func lerp(_ a: BarRGBA, _ b: BarRGBA, _ t: CGFloat) -> BarRGBA {
            BarRGBA(
                a.r + (b.r - a.r) * t,
                a.g + (b.g - a.g) * t,
                a.b + (b.b - a.b) * t,
                1.0
            )
        }
        let c0 = BarRGBA(0.62, 0.22, 1.00)
        let c1 = BarRGBA(0.96, 0.24, 0.68)
        let c2 = BarRGBA(0.08, 0.86, 1.00)
        let c3 = BarRGBA(0.18, 0.96, 0.62)
        let c4 = BarRGBA(1.00, 0.80, 0.22)
        if p < 0.25 { return lerp(c0, c1, p / 0.25) }
        if p < 0.52 { return lerp(c1, c2, (p - 0.25) / 0.27) }
        if p < 0.78 { return lerp(c2, c3, (p - 0.52) / 0.26) }
        return lerp(c3, c4, (p - 0.78) / 0.22)
    }

    private func drumPadSignatureColor(index: Int) -> BarRGBA {
        switch index {
        case 0: return BarRGBA(0.937, 0.267, 0.267) // KICK  #EF4444 crimson
        case 1: return BarRGBA(0.961, 0.620, 0.043) // SNARE #F59E0B amber
        case 2: return BarRGBA(0.984, 0.443, 0.522) // CLAP  #FB7185 coral
        case 3: return BarRGBA(0.220, 0.741, 0.973) // CH    #38BDF8 cyan
        case 4: return BarRGBA(0.376, 0.647, 0.980) // OH    #60A5FA sky
        case 5: return BarRGBA(0.659, 0.333, 0.969) // TOM   #A855F7 violet
        case 6: return BarRGBA(0.133, 0.773, 0.369) // RIM   #22C55E emerald
        default: return BarRGBA(0.980, 0.800, 0.082) // BASS #FACC15 gold
        }
    }

    private func djPadSignatureColor(index: Int) -> BarRGBA {
        switch index {
        case 0: return BarRGBA(0.937, 0.267, 0.267) // 0 DROP  #EF4444 red sub-shock
        case 1: return BarRGBA(0.961, 0.620, 0.043) // 1 RISER #F59E0B amber sweep
        case 2: return BarRGBA(0.984, 0.443, 0.522) // 2 ROLL  #FB7185 coral rapid pulse
        case 3: return BarRGBA(0.659, 0.333, 0.969) // 3 CHORD #A855F7 violet supersaw bloom
        case 4: return BarRGBA(0.220, 0.741, 0.973) // 4 ARP   #38BDF8 cyan shimmering arpeggio wave
        case 5: return BarRGBA(0.133, 0.773, 0.369) // 5 STAB  #22C55E emerald punch
        case 6: return BarRGBA(0.376, 0.647, 0.980) // 6 LASER #60A5FA electric blue beam
        default: return BarRGBA(0.980, 0.800, 0.082) // 7 CLAP #FACC15 gold burst
        }
    }

    private func thereminFallbackPitchColor(_ normX: CGFloat) -> BarRGBA {
        let p = max(0.0, min(1.0, normX))
        func lerp(_ a: BarRGBA, _ b: BarRGBA, _ t: CGFloat) -> BarRGBA {
            BarRGBA(
                a.r + (b.r - a.r) * t,
                a.g + (b.g - a.g) * t,
                a.b + (b.b - a.b) * t,
                1.0
            )
        }
        let c0 = BarRGBA(0.54, 0.18, 1.00)
        let c1 = BarRGBA(0.06, 0.88, 1.00)
        let c2 = BarRGBA(1.00, 0.22, 0.68)
        let c3 = BarRGBA(1.00, 0.82, 0.20)
        if p < 0.38 { return lerp(c0, c1, p / 0.38) }
        if p < 0.72 { return lerp(c1, c2, (p - 0.38) / 0.34) }
        return lerp(c2, c3, (p - 0.72) / 0.28)
    }

    private func drawFallbackInstrumentBeatFilament(
        in ctx: CGContext,
        width w: CGFloat,
        height h: CGFloat,
        uniforms: BarShaderUniforms
    ) {
        let beatPulse = CGFloat(min(1.0, max(0.0, uniforms.instrumentSpan.z)))
        guard beatPulse > 0.005 else { return }

        let rawMin = CGFloat(uniforms.instrumentSpan.x)
        let rawMax = CGFloat(uniforms.instrumentSpan.y)
        let spanMin = (rawMax > rawMin + 0.05 ? rawMin : 0.249) * w
        let spanMax = (rawMax > rawMin + 0.05 ? rawMax : 0.996) * w
        let spanW = max(1.0, spanMax - spanMin)
        let isDownbeat = uniforms.instrumentSpan.w > 0.5

        let baseCol = isDownbeat ? BarRGBA(0.133, 0.880, 0.460) : BarRGBA(0.220, 0.741, 0.973)
        let hotCol = isDownbeat ? BarRGBA(0.88, 1.00, 0.94) : BarRGBA(0.76, 0.95, 1.00)
        let gain: CGFloat = isDownbeat ? 1.0 : 0.74

        ctx.saveGState()
        ctx.setBlendMode(.plusLighter)
        ctx.setFillColor(red: baseCol.r, green: baseCol.g, blue: baseCol.b, alpha: 0.42 * beatPulse * gain)
        ctx.fill(CGRect(x: spanMin + 2.0, y: max(0, h - 4.5), width: max(0, spanW - 4.0), height: 4.5))
        ctx.setFillColor(red: hotCol.r, green: hotCol.g, blue: hotCol.b, alpha: 0.96 * beatPulse * gain)
        ctx.fill(CGRect(x: spanMin + 2.0, y: max(0, h - 1.5), width: max(0, spanW - 4.0), height: 1.5))
        ctx.restoreGState()
    }

    private func drawFallbackInstrument(
        in ctx: CGContext,
        width w: CGFloat,
        height h: CGFloat,
        time t: Double,
        uniforms: BarShaderUniforms
    ) {
        let subMode = uniforms.params1.x
        let boundsRect = CGRect(x: 0, y: 0, width: w, height: h)
        let fallbackClockReserve: CGFloat = (uniforms.instrumentSpan.y > uniforms.instrumentSpan.x + 0.05)
            ? max(0.0, (w - 4.0) - CGFloat(uniforms.instrumentSpan.y) * w)
            : 0.0
        let glows: [Float] = [
            uniforms.pianoGlow0.x, uniforms.pianoGlow0.y, uniforms.pianoGlow0.z, uniforms.pianoGlow0.w,
            uniforms.pianoGlow1.x, uniforms.pianoGlow1.y, uniforms.pianoGlow1.z, uniforms.pianoGlow1.w,
            uniforms.pianoGlow2.x, uniforms.pianoGlow2.y, uniforms.pianoGlow2.z, uniforms.pianoGlow2.w,
            uniforms.pianoGlow3.x, uniforms.pianoGlow3.y, uniforms.pianoGlow3.z, uniforms.pianoGlow3.w,
            uniforms.pianoGlow4.x, uniforms.pianoGlow4.y, uniforms.pianoGlow4.z, uniforms.pianoGlow4.w,
            uniforms.pianoGlow5.x, uniforms.pianoGlow5.y, uniforms.pianoGlow5.z, uniforms.pianoGlow5.w
        ]

        // SubMode 0: Piano (24 semitones)
        if subMode < 0.5 {
            if glows.contains(where: { $0 > 0.005 }) {
                let il = computeInstrumentLayout(for: boundsRect, kind: .piano, baseOctave: 4, clockReservedWidth: fallbackClockReserve)
                ctx.saveGState()
                ctx.setBlendMode(.plusLighter)

                for key in il.whiteKeys {
                    let g = CGFloat(glows[key.semitoneOffset])
                    guard g > 0.005 else { continue }
                    let col = pianoFallbackPitchColor(semitone: key.semitoneOffset)
                    let path = CGPath(roundedRect: key.rect.insetBy(dx: 0.75, dy: 0), cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
                    ctx.addPath(path)
                    ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: 0.75 * g)
                    ctx.fillPath()
                }

                for key in il.blackKeys {
                    let g = CGFloat(glows[key.semitoneOffset])
                    guard g > 0.005 else { continue }
                    let col = pianoFallbackPitchColor(semitone: key.semitoneOffset)
                    let path = CGPath(roundedRect: key.rect, cornerWidth: 2.0, cornerHeight: 2.0, transform: nil)
                    ctx.addPath(path)
                    ctx.setFillColor(red: min(1, col.r + 0.25), green: min(1, col.g + 0.25), blue: min(1, col.b + 0.25), alpha: 0.90 * g)
                    ctx.fillPath()
                }

                ctx.restoreGState()
            }
        } else if subMode < 1.5 {
            // SubMode 1: Drums (8 OLED Pads)
            let il = computeInstrumentLayout(for: boundsRect, kind: .drums, baseOctave: 4, clockReservedWidth: fallbackClockReserve)
            ctx.saveGState()
            ctx.setBlendMode(.plusLighter)
            for pad in il.drumPads {
                let g = CGFloat(glows[pad.index])
                guard g > 0.005 else { continue }
                let rawShock = CGFloat(glows[8 + pad.index])
                let shockP = (rawShock <= 0.001 && g < 0.995) ? max(0, min(1, 1.0 - g)) : max(0, min(1, rawShock))
                let col = drumPadSignatureColor(index: pad.index)

                let path = CGPath(roundedRect: pad.rect, cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)
                ctx.addPath(path)
                ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: 0.48 * g)
                ctx.fillPath()

                ctx.addPath(path)
                ctx.setStrokeColor(red: min(1, col.r + 0.35), green: min(1, col.g + 0.35), blue: min(1, col.b + 0.35), alpha: 0.95 * g)
                ctx.setLineWidth(1.8)
                ctx.strokePath()

                // Expanding elliptical shockwave ring
                let eased = 1.0 - pow(max(0.0, 1.0 - shockP), 2.3)
                let rx = max(6.0, pad.rect.width * (0.12 + 0.56 * eased))
                let ry = max(4.0, pad.rect.height * (0.14 + 0.52 * eased))
                let ringAlpha = max(0.0, 1.0 - shockP) * g * 0.85
                if ringAlpha > 0.01 {
                    ctx.setStrokeColor(red: min(1, col.r + 0.45), green: min(1, col.g + 0.45), blue: min(1, col.b + 0.45), alpha: ringAlpha)
                    ctx.setLineWidth(1.5)
                    ctx.strokeEllipse(in: CGRect(x: pad.rect.midX - rx, y: pad.rect.midY - ry, width: rx * 2.0, height: ry * 2.0))
                }
            }
            ctx.restoreGState()
        } else if subMode < 2.5 {
            // SubMode 2: Guitar (12-Fret Plucked String)
            var totalEnergy: CGFloat = 0
            for i in 0..<12 { totalEnergy += CGFloat(glows[i]) }
            if totalEnergy > 0.005 {
                let il = computeInstrumentLayout(for: boundsRect, kind: .guitar, baseOctave: 4, clockReservedWidth: fallbackClockReserve)
                let isBass = uniforms.params1.w > 0.5
                let lowCol = isBass ? BarRGBA(0.66, 0.24, 1.00) : BarRGBA(1.00, 0.68, 0.18)
                let highCol = isBass ? BarRGBA(0.10, 0.86, 1.00) : BarRGBA(0.18, 0.88, 1.00)

                ctx.saveGState()
                ctx.setBlendMode(.plusLighter)

                // Localized fret blooms
                for fret in il.guitarFrets {
                    let g = CGFloat(glows[fret.index])
                    guard g > 0.005 else { continue }
                    let frac = CGFloat(fret.index) / 11.0 * 0.78
                    let col = BarRGBA(
                        lowCol.r + (highCol.r - lowCol.r) * frac,
                        lowCol.g + (highCol.g - lowCol.g) * frac,
                        lowCol.b + (highCol.b - lowCol.b) * frac
                    )
                    let path = CGPath(roundedRect: fret.rect.insetBy(dx: 0.75, dy: 1.5), cornerWidth: 3.0, cornerHeight: 3.0, transform: nil)
                    ctx.addPath(path)
                    ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: 0.55 * g)
                    ctx.fillPath()
                }

                // Vibrating luminous string wave
                let spanW = max(1.0, il.surfaceMaxX - il.surfaceMinX)
                let energyAmp = min(1.0, totalEnergy * 0.82)
                let amp = (isBass ? 7.5 : 6.0) * energyAmp
                let omega = isBass ? 24.0 : 36.0
                let steps = 96
                let strPath = CGMutablePath()
                for i in 0...steps {
                    let u = Double(i) / Double(steps)
                    let x = il.surfaceMinX + CGFloat(u) * spanW
                    let env = pow(max(0.0, sin(.pi * u)), 0.52)
                    let wave = sin(u * .pi) * sin(t * omega)
                        + sin(u * .pi * 2.0) * sin(t * omega * 1.98 + 0.85) * 0.42
                    let y = h * 0.5 + CGFloat(wave * env) * amp
                    if i == 0 { strPath.move(to: CGPoint(x: x, y: y)) } else { strPath.addLine(to: CGPoint(x: x, y: y)) }
                }
                ctx.setLineCap(.round)
                ctx.addPath(strPath)
                ctx.setStrokeColor(red: lowCol.r, green: lowCol.g, blue: lowCol.b, alpha: 0.52 * energyAmp)
                ctx.setLineWidth(4.5)
                ctx.strokePath()
                ctx.addPath(strPath)
                ctx.setStrokeColor(red: 1.0, green: 0.98, blue: 0.94, alpha: 0.96 * energyAmp)
                ctx.setLineWidth(1.4)
                ctx.strokePath()

                ctx.restoreGState()
            }
        } else if subMode < 3.5 {
            // SubMode 3: Theremin (Continuous XY Laser Ribbon)
            let il = computeInstrumentLayout(for: boundsRect, kind: .theremin, baseOctave: 4, clockReservedWidth: fallbackClockReserve)
            let spanMin = il.surfaceMinX
            let spanW = max(1.0, il.surfaceMaxX - il.surfaceMinX)

            // Ultra-subtle faint horizontal horizon filament at rest (0.08 opacity)
            ctx.saveGState()
            ctx.setFillColor(
                red: CGFloat(uniforms.themeColor.x),
                green: CGFloat(uniforms.themeColor.y),
                blue: CGFloat(uniforms.themeColor.z),
                alpha: 0.08
            )
            ctx.fill(CGRect(x: spanMin + 8.0, y: h * 0.5 - 0.5, width: max(0, spanW - 16.0), height: 1.0))

            let pts = [uniforms.pianoGlow0, uniforms.pianoGlow1, uniforms.pianoGlow2, uniforms.pianoGlow3]
            ctx.setBlendMode(.plusLighter)
            for pt in pts {
                let inten = CGFloat(min(1, max(0, pt.z)))
                guard inten > 0.005 else { continue }
                let nx = CGFloat(min(1, max(0, pt.x)))
                let ny = CGFloat(min(1, max(0, pt.y)))
                let cx = spanMin + nx * spanW
                let cy = max(4.0, min(h - 4.0, ny * h))
                let col = thereminFallbackPitchColor(nx)
                let brightness = 0.60 + 0.40 * ny

                // Vertical harmonic beacon
                ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: 0.35 * inten * brightness)
                ctx.fill(CGRect(x: cx - 5.0, y: 1.0, width: 10.0, height: h - 2.0))
                ctx.setFillColor(red: min(1, col.r + 0.45), green: min(1, col.g + 0.45), blue: min(1, col.b + 0.45), alpha: 0.92 * inten * brightness)
                ctx.fill(CGRect(x: cx - 1.0, y: 2.0, width: 2.0, height: h - 4.0))

                // Glowing orb
                ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.95 * inten)
                ctx.fillEllipse(in: CGRect(x: cx - 4.0, y: cy - 4.0, width: 8.0, height: 8.0))

                // Horizontal laser wave
                let wavePath = CGMutablePath()
                let steps = 72
                for i in 0...steps {
                    let u = CGFloat(i) / CGFloat(steps)
                    let x = spanMin + u * spanW
                    let dx = abs(u - nx)
                    let decay = CGFloat(exp(-Double(dx) * 3.0))
                    let y = h * 0.5 + CGFloat(sin(Double(dx) * .pi * (6.0 + 12.0 * Double(nx)) - t * 12.0)) * (2.5 + 6.5 * ny) * decay
                    if i == 0 { wavePath.move(to: CGPoint(x: x, y: y)) } else { wavePath.addLine(to: CGPoint(x: x, y: y)) }
                }
                ctx.addPath(wavePath)
                ctx.setStrokeColor(red: col.r, green: col.g, blue: col.b, alpha: 0.72 * inten * brightness)
                ctx.setLineWidth(1.6)
                ctx.strokePath()
            }
            ctx.restoreGState()
        } else {
            // SubMode 4: DJ Performance Deck (8 Live FX Pads)
            let il = computeInstrumentLayout(for: boundsRect, kind: .dj, baseOctave: 4, clockReservedWidth: fallbackClockReserve)
            ctx.saveGState()
            ctx.setBlendMode(.plusLighter)
            for pad in il.djPads {
                let g = CGFloat(glows[pad.index])
                guard g > 0.005 else { continue }
                let rawShock = CGFloat(glows[8 + pad.index])
                let shockP = (rawShock <= 0.001 && g < 0.995) ? max(0, min(1, 1.0 - g)) : max(0, min(1, rawShock))
                let held = CGFloat(max(glows[16 + pad.index], g > 0.98 ? 1.0 : 0.0))
                let col = djPadSignatureColor(index: pad.index)

                let path = CGPath(roundedRect: pad.rect, cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)
                var shimmerBoost: CGFloat = 0.0
                if held > 0.1 && (pad.index == 1 || pad.index == 2 || pad.index == 3 || pad.index == 4) {
                    let freq: Double = pad.index == 2 ? 28.0 : (pad.index == 4 ? 14.0 : 9.0)
                    shimmerBoost = CGFloat(0.22 * (0.5 + 0.5 * sin(t * freq))) * held
                }

                ctx.addPath(path)
                ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: (0.48 + shimmerBoost) * g)
                ctx.fillPath()

                // Animated internal sweep line when RISER (1), CHORD (3), ARP (4), or LASER (6) is held
                if held > 0.1 && (pad.index == 1 || pad.index == 3 || pad.index == 4 || pad.index == 6) {
                    let phase = t * (pad.index == 4 ? 2.4 : 1.8)
                    let frac = CGFloat(phase - floor(phase))
                    ctx.saveGState()
                    ctx.addPath(path)
                    ctx.clip()
                    ctx.setFillColor(red: min(1, col.r + 0.45), green: min(1, col.g + 0.45), blue: min(1, col.b + 0.45), alpha: 0.72 * held * g)
                    if pad.index == 1 || pad.index == 6 {
                        let sweepY = pad.rect.minY + frac * pad.rect.height
                        ctx.fill(CGRect(x: pad.rect.minX, y: sweepY - 1.5, width: pad.rect.width, height: 3.0))
                    } else {
                        let sweepX = pad.rect.minX + frac * pad.rect.width
                        ctx.fill(CGRect(x: sweepX - 3.5, y: pad.rect.minY, width: 7.0, height: pad.rect.height))
                    }
                    ctx.restoreGState()
                }

                ctx.addPath(path)
                ctx.setStrokeColor(red: min(1, col.r + 0.35), green: min(1, col.g + 0.35), blue: min(1, col.b + 0.35), alpha: 0.95 * g)
                ctx.setLineWidth(1.8)
                ctx.strokePath()

                let eased = 1.0 - pow(max(0.0, 1.0 - shockP), 2.3)
                let rx = max(6.0, pad.rect.width * (0.12 + 0.56 * eased))
                let ry = max(4.0, pad.rect.height * (0.14 + 0.52 * eased))
                let ringAlpha = max(0.0, 1.0 - shockP) * g * 0.85
                if ringAlpha > 0.01 {
                    ctx.setStrokeColor(red: min(1, col.r + 0.45), green: min(1, col.g + 0.45), blue: min(1, col.b + 0.45), alpha: ringAlpha)
                    ctx.setLineWidth(1.5)
                    ctx.strokeEllipse(in: CGRect(x: pad.rect.midX - rx, y: pad.rect.midY - ry, width: rx * 2.0, height: ry * 2.0))
                }
            }
            ctx.restoreGState()
        }

        // Top 2.5px OLED beat-sync filament across the playing surface (always evaluated even at key rest!)
        drawFallbackInstrumentBeatFilament(in: ctx, width: w, height: h, uniforms: uniforms)
    }

    private func drawFallbackEdgeWave(
        in ctx: CGContext,
        width w: CGFloat,
        height h: CGFloat,
        time t: Double,
        subMode: Float,
        alpha: CGFloat
    ) {
        let steps = 96
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 0))
        for i in 0...steps {
            let u = Double(i) / Double(steps)
            let x = CGFloat(u) * w
            let env = pow(max(0.0, sin(.pi * u)), 0.72)
            let dist = abs(u - 0.5) * 2.0
            let idx = min(15, max(0, Int(dist * 15.0)))
            let fft = Double(smoothBins[idx])
            let w1 = 0.5 + 0.5 * sin(u * .pi * 7.5 + t * 5.6)
            let yPt: CGFloat
            if subMode < 0.5 {
                yPt = CGFloat((1.2 + (1.6 + 4.0 * fft) * (0.5 + 0.5 * w1)) * env)
            } else if subMode < 1.5 {
                let comet = 0.5 + 0.44 * sin(t * 4.4)
                let dx = u - comet
                yPt = CGFloat((1.4 + 3.2 * exp(-dx * dx * 38.0)) * env)
            } else {
                let rip = 0.5 + 0.5 * sin(dist * 26.0 - t * 6.4)
                yPt = CGFloat((1.4 + 2.8 * rip) * env)
            }
            path.addLine(to: CGPoint(x: x, y: min(h * 0.38, yPt)))
        }
        path.addLine(to: CGPoint(x: w, y: 0))
        path.closeSubpath()

        let col: BarRGBA = subMode < 0.5 ? .violet : (subMode < 1.5 ? .amber : .green)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: 0.42 * alpha)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(red: min(1, col.r + 0.3), green: min(1, col.g + 0.3), blue: min(1, col.b + 0.3), alpha: 0.92 * alpha)
        ctx.setLineWidth(1.2)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawFallbackAurora(
        in ctx: CGContext,
        width w: CGFloat,
        height h: CGFloat,
        time t: Double,
        subMode: Float,
        spanMin: CGFloat,
        spanMax: CGFloat
    ) {
        let fade = CGFloat(auroraFade)
        guard fade > 0.001 else { return }

        let x0 = spanMin * w
        let spanW = max(1.0, (spanMax - spanMin) * w)

        ctx.saveGState()
        ctx.clip(to: CGRect(x: x0, y: 0, width: spanW, height: h))
        ctx.translateBy(x: x0, y: 0)
        ctx.setBlendMode(.plusLighter)

        if subMode < 0.5 {
            let breathe = 0.5 + 0.5 * sin(t * 3.0)
            let energy = Double(smoothEnergy)
            drawFallbackRibbon(in: ctx, w: spanW, h: h, t: t, color: BarRGBA(1.0, 0.18, 0.52), alpha: 0.95 * fade, freq: 3.6, speed: 5.2, phaseOff: 0.0, amp: CGFloat(3.4 + breathe * 1.4 + energy * Double(h) * 0.44), useBins: true)
            drawFallbackRibbon(in: ctx, w: spanW, h: h, t: t, color: BarRGBA(0.60, 0.28, 1.0), alpha: 0.88 * fade, freq: 4.8, speed: -4.1, phaseOff: 2.1, amp: CGFloat(2.7 + breathe * 1.1 + energy * Double(h) * 0.36), useBins: true)
            drawFallbackRibbon(in: ctx, w: spanW, h: h, t: t, color: BarRGBA(0.0, 0.90, 1.0), alpha: 0.84 * fade, freq: 6.2, speed: 6.4, phaseOff: 4.2, amp: CGFloat(2.2 + breathe * 0.9 + energy * Double(h) * 0.31), useBins: true)
        } else if subMode < 1.5 {
            let pos = 0.5 + 0.43 * sin(t * 4.2)
            let cx = CGFloat(pos) * spanW
            let comps: [CGFloat] = [
                1.0, 0.92, 0.65, 0.95 * fade,
                0.96, 0.60, 0.05, 0.45 * fade,
                0.96, 0.44, 0.04, 0.0
            ]
            let locs: [CGFloat] = [0.0, 0.45, 1.0]
            if let grad = CGGradient(colorSpace: srgbColorSpace, colorComponents: comps, locations: locs, count: 3) {
                ctx.saveGState()
                ctx.translateBy(x: cx, y: h * 0.5)
                ctx.scaleBy(x: (spanW * 0.22) / 12.0, y: 1.0)
                ctx.drawRadialGradient(grad, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 12, options: [])
                ctx.restoreGState()
            }
            drawFallbackRibbon(in: ctx, w: spanW, h: h, t: t, color: BarRGBA(1.0, 0.76, 0.16), alpha: 0.90 * fade, freq: 4.8, speed: 8.6, phaseOff: 0.0, amp: h * 0.25, useBins: false)
            drawFallbackRibbon(in: ctx, w: spanW, h: h, t: t, color: BarRGBA(0.96, 0.44, 0.04), alpha: 0.78 * fade, freq: 3.2, speed: -6.8, phaseOff: 1.8, amp: h * 0.21, useBins: false)
        } else {
            let pulse = 0.70 + 0.30 * sin(t * 3.8)
            drawFallbackRibbon(in: ctx, w: spanW, h: h, t: t, color: BarRGBA(0.13, 0.77, 0.37), alpha: 0.92 * fade, freq: 3.2, speed: 4.4, phaseOff: 0.0, amp: h * CGFloat(0.28 * pulse), useBins: false)
            drawFallbackRibbon(in: ctx, w: spanW, h: h, t: t, color: BarRGBA(0.08, 0.72, 0.66), alpha: 0.85 * fade, freq: 4.6, speed: -3.6, phaseOff: 2.2, amp: h * CGFloat(0.24 * pulse), useBins: false)
            drawFallbackRibbon(in: ctx, w: spanW, h: h, t: t, color: BarRGBA(0.24, 0.94, 0.74), alpha: 0.74 * fade, freq: 6.2, speed: 5.6, phaseOff: 4.0, amp: h * 0.18, useBins: false)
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

        ctx.addPath(path)
        ctx.setStrokeColor(red: color.r, green: color.g, blue: color.b, alpha: alpha * 0.24)
        ctx.setLineWidth(9.5)
        ctx.strokePath()

        ctx.addPath(path)
        ctx.setStrokeColor(red: color.r, green: color.g, blue: color.b, alpha: alpha * 0.54)
        ctx.setLineWidth(4.4)
        ctx.strokePath()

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

        // SubMode 5: Audio Output (pearly cyan expanding concentric acoustic waves from center)
        if subMode >= 4.5 {
            let phase = Double(max(0, uniforms.hudAccent.w))
            ctx.saveGState()
            ctx.setBlendMode(.plusLighter)
            for k in 0..<3 {
                let raw = phase * 0.82 + Double(k) * 0.3333
                let rp = raw - floor(raw)
                let ringAlpha = CGFloat(sin(.pi * rp)) * 0.72 * alpha
                let rx = max(8.0, CGFloat(rp) * w * 0.52)
                let ry = max(4.0, CGFloat(rp) * h * 0.48)
                ctx.setStrokeColor(red: 0.36, green: 0.90, blue: 1.0, alpha: ringAlpha)
                ctx.setLineWidth(2.0)
                ctx.strokeEllipse(in: CGRect(x: w * 0.5 - rx, y: h * 0.5 - ry, width: rx * 2.0, height: ry * 2.0))
            }
            ctx.restoreGState()
            return
        }

        // SubMode 4: Telemetry Peek (horizontal theme-tinted glass hairlines)
        if subMode >= 3.5 {
            let x0 = w * 0.04
            let spanW = w * 0.92
            ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: 0.07 * alpha)
            ctx.fill(CGRect(x: x0, y: 2.0, width: spanW, height: h - 4.0))
            ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: 0.55 * alpha)
            ctx.fill(CGRect(x: x0, y: 1.0, width: spanW, height: 1.0))
            ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: 0.42 * alpha)
            ctx.fill(CGRect(x: x0, y: h - 2.0, width: spanW, height: 1.0))
            return
        }

        // SubMode 3: Charging Wave (emerald sweeping liquid wave)
        if subMode >= 2.5 {
            let sweep = CGFloat(min(1.0, max(0.0, uniforms.hudAccent.w)))
            let headX = (-0.06 + sweep * 1.12) * w
            let comps: [CGFloat] = [
                0.78, 1.00, 0.90, 0.85 * alpha,
                0.13, 0.86, 0.46, 0.36 * alpha,
                0.02, 0.56, 0.32, 0.0
            ]
            let locs: [CGFloat] = [0.0, 0.32, 1.0]
            if let grad = CGGradient(colorSpace: srgbColorSpace, colorComponents: comps, locations: locs, count: 3) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: headX, y: h * 0.5),
                    end: CGPoint(x: headX - w * 0.34, y: h * 0.5),
                    options: []
                )
            }
            ctx.saveGState()
            ctx.setBlendMode(.plusLighter)
            drawFallbackRibbon(in: ctx, w: w, h: h, t: t, color: .green, alpha: 0.82 * alpha, freq: 3.4, speed: 6.2, phaseOff: 0.0, amp: h * 0.20, useBins: false)
            ctx.restoreGState()
            let fillW = min(w * level, max(0, headX))
            ctx.setFillColor(red: 0.13, green: 0.86, blue: 0.46, alpha: 0.92 * alpha)
            ctx.fill(CGRect(x: 0, y: 0.5, width: fillW, height: 2.0))
            return
        }

        // SubMode 2: Toast glow
        if subMode >= 1.5 {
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

        // SubMode 0 (Volume) & SubMode 1 (Brightness)
        let pulse: CGFloat = muted ? CGFloat(0.55 + 0.45 * sin(t * 6.5)) : 1.0
        let margin = w * 0.025
        let trackW = w - margin * 2.0
        let fillX = margin + trackW * level

        ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: 0.14 * alpha * pulse)
        ctx.fill(CGRect(x: margin, y: 1.5, width: trackW, height: 1.5))

        ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: 0.92 * alpha * pulse)
        ctx.fill(CGRect(x: margin, y: 1.5, width: max(0, fillX - margin), height: 2.0))

        let comps: [CGFloat] = [col.r, col.g, col.b, 0.55 * alpha * pulse, col.r, col.g, col.b, 0.0]
        let locs: [CGFloat] = [0.0, 1.0]
        if let grad = CGGradient(colorSpace: srgbColorSpace, colorComponents: comps, locations: locs, count: 2) {
            ctx.saveGState()
            ctx.translateBy(x: fillX, y: h * 0.5)
            ctx.scaleBy(x: 2.8, y: 1.0)
            ctx.drawRadialGradient(grad, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 22, options: [])
            ctx.restoreGState()
        }

        ctx.setFillColor(red: min(1, col.r + 0.4), green: min(1, col.g + 0.4), blue: min(1, col.b + 0.4), alpha: 0.95 * alpha * pulse)
        ctx.fill(CGRect(x: fillX - 1.0, y: 3.0, width: 2.0, height: h - 6.0))
    }

    // MARK: - Telemetry Measurement & Dynamic Zone Layout

    private func pinnedClockWidth(for state: BarRenderState) -> CGFloat {
        guard state.telemetryConfig.showClock, !state.hardware.timeString.isEmpty else { return 0 }
        let attr = NSAttributedString(string: state.hardware.timeString, attributes: [.font: hwClockFont])
        return max(42.0, ceil(attr.size().width) + 12.0)
    }

    private func measureTelemetryWidth(for state: BarRenderState) -> CGFloat {
        let key = TelemetryMeasureKey(
            hardware: state.hardware,
            config: state.telemetryConfig,
            useFahrenheit: state.useFahrenheit,
            theme: state.theme
        )
        if key == lastTelemetryMeasureKey {
            return cachedTelemetryWidth
        }
        lastTelemetryMeasureKey = key
        let (attr, _) = buildTelemetryAttributedString(
            hardware: state.hardware,
            config: state.telemetryConfig,
            useFahrenheit: state.useFahrenheit,
            theme: state.theme
        )
        let metricsW = attr.length > 0 ? ceil(attr.size().width) : 0
        let clockW = pinnedClockWidth(for: state)
        let sepW: CGFloat = (metricsW > 0 && clockW > 0) ? 10.0 : 0.0
        let w = metricsW + sepW + clockW
        cachedTelemetryWidth = w
        return w
    }

    private func computeBaseZones(for bounds: CGRect, state: BarRenderState) -> BaseZoneLayout {
        let w = bounds.width
        let h = bounds.height
        let scale = w / 1004.0

        let escW: CGFloat = state.needsVirtualEsc
            ? (w >= 600.0 ? 46.0 : max(32.0, round(46.0 * scale)))
            : 0.0
        let escZone: CGRect? = state.needsVirtualEsc
            ? CGRect(x: 0, y: 0, width: escW, height: h)
            : nil

        let leftW: CGFloat
        if state.needsVirtualEsc {
            leftW = (abs(w - 1004.0) < 1.5) ? 286.0 : round(286.0 * scale)
        } else {
            leftW = (abs(w - 1004.0) < 1.5) ? 320.0 : round(320.0 * scale)
        }
        let leftZone = CGRect(x: escW, y: 0, width: min(leftW, max(0, w - escW)), height: h)

        let instrumentReservedW: CGFloat = state.showInstrumentButton ? 28.0 : 0.0
        let instrumentButtonRect: CGRect? = state.showInstrumentButton
            ? CGRect(x: max(0, w - 28.0), y: 0, width: min(26.0, max(0, w - 2.0)), height: h)
            : nil

        let rightZoneEnd = max(leftZone.maxX + 8.0, w - instrumentReservedW)
        let measuredTelemetryW = measureTelemetryWidth(for: state)
        let maxRightW = round((w - instrumentReservedW) * 0.36)
        let rightW: CGFloat
        if measuredTelemetryW > 0 {
            let minRightW = min(96.0, (w - instrumentReservedW) * 0.14)
            rightW = min(maxRightW, max(minRightW, ceil(measuredTelemetryW + 18.0)))
        } else {
            rightW = min(maxRightW, 48.0)
        }
        let rightOriginX = max(leftZone.maxX + 8.0, rightZoneEnd - rightW)
        let rightZone = CGRect(x: rightOriginX, y: 0, width: max(0, rightZoneEnd - rightOriginX), height: h)

        let micGuardRect: CGRect?
        if state.hardware.micInUseByApp {
            let micW: CGFloat = 58.0
            let micX = max(leftZone.maxX + 6.0, rightZone.minX - micW - 6.0)
            micGuardRect = CGRect(x: micX, y: 0, width: min(micW, max(0, rightZone.minX - micX - 2.0)), height: h)
        } else {
            micGuardRect = nil
        }

        let rawCenterStart = leftZone.maxX + 8.0
        let rawCenterEnd = (micGuardRect?.minX ?? rightZone.minX) - 8.0

        let edgeHandyBadgeRect: CGRect?
        let centerStart: CGFloat
        if isEdgeWaveActive(state) {
            let badgeW: CGFloat = min(76.0, max(0, rawCenterEnd - rawCenterStart))
            edgeHandyBadgeRect = CGRect(x: rawCenterStart, y: 0, width: badgeW, height: h)
            centerStart = rawCenterStart + badgeW + 6.0
        } else {
            edgeHandyBadgeRect = nil
            centerStart = rawCenterStart
        }

        let centerZone = CGRect(
            x: centerStart,
            y: 0,
            width: max(0, rawCenterEnd - centerStart),
            height: h
        )

        return BaseZoneLayout(
            escZone: escZone,
            leftZone: leftZone,
            edgeHandyBadgeRect: edgeHandyBadgeRect,
            centerZone: centerZone,
            micGuardRect: micGuardRect,
            rightZone: rightZone,
            instrumentButtonRect: instrumentButtonRect,
            modifierTagWidth: min(82.0, max(64.0, round(78.0 * scale)))
        )
    }

    private func computeInstrumentLayout(
        for bounds: CGRect,
        kind: InstrumentKind,
        baseOctave: Int,
        clockReservedWidth: CGFloat = 0.0
    ) -> InstrumentLayout {
        let w = bounds.width
        let h = bounds.height
        let clampedOctave = max(2, min(6, baseOctave))
        let tbScale: CGFloat = w >= 560.0 ? 1.0 : max(0.55, w / 560.0)

        let exitW = round(22.0 * tbScale)
        let pillW = round(20.0 * tbScale)
        let exitRect = CGRect(x: 0, y: 0, width: exitW, height: h)

        let kinds: [InstrumentKind] = [.piano, .drums, .guitar, .theremin, .dj]
        var switcherPills: [InstrumentSwitcherPill] = []
        switcherPills.reserveCapacity(5)
        for (idx, k) in kinds.enumerated() {
            let x = exitRect.maxX + CGFloat(idx) * pillW
            switcherPills.append(InstrumentSwitcherPill(
                kind: k,
                rect: CGRect(x: x, y: 0, width: pillW, height: h)
            ))
        }
        let pillsEndX = switcherPills.last?.rect.maxX ?? exitRect.maxX

        let gap2 = round(2.0 * tbScale)
        let gap4 = round(4.0 * tbScale)

        let jamSyncW = round(62.0 * tbScale)
        let jamSyncRect = CGRect(x: pillsEndX + gap2, y: 0, width: jamSyncW, height: h)

        let autoTuneW = round(24.0 * tbScale)
        let autoTuneRect = CGRect(x: jamSyncRect.maxX + gap2, y: 0, width: autoTuneW, height: h)

        let toneW = round(32.0 * tbScale)
        let toneRect = CGRect(x: autoTuneRect.maxX + gap2, y: 0, width: toneW, height: h)

        let octDownRect: CGRect?
        let octUpRect: CGRect?
        let toolbarEndX: CGFloat

        if kind == .piano {
            let octW = round(16.0 * tbScale)
            let down = CGRect(x: toneRect.maxX, y: 0, width: octW, height: h)
            let up = CGRect(x: down.maxX, y: 0, width: octW, height: h)
            octDownRect = down
            octUpRect = up
            toolbarEndX = up.maxX
        } else {
            octDownRect = nil
            octUpRect = nil
            toolbarEndX = toneRect.maxX
        }

        let effectiveClockW: CGFloat = (clockReservedWidth > 8.0 && w >= 480.0) ? clockReservedWidth : 0.0
        let clockRect: CGRect? = effectiveClockW > 0
            ? CGRect(x: w - effectiveClockW - 2.0, y: 0, width: effectiveClockW, height: h)
            : nil

        let surfaceMinX = toolbarEndX + gap4
        let rightLimit = clockRect.map { $0.minX - gap4 } ?? (w - 4.0)
        let surfaceMaxX = max(surfaceMinX + 48.0, rightLimit)
        let surfaceW = surfaceMaxX - surfaceMinX
        let surfaceRect = CGRect(x: surfaceMinX, y: 0, width: surfaceW, height: h)

        var whiteKeys: [PianoKeyGeometry] = []
        var blackKeys: [PianoKeyGeometry] = []
        var drumPads: [InstrumentPadGeometry] = []
        var guitarFrets: [InstrumentPadGeometry] = []
        var djPads: [InstrumentPadGeometry] = []

        let surfaceHitMaxX = clockRect != nil ? surfaceMaxX : (w + 0.5)

        switch kind {
        case .piano:
            let whiteW = surfaceW / 14.0
            let whiteOffsets = [0, 2, 4, 5, 7, 9, 11, 12, 14, 16, 17, 19, 21, 23]
            let whiteMinY: CGFloat = 1.0
            let whiteMaxY: CGFloat = max(whiteMinY + 4.0, h - 0.5)

            whiteKeys.reserveCapacity(14)
            for (idx, offset) in whiteOffsets.enumerated() {
                let x = surfaceMinX + CGFloat(idx) * whiteW
                let rootLabel: String?
                if idx == 0 {
                    rootLabel = "C\(clampedOctave)"
                } else if idx == 7 {
                    rootLabel = "C\(clampedOctave + 1)"
                } else {
                    rootLabel = nil
                }
                let hitW = (idx == 13) ? max(whiteW, surfaceHitMaxX - x) : whiteW
                whiteKeys.append(PianoKeyGeometry(
                    semitoneOffset: offset,
                    isBlack: false,
                    rect: CGRect(x: x, y: whiteMinY, width: whiteW, height: whiteMaxY - whiteMinY),
                    hitRect: CGRect(x: x, y: 0, width: hitW, height: h + 0.5),
                    rootLabel: rootLabel
                ))
            }

            // 10 black keys straddling white key boundaries in the upper ~62% of the strip (y = 11.5 .. 29.5 on 30pt height)
            let blackSpecs: [(offset: Int, boundary: Int)] = [
                (1, 1), (3, 2), (6, 4), (8, 5), (10, 6),
                (13, 8), (15, 9), (18, 11), (20, 12), (22, 13)
            ]
            let blackW = whiteW * 0.62
            let blackMinY = h * (11.5 / 30.0)
            let blackMaxY = max(blackMinY + 4.0, h - 0.5)

            blackKeys.reserveCapacity(10)
            for spec in blackSpecs {
                let cx = surfaceMinX + CGFloat(spec.boundary) * whiteW
                let x = cx - blackW * 0.5
                blackKeys.append(PianoKeyGeometry(
                    semitoneOffset: spec.offset,
                    isBlack: true,
                    rect: CGRect(x: x, y: blackMinY, width: blackW, height: blackMaxY - blackMinY),
                    hitRect: CGRect(x: x, y: blackMinY, width: blackW, height: max(4.0, h - blackMinY + 0.5)),
                    rootLabel: nil
                ))
            }

        case .drums:
            let padW = surfaceW / 8.0
            drumPads.reserveCapacity(8)
            for idx in 0..<8 {
                let x = surfaceMinX + CGFloat(idx) * padW
                let drawRect = CGRect(
                    x: x + 2.0,
                    y: 2.0,
                    width: max(6.0, padW - 4.0),
                    height: max(6.0, h - 4.0)
                )
                let hitW = (idx == 7) ? max(padW, surfaceHitMaxX - x) : padW
                drumPads.append(InstrumentPadGeometry(
                    index: idx,
                    rect: drawRect,
                    hitRect: CGRect(x: x, y: 0, width: hitW, height: h + 0.5)
                ))
            }

        case .guitar:
            let fretW = surfaceW / 12.0
            guitarFrets.reserveCapacity(12)
            for idx in 0..<12 {
                let x = surfaceMinX + CGFloat(idx) * fretW
                let drawRect = CGRect(
                    x: x,
                    y: 1.5,
                    width: fretW,
                    height: max(6.0, h - 3.0)
                )
                let hitW = (idx == 11) ? max(fretW, surfaceHitMaxX - x) : fretW
                guitarFrets.append(InstrumentPadGeometry(
                    index: idx,
                    rect: drawRect,
                    hitRect: CGRect(x: x, y: 0, width: hitW, height: h + 0.5)
                ))
            }

        case .theremin:
            break

        case .dj:
            let padW = surfaceW / 8.0
            djPads.reserveCapacity(8)
            for idx in 0..<8 {
                let x = surfaceMinX + CGFloat(idx) * padW
                let drawRect = CGRect(
                    x: x + 2.0,
                    y: 2.0,
                    width: max(6.0, padW - 4.0),
                    height: max(6.0, h - 4.0)
                )
                let hitW = (idx == 7) ? max(padW, surfaceHitMaxX - x) : padW
                djPads.append(InstrumentPadGeometry(
                    index: idx,
                    rect: drawRect,
                    hitRect: CGRect(x: x, y: 0, width: hitW, height: h + 0.5)
                ))
            }
        }

        return InstrumentLayout(
            exitRect: exitRect,
            switcherPills: switcherPills,
            jamSyncRect: jamSyncRect,
            autoTuneRect: autoTuneRect,
            toneRect: toneRect,
            octDownRect: octDownRect,
            octUpRect: octUpRect,
            toolbarEndX: toolbarEndX,
            surfaceMinX: surfaceMinX,
            surfaceMaxX: surfaceMaxX,
            surfaceRect: surfaceRect,
            clockRect: clockRect,
            whiteKeys: whiteKeys,
            blackKeys: blackKeys,
            drumPads: drumPads,
            guitarFrets: guitarFrets,
            djPads: djPads
        )
    }

    private func computeHandySplitLayout(for bounds: CGRect) -> HandySplitLayout {
        let w = bounds.width
        let h = bounds.height
        let leftEnd = round(w * 0.22)
        let rightStart = round(w * 0.78)
        let cancelW = min(44.0, max(30.0, round(leftEnd * 0.22)))
        let doneW = min(84.0, max(54.0, round((w - rightStart) * 0.40)))

        return HandySplitLayout(
            cancelRect: CGRect(x: 0, y: 0, width: cancelW, height: h),
            styleRect: CGRect(x: cancelW, y: 0, width: max(0, leftEnd - cancelW), height: h),
            islandRect: CGRect(x: leftEnd, y: 0, width: max(0, rightStart - leftEnd), height: h),
            presetRect: CGRect(x: rightStart, y: 0, width: max(0, (w - doneW) - rightStart), height: h),
            doneRect: CGRect(x: w - doneW, y: 0, width: doneW, height: h)
        )
    }

    private func computeHandyFullLayout(for bounds: CGRect) -> HandyFullLayout {
        let w = bounds.width
        let h = bounds.height
        let cancelW: CGFloat = 42.0
        let badgeW: CGFloat = min(156.0, w * 0.18)
        let doneW: CGFloat = 48.0
        let styleW: CGFloat = 70.0
        let partialStart = cancelW + badgeW + 6.0
        let partialEnd = w - doneW - styleW - 8.0

        return HandyFullLayout(
            cancelRect: CGRect(x: 0, y: 0, width: cancelW, height: h),
            badgeRect: CGRect(x: cancelW, y: 0, width: badgeW, height: h),
            partialRect: CGRect(x: partialStart, y: 0, width: max(0, partialEnd - partialStart), height: h),
            styleRect: CGRect(x: w - doneW - styleW, y: 0, width: styleW, height: h),
            doneRect: CGRect(x: w - doneW, y: 0, width: doneW, height: h)
        )
    }

    private func computePostActionLayout(in centerZone: CGRect) -> PostActionLayout {
        let h = centerZone.height
        let copyW: CGFloat = 34.0
        let undoW: CGFloat = 62.0
        let copyRect = CGRect(x: centerZone.maxX - copyW, y: 0, width: copyW, height: h)
        let undoRect = CGRect(x: copyRect.minX - 4.0 - undoW, y: 0, width: undoW, height: h)
        let previewRect = CGRect(
            x: centerZone.minX,
            y: 0,
            width: max(0, undoRect.minX - 6.0 - centerZone.minX),
            height: h
        )
        return PostActionLayout(previewRect: previewRect, undoRect: undoRect, copyRect: copyRect)
    }

    private func computeAppRects(in leftZone: CGRect, count: Int) -> [CGRect] {
        guard count > 0, leftZone.width > 12 else { return [] }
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

    private func computeModifierSlotRects(
        in bounds: CGRect,
        tagWidth: CGFloat,
        count: Int,
        clockReservedWidth: CGFloat = 0.0
    ) -> [CGRect] {
        guard count > 0 else { return [] }
        let startX = tagWidth + 4.0
        let rightReserve = clockReservedWidth > 8.0 ? (clockReservedWidth + 8.0) : 6.0
        let usableW = max(1.0, bounds.width - startX - rightReserve)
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
        case .ctrl: return state.ctrlSlots
        case .fn:   return state.fnSlots.isEmpty ? state.ctrlSlots : state.fnSlots
        case .cmd:  return state.cmdSlots
        case .opt:  return state.optSlots
        case .base: return []
        }
    }

    // MARK: - Center Zone Priority Resolution (6-Level Clean Stack)

    private func resolveCenterWidget(state: BarRenderState, notifVisible: Bool) -> (CenterWidgetRenderKey, CenterHitKind) {
        // 1. Handy Post-Dictation Strip (5.5s after dictation finishes)
        if isPostActionVisible(state), let post = state.handy.postAction {
            return (.postAction(preview: post.preview), .postAction)
        }

        // 2. Notification
        if notifVisible, let n = state.notification {
            let key = NotificationRenderKey(app: n.app, title: n.title, unread: n.unread, accentHex: n.accentHex)
            return (.notification(key), .notification(app: n.app))
        }

        // 3. Active V3 / AI Agent Radar
        if let agent = state.agent, agent.state != .idle {
            let key = AgentRenderKey(
                source: agent.source,
                name: agent.name,
                state: agent.state,
                detail: agent.detail,
                activeCount: agent.activeCount,
                accentHex: agent.accentHex
            )
            return (.agent(key), .agent(source: agent.source))
        }

        // 4. Media Widget
        if !state.media.title.isEmpty {
            let clampedProg = min(1.0, max(0.0, state.media.progress))
            let key = MediaRenderKey(
                title: state.media.title,
                artist: state.media.artist,
                isPlaying: state.media.isPlaying,
                quantizedProgress: Int(round(clampedProg * 340.0))
            )
            return (.media(key), .media)
        }

        // 5. Progress Label
        if let p = state.progress, !p.label.isEmpty {
            let pct = Int(round(min(1.0, max(0.0, p.value)) * 100.0))
            let key = ProgressRenderKey(label: p.label, quantizedPct: pct, accentHex: p.accentHex)
            return (.progress(key), .progress)
        }

        // 6. Pure #000000 OLED black
        return (.none, .none)
    }

    // MARK: - Hit-Testing Cache Synchronization

    private func syncHitZonesIfNeeded(for state: BarRenderState, notifVisible: Bool) {
        let hudBlocking = isHUDActive(state)
        let demoBlocking = state.demoAuroraActive && state.handy.mode == .hidden
        let handyAuroraStyle: HandyDisplayStyle? = (state.handy.mode != .hidden && state.handy.displayStyle != .edge && !state.demoAuroraActive)
            ? state.handy.displayStyle
            : nil
        let instrumentActive = state.instrument.isActive && handyAuroraStyle == nil && !demoBlocking
        let edgeHandyActive = isEdgeWaveActive(state)
        let (_, centerHit) = resolveCenterWidget(state: state, notifVisible: notifVisible)
        let layout = computeBaseZones(for: currentBounds, state: state)
        let clockReserveW = pinnedClockWidth(for: state)

        let sig = HitLayoutSignature(
            widthPt: Int(round(currentBounds.width)),
            heightPt: Int(round(currentBounds.height)),
            hudBlocking: hudBlocking,
            demoAuroraBlocking: demoBlocking,
            handyAuroraStyle: handyAuroraStyle,
            instrumentActive: instrumentActive,
            instrumentKind: state.instrument.kind,
            instrumentBaseOctave: state.instrument.baseOctave,
            edgeHandyActive: edgeHandyActive,
            activeLayer: state.activeLayer,
            needsVirtualEsc: state.needsVirtualEsc,
            showInstrumentButton: state.showInstrumentButton,
            pinnedClockWidthPt: Int(round(clockReserveW)),
            apps: Array(state.apps.prefix(5)),
            centerHit: centerHit,
            micInUse: state.hardware.micInUseByApp,
            rightZoneWidthPt: Int(round(layout.rightZone.width)),
            ctrlSlotIDs: state.ctrlSlots.map(\.id),
            fnSlotIDs: state.fnSlots.map(\.id),
            cmdSlotIDs: state.cmdSlots.map(\.id),
            optSlotIDs: state.optSlots.map(\.id)
        )
        guard sig != lastHitLayoutSignature else { return }
        lastHitLayoutSignature = sig

        var zones: [StoredHitZone] = []

        // HUD or Demo Aurora blocks underlying touch targets
        if hudBlocking || demoBlocking {
            cachedHitZones = []
            return
        }

        // Handy .split or .full interactive controls
        if let style = handyAuroraStyle {
            switch style {
            case .split:
                let sl = computeHandySplitLayout(for: currentBounds)
                zones.append(StoredHitZone(rect: sl.cancelRect, target: .handyControl(action: "cancel")))
                zones.append(StoredHitZone(rect: sl.styleRect, target: .handyControl(action: "style")))
                zones.append(StoredHitZone(rect: sl.presetRect, target: .handyControl(action: "preset:next")))
                zones.append(StoredHitZone(rect: sl.doneRect, target: .handyControl(action: "stop")))
            case .full:
                let fl = computeHandyFullLayout(for: currentBounds)
                zones.append(StoredHitZone(rect: fl.cancelRect, target: .handyControl(action: "cancel")))
                zones.append(StoredHitZone(rect: fl.styleRect, target: .handyControl(action: "style")))
                zones.append(StoredHitZone(rect: fl.doneRect, target: .handyControl(action: "stop")))
            case .edge:
                break
            }
            cachedHitZones = zones
            return
        }

        // Full-Width Musical Instruments Mode: compact far-left toolbar + per-instrument OLED surface + pinned clock
        if instrumentActive {
            let kind = state.instrument.kind
            let baseOctave = max(2, min(6, state.instrument.baseOctave))
            let il = computeInstrumentLayout(
                for: currentBounds,
                kind: kind,
                baseOctave: baseOctave,
                clockReservedWidth: clockReserveW
            )

            zones.append(StoredHitZone(rect: il.exitRect, target: .instrumentExit))
            for pill in il.switcherPills {
                zones.append(StoredHitZone(rect: pill.rect, target: .instrumentSelect(pill.kind)))
            }
            zones.append(StoredHitZone(rect: il.jamSyncRect, target: .instrumentJamSyncToggle))
            zones.append(StoredHitZone(rect: il.autoTuneRect, target: .instrumentAutoTuneToggle))
            zones.append(StoredHitZone(rect: il.toneRect, target: .instrumentToneCycle))
            if let octDown = il.octDownRect {
                zones.append(StoredHitZone(rect: octDown, target: .instrumentOctaveDown))
            }
            if let octUp = il.octUpRect {
                zones.append(StoredHitZone(rect: octUp, target: .instrumentOctaveUp))
            }

            switch kind {
            case .piano:
                let baseMidi = (baseOctave + 1) * 12
                // Black keys MUST be checked before white keys so sharps/flats never misfire!
                for key in il.blackKeys {
                    zones.append(StoredHitZone(rect: key.hitRect, target: .pianoKey(midiNote: baseMidi + key.semitoneOffset)))
                }
                for key in il.whiteKeys {
                    zones.append(StoredHitZone(rect: key.hitRect, target: .pianoKey(midiNote: baseMidi + key.semitoneOffset)))
                }

            case .drums:
                for pad in il.drumPads {
                    zones.append(StoredHitZone(rect: pad.hitRect, target: .drumPad(index: pad.index)))
                }

            case .guitar:
                for fret in il.guitarFrets {
                    zones.append(StoredHitZone(rect: fret.hitRect, target: .guitarFret(index: fret.index)))
                }

            case .theremin:
                let hitRight = il.clockRect != nil ? il.surfaceMaxX : (currentBounds.width + 0.5)
                let hitRect = CGRect(
                    x: il.surfaceMinX,
                    y: 0,
                    width: max(1.0, hitRight - il.surfaceMinX),
                    height: currentBounds.height + 0.5
                )
                zones.append(StoredHitZone(
                    thereminHitRect: hitRect,
                    ribbonMinX: il.surfaceMinX,
                    ribbonMaxX: il.surfaceMaxX
                ))

            case .dj:
                for pad in il.djPads {
                    zones.append(StoredHitZone(rect: pad.hitRect, target: .djPad(index: pad.index)))
                }
            }

            cachedHitZones = zones
            return
        }

        // Modifier layers (.ctrl, .fn, .cmd, .opt)
        if state.activeLayer != .base {
            let slots = slotsForLayer(state.activeLayer, state: state)
            let rects = computeModifierSlotRects(
                in: currentBounds,
                tagWidth: layout.modifierTagWidth,
                count: slots.count,
                clockReservedWidth: clockReserveW
            )
            for (slot, rect) in zip(slots, rects) {
                zones.append(StoredHitZone(rect: rect, target: .actionSlot(id: slot.id)))
            }
            cachedHitZones = zones
            return
        }

        // Base Layer (and Handy .edge where base layer remains interactive!)
        if let escRect = layout.escZone {
            zones.append(StoredHitZone(rect: escRect, target: .virtualEsc))
        }

        let visibleApps = Array(state.apps.prefix(5))
        let appRects = computeAppRects(in: layout.leftZone, count: visibleApps.count)
        for (app, rect) in zip(visibleApps, appRects) {
            zones.append(StoredHitZone(rect: rect, target: .app(bundleId: app.bundleId)))
        }

        if let edgeRect = layout.edgeHandyBadgeRect, edgeRect.width > 10 {
            zones.append(StoredHitZone(rect: edgeRect, target: .handyControl(action: "cancel")))
        }

        if layout.centerZone.width > 12 {
            switch centerHit {
            case .postAction:
                let pl = computePostActionLayout(in: layout.centerZone)
                zones.append(StoredHitZone(rect: pl.undoRect, target: .handyControl(action: "undo")))
                zones.append(StoredHitZone(rect: pl.copyRect, target: .handyControl(action: "copy")))
            case .notification(let app):
                zones.append(StoredHitZone(rect: layout.centerZone, target: .notification(app: app)))
            case .agent(let source):
                zones.append(StoredHitZone(rect: layout.centerZone, target: .agent(source: source)))
            case .media:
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
            case .progress, .none:
                break
            }
        }

        if let micRect = layout.micGuardRect, micRect.width > 10 {
            zones.append(StoredHitZone(rect: micRect, target: .micGuardToggle))
        }

        if layout.rightZone.width > 10 {
            zones.append(StoredHitZone(rect: layout.rightZone, target: .telemetryPeek))
        }

        if let instBtn = layout.instrumentButtonRect, instBtn.width > 8 {
            let hitRect = CGRect(x: instBtn.minX, y: 0, width: max(instBtn.width, currentBounds.width - instBtn.minX), height: currentBounds.height)
            zones.append(StoredHitZone(rect: hitRect, target: .instrumentToggle))
        }

        cachedHitZones = zones
    }

    // MARK: - Dirty Key Generation & OLED Anti-Burn-In Drift

    private func computeAntiBurnInDriftHalfPx(freeze: Bool) -> Int {
        if freeze {
            return lastDriftHalfPx
        }
        // Subtle ±1.5 pt horizontal micro-drift over 120 seconds, quantized to 0.5pt (1 physical @2x pixel)
        let phase = CACurrentMediaTime() * (2.0 * .pi / 120.0)
        let driftPt = sin(phase) * 1.5
        let quantized = Int(round(driftPt * 2.0))
        lastDriftHalfPx = quantized
        return quantized
    }

    private func makeTextOverlayKey(
        state: BarRenderState,
        auroraCanvasActive: Bool,
        instrumentActive: Bool,
        edgeWaveActive: Bool,
        notifVisible: Bool,
        freezeDrift: Bool
    ) -> TextOverlayKey {
        let pxW = max(1, Int(round(currentBounds.width * backingScale)))
        let pxH = max(1, Int(round(currentBounds.height * backingScale)))

        if auroraCanvasActive {
            if state.demoAuroraActive && state.handy.mode == .hidden {
                return TextOverlayKey(
                    widthPx: pxW,
                    heightPx: pxH,
                    driftHalfPx: 0,
                    content: .auroraDemo(theme: state.theme)
                )
            }
            // Only redraws when discrete second ticks (1 Hz) or preset/mode/partialText changes -> 0 redraws on 59/60 frames!
            let elapsedSec = computeHandyElapsedSeconds(state.handy.startedAt)
            return TextOverlayKey(
                widthPx: pxW,
                heightPx: pxH,
                driftHalfPx: 0,
                content: .handyAurora(
                    mode: state.handy.mode,
                    style: state.handy.displayStyle,
                    elapsedSec: elapsedSec,
                    activePreset: state.handy.activePreset,
                    partialText: state.handy.partialText,
                    theme: state.theme
                )
            )
        }

        if instrumentActive {
            let inst = state.instrument
            let baseOctave = max(2, min(6, inst.baseOctave))
            let activeIndices: [Int]
            switch inst.kind {
            case .piano:
                let baseMidi = (baseOctave + 1) * 12
                activeIndices = inst.activeNotes
                    .filter { $0 >= baseMidi && $0 < baseMidi + 24 }
                    .sorted()
            case .drums:
                activeIndices = inst.activeDrumPads
                    .filter { $0 >= 0 && $0 < 8 }
                    .sorted()
            case .guitar:
                activeIndices = inst.activeGuitarFrets
                    .filter { $0 >= 0 && $0 < 12 }
                    .sorted()
            case .theremin:
                // Discrete play/idle flag ONLY -> 0 CoreGraphics redraws during 60 FPS XY laser glides!
                activeIndices = inst.thereminPoints.isEmpty ? [] : [1]
            case .dj:
                activeIndices = inst.activeDJPads
                    .filter { $0 >= 0 && $0 < 8 }
                    .sorted()
            }

            let jam = inst.jam
            let displayBPMInt = (jam.syncEnabled && jam.musicDetected) ? Int(round(jam.bpm)) : 0
            let clockText = state.telemetryConfig.showClock ? state.hardware.timeString : ""

            return TextOverlayKey(
                widthPx: pxW,
                heightPx: pxH,
                driftHalfPx: 0,
                content: .instrument(
                    kind: inst.kind,
                    baseOctave: baseOctave,
                    pianoPatch: inst.pianoPatch,
                    drumKit: inst.drumKit,
                    guitarTone: inst.guitarTone,
                    thereminTone: inst.thereminTone,
                    jamSyncEnabled: jam.syncEnabled,
                    jamAutoTuneEnabled: jam.autoTuneEnabled,
                    jamMusicDetected: jam.musicDetected,
                    jamBPMInt: displayBPMInt,
                    jamKeyRoot: ((jam.keyRoot % 12) + 12) % 12,
                    jamIsMinor: jam.isMinor,
                    activeIndices: activeIndices,
                    clockText: clockText,
                    theme: state.theme
                )
            )
        }

        let driftHalfPx = computeAntiBurnInDriftHalfPx(freeze: freezeDrift)

        if state.activeLayer != .base {
            let clockText = state.telemetryConfig.showClock ? state.hardware.timeString : ""
            return TextOverlayKey(
                widthPx: pxW,
                heightPx: pxH,
                driftHalfPx: driftHalfPx,
                content: .modifier(
                    layer: state.activeLayer,
                    theme: state.theme,
                    slots: slotsForLayer(state.activeLayer, state: state),
                    clockText: clockText
                )
            )
        }

        let edgeKey: EdgeHandyRenderKey? = edgeWaveActive
            ? EdgeHandyRenderKey(mode: state.handy.mode, elapsedSec: computeHandyElapsedSeconds(state.handy.startedAt))
            : nil
        let (centerKey, _) = resolveCenterWidget(state: state, notifVisible: notifVisible)

        return TextOverlayKey(
            widthPx: pxW,
            heightPx: pxH,
            driftHalfPx: driftHalfPx,
            content: .base(
                theme: state.theme,
                needsVirtualEsc: state.needsVirtualEsc,
                showInstrumentButton: state.showInstrumentButton,
                apps: Array(state.apps.prefix(5)),
                edgeHandy: edgeKey,
                center: centerKey,
                micInUse: state.hardware.micInUseByApp,
                micMuted: state.hardware.micMuted,
                hardware: state.hardware,
                telemetryConfig: state.telemetryConfig,
                useFahrenheit: state.useFahrenheit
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

    private func extractCGImage(from contents: Any?) -> CGImage? {
        guard let raw = contents else { return nil }
        guard CFGetTypeID(raw as CFTypeRef) == CGImage.typeID else { return nil }
        return (raw as! CGImage)
    }

    private func withAppKitContext(_ ctx: CGContext, _ body: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        body()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func redrawTextOverlay(
        state: BarRenderState,
        auroraCanvasActive: Bool,
        instrumentActive: Bool,
        edgeWaveActive: Bool,
        notifVisible: Bool,
        driftX: CGFloat
    ) {
        let pxW = max(1, Int(round(currentBounds.width * backingScale)))
        let pxH = max(1, Int(round(currentBounds.height * backingScale)))
        guard let ctx = makeBitmapContext(widthPx: pxW, heightPx: pxH) else { return }

        ctx.scaleBy(x: backingScale, y: backingScale)
        ctx.clear(CGRect(origin: .zero, size: currentBounds.size))

        withAppKitContext(ctx) {
            if auroraCanvasActive {
                if state.demoAuroraActive && state.handy.mode == .hidden {
                    drawAuroraDemoLabel(in: ctx, theme: state.theme)
                } else if state.handy.displayStyle == .split {
                    drawHandySplitOverlay(in: ctx, state: state)
                } else {
                    drawHandyFullOverlay(in: ctx, state: state)
                }
            } else if instrumentActive {
                drawInstrumentLayer(in: ctx, state: state)
            } else if state.activeLayer != .base {
                drawModifierLayer(in: ctx, state: state, driftX: driftX)
            } else {
                drawBaseLayer(
                    in: ctx,
                    state: state,
                    edgeWaveActive: edgeWaveActive,
                    notifVisible: notifVisible,
                    driftX: driftX
                )
            }
        }

        if let cgImage = ctx.makeImage() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            textLayer.contents = cgImage
            CATransaction.commit()
        }
    }

    // MARK: - Handy 2.0 & Aurora Overlays (.split / .full / Demo)

    private func handyModeStyle(_ mode: HandyMode) -> (label: String, shortTag: String, color: BarRGBA) {
        switch mode {
        case .recording:    return ("REC", "REC", .coral)
        case .transcribing: return ("TRANSCRIBING", "TRN", .amber)
        case .processing:   return ("PROCESSING", "PRO", .green)
        case .hidden:       return ("AURORA DEMO", "DEMO", .cyan)
        }
    }

    private func formatMMSS(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        let mins = clamped / 60
        let secs = clamped % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    private func drawAuroraDemoLabel(in ctx: CGContext, theme: BarTheme) {
        let accent = BarRGBA.themeAccent(for: theme)
        let midY = currentBounds.height * 0.5
        let dotX: CGFloat = 15.0
        let dotR: CGFloat = 3.0

        drawGlowingDot(in: ctx, center: CGPoint(x: dotX, y: midY), radius: dotR, color: accent)

        let shadow = makeLegibilityShadow(blur: 4.0, alpha: 0.85)
        let attr = NSAttributedString(string: "AURORA DEMO", attributes: [
            .font: auroraLabelFont,
            .foregroundColor: BarRGBA.crispWhite.withAlpha(0.86).nsColor,
            .kern: 1.2 as NSNumber,
            .shadow: shadow
        ])
        drawSingleLine(attr, in: CGRect(x: dotX + 9.0, y: 0, width: 150.0, height: currentBounds.height), alignment: .left)
    }

    private func drawHandySplitOverlay(in ctx: CGContext, state: BarRenderState) {
        let sl = computeHandySplitLayout(for: currentBounds)
        let h = currentBounds.height
        let midY = h * 0.5
        let themeCol = BarRGBA.themeAccent(for: state.theme)
        let info = handyModeStyle(state.handy.mode)
        let elapsed = formatMMSS(computeHandyElapsedSeconds(state.handy.startedAt))

        // 1. Left Wing [0..22%] on pure #000000 OLED black: [✕] Cancel | ● 00:12 + style switch cue
        let cancelAttr = NSAttributedString(string: "✕", attributes: [
            .font: NSFont.systemFont(ofSize: 12.0, weight: .semibold),
            .foregroundColor: BarRGBA.mutedText.nsColor
        ])
        drawSingleLine(cancelAttr, in: sl.cancelRect, alignment: .center)
        drawHairlineDivider(in: ctx, x: sl.cancelRect.maxX, height: h)

        // Glowing live status dot + MM:SS timer + subtle style toggle indicator
        let dotX = sl.styleRect.minX + 14.0
        drawGlowingDot(in: ctx, center: CGPoint(x: dotX, y: midY), radius: 2.8, color: info.color)

        let timerStr = NSMutableAttributedString()
        if state.handy.mode == .recording {
            timerStr.append(NSAttributedString(string: elapsed, attributes: [
                .font: handyTimerFont,
                .foregroundColor: BarRGBA.white.nsColor
            ]))
        } else {
            timerStr.append(NSAttributedString(string: info.shortTag, attributes: [
                .font: auroraLabelFont,
                .foregroundColor: info.color.nsColor,
                .kern: 0.6 as NSNumber
            ]))
            if state.handy.startedAt > 0 {
                timerStr.append(NSAttributedString(string: " \(elapsed)", attributes: [
                    .font: handyTimerFont,
                    .foregroundColor: BarRGBA.secondary.nsColor
                ]))
            }
        }
        timerStr.append(NSAttributedString(string: "  ◈", attributes: [
            .font: hwBadgeFont,
            .foregroundColor: BarRGBA.dimmed.nsColor
        ]))
        let timerTextRect = CGRect(
            x: dotX + 9.0,
            y: 0,
            width: max(20.0, sl.styleRect.maxX - (dotX + 12.0)),
            height: h
        )
        drawSingleLine(timerStr, in: timerTextRect, alignment: .left)

        // 2. Center Dynamic Island [22%..78%]: Partial speech text OR state badge over Metal Aurora
        let shadow = makeLegibilityShadow(blur: 6.0, alpha: 0.95)
        let trimmedPartial = state.handy.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPartial.isEmpty {
            let pad: CGFloat = 18.0
            let partialRect = CGRect(
                x: sl.islandRect.minX + pad,
                y: 0,
                width: max(24.0, sl.islandRect.width - pad * 2.0),
                height: h
            )
            drawHeadTruncatedLine(
                trimmedPartial,
                font: handyPartialFont,
                color: BarRGBA.white.nsColor,
                shadow: shadow,
                in: partialRect
            )
        } else if state.handy.mode == .transcribing || state.handy.mode == .processing {
            let statusAttr = NSAttributedString(string: info.label, attributes: [
                .font: auroraLabelFont,
                .foregroundColor: BarRGBA.crispWhite.withAlpha(0.90).nsColor,
                .kern: 1.4 as NSNumber,
                .shadow: shadow
            ])
            drawSingleLine(statusAttr, in: sl.islandRect, alignment: .center)
        }

        // 3. Right Wing [78%..100%] on pure #000000 OLED black: [Preset Chip] | [✓ Done]
        let presetName = state.handy.activePreset.isEmpty ? "Clean" : state.handy.activePreset
        let presetLabel = "\(presetName) ▾"
        let presetAttr = NSAttributedString(string: presetLabel, attributes: [
            .font: handyControlFont,
            .foregroundColor: BarRGBA.crispWhite.nsColor,
            .paragraphStyle: makeTruncatingParagraphStyle(alignment: .center)
        ])
        let chipW = min(sl.presetRect.width - 10.0, max(54.0, ceil(presetAttr.size().width) + 18.0))
        let chipH: CGFloat = 20.0
        let chipRect = CGRect(
            x: snapHalfPt(sl.presetRect.midX - chipW * 0.5),
            y: snapHalfPt((h - chipH) * 0.5),
            width: chipW,
            height: chipH
        )
        drawHairlineCapsule(in: ctx, rect: chipRect, accent: themeCol, fillAlpha: 0.08, strokeAlpha: 0.36)
        drawSingleLine(presetAttr, in: chipRect.insetBy(dx: 6.0, dy: 0), alignment: .center)

        drawHairlineDivider(in: ctx, x: sl.doneRect.minX, height: h)

        let doneGlow = NSShadow()
        doneGlow.shadowColor = BarRGBA.green.withAlpha(0.55).nsColor
        doneGlow.shadowBlurRadius = 4.5
        doneGlow.shadowOffset = .zero
        let doneAttr = NSAttributedString(string: "✓ Done", attributes: [
            .font: handyControlFont,
            .foregroundColor: BarRGBA.green.nsColor,
            .shadow: doneGlow
        ])
        drawSingleLine(doneAttr, in: sl.doneRect, alignment: .center)
    }

    private func drawHandyFullOverlay(in ctx: CGContext, state: BarRenderState) {
        let fl = computeHandyFullLayout(for: currentBounds)
        let h = currentBounds.height
        let midY = h * 0.5
        let info = handyModeStyle(state.handy.mode)
        let elapsed = formatMMSS(computeHandyElapsedSeconds(state.handy.startedAt))
        let shadow = makeLegibilityShadow(blur: 5.5, alpha: 0.92)

        // 1. Far-left [✕] cancel
        let cancelAttr = NSAttributedString(string: "✕", attributes: [
            .font: NSFont.systemFont(ofSize: 12.0, weight: .semibold),
            .foregroundColor: BarRGBA.crispWhite.withAlpha(0.84).nsColor,
            .shadow: shadow
        ])
        drawSingleLine(cancelAttr, in: fl.cancelRect, alignment: .center)

        // 2. State / Timer badge
        let dotX = fl.badgeRect.minX + 8.0
        drawGlowingDot(in: ctx, center: CGPoint(x: dotX, y: midY), radius: 2.8, color: info.color)

        let badgeStr = NSMutableAttributedString()
        badgeStr.append(NSAttributedString(string: info.label, attributes: [
            .font: auroraLabelFont,
            .foregroundColor: BarRGBA.crispWhite.withAlpha(0.88).nsColor,
            .kern: 1.0 as NSNumber,
            .shadow: shadow
        ]))
        if state.handy.mode == .recording && state.handy.startedAt > 0 {
            badgeStr.append(NSAttributedString(string: "  \(elapsed)", attributes: [
                .font: handyTimerFont,
                .foregroundColor: BarRGBA.white.nsColor,
                .shadow: shadow
            ]))
        }
        drawSingleLine(
            badgeStr,
            in: CGRect(x: dotX + 9.0, y: 0, width: max(20.0, fl.badgeRect.maxX - (dotX + 10.0)), height: h),
            alignment: .left
        )

        // 3. Optional center partial speech text
        let trimmedPartial = state.handy.partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPartial.isEmpty && fl.partialRect.width > 40.0 {
            drawHeadTruncatedLine(
                trimmedPartial,
                font: handyPartialFont,
                color: BarRGBA.white.nsColor,
                shadow: shadow,
                in: fl.partialRect
            )
        }

        // 4. Right edge style toggle chip (◈ Full)
        let styleAttr = NSAttributedString(string: "◈ Full", attributes: [
            .font: hwBadgeFont,
            .foregroundColor: BarRGBA.secondary.withAlpha(0.90).nsColor,
            .shadow: shadow
        ])
        drawSingleLine(styleAttr, in: fl.styleRect, alignment: .center)

        // 5. Far-right [✓] stop
        let doneAttr = NSAttributedString(string: "✓", attributes: [
            .font: NSFont.systemFont(ofSize: 13.5, weight: .bold),
            .foregroundColor: BarRGBA.green.nsColor,
            .shadow: shadow
        ])
        drawSingleLine(doneAttr, in: fl.doneRect, alignment: .center)
    }

    // MARK: - Full-Width Musical Instruments Mode UI (Toolbar + Piano / Drums / Guitar / Theremin / DJ)

    private func drawInstrumentLayer(in ctx: CGContext, state: BarRenderState) {
        let inst = state.instrument
        let jam = inst.jam
        let baseOctave = max(2, min(6, inst.baseOctave))
        let clockReserveW = pinnedClockWidth(for: state)
        let il = computeInstrumentLayout(
            for: currentBounds,
            kind: inst.kind,
            baseOctave: baseOctave,
            clockReservedWidth: clockReserveW
        )
        let h = currentBounds.height
        let themeCol = BarRGBA.themeAccent(for: state.theme)

        // 1. Far-left compact selector toolbar
        // [✕] Exit Instrument Mode (0..22pt, coral-tinted)
        let exitShadow = NSShadow()
        exitShadow.shadowColor = BarRGBA(1.0, 0.34, 0.42, 0.45).nsColor
        exitShadow.shadowBlurRadius = 3.5
        exitShadow.shadowOffset = .zero
        let exitAttr = NSAttributedString(string: "✕", attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: BarRGBA(1.0, 0.46, 0.52).nsColor,
            .shadow: exitShadow
        ])
        drawSingleLine(exitAttr, in: il.exitRect, alignment: .center)
        drawHairlineDivider(in: ctx, x: il.exitRect.maxX, height: h)

        // 5 direct instrument switcher pills (22..122pt, 20pt each: Piano, Drums, Guitar, Theremin, DJ)
        for pill in il.switcherPills {
            let isSelected = (pill.kind == inst.kind)
            drawInstrumentMiniIcon(
                in: ctx,
                kind: pill.kind,
                rect: pill.rect,
                isActive: isSelected,
                themeAccent: themeCol
            )
            if isSelected {
                let lineW = max(9.0, pill.rect.width - 7.0)
                let lineX = snapHalfPt(pill.rect.midX - lineW * 0.5)
                ctx.saveGState()
                ctx.setShadow(offset: .zero, blur: 4.0, color: themeCol.withAlpha(0.80).nsColor.cgColor)
                ctx.setFillColor(red: themeCol.r, green: themeCol.g, blue: themeCol.b, alpha: 0.98)
                ctx.addPath(CGPath(
                    roundedRect: CGRect(x: lineX, y: 2.5, width: lineW, height: 1.5),
                    cornerWidth: 0.75,
                    cornerHeight: 0.75,
                    transform: nil
                ))
                ctx.fillPath()
                ctx.restoreGState()
            }
        }
        if let lastPill = il.switcherPills.last {
            drawHairlineDivider(in: ctx, x: lastPill.rect.maxX + 1.0, height: h)
        }

        let chipH: CGFloat = 18.0

        // Live Jam Sync pill (124..186pt): "128·Am" (emerald), "SYNC·Am" (cyan), or "SYNC" (dimmed)
        let syncChipRect = CGRect(
            x: snapHalfPt(il.jamSyncRect.minX + 0.5),
            y: snapHalfPt((h - chipH) * 0.5),
            width: max(20.0, il.jamSyncRect.width - 1.0),
            height: chipH
        )
        if jam.syncEnabled && jam.musicDetected {
            drawHairlineCapsule(in: ctx, rect: syncChipRect, accent: .green, fillAlpha: 0.16, strokeAlpha: 0.68)
            drawGlowingDot(
                in: ctx,
                center: CGPoint(x: snapHalfPt(syncChipRect.minX + 5.5), y: syncChipRect.midY),
                radius: 2.0,
                color: .green
            )
            let bpmInt = Int(round(jam.bpm))
            let syncPStyle = makeTruncatingParagraphStyle(alignment: .center)
            let syncStr = NSMutableAttributedString()
            syncStr.append(NSAttributedString(string: "\(bpmInt)", attributes: [
                .font: jamSyncFont,
                .foregroundColor: BarRGBA.white.nsColor,
                .paragraphStyle: syncPStyle
            ]))
            syncStr.append(NSAttributedString(string: "·", attributes: [
                .font: jamSyncFont,
                .foregroundColor: BarRGBA.green.withAlpha(0.75).nsColor,
                .paragraphStyle: syncPStyle
            ]))
            syncStr.append(NSAttributedString(string: jam.keyDisplayName, attributes: [
                .font: jamSyncFont,
                .foregroundColor: BarRGBA(0.38, 0.98, 0.60).nsColor,
                .paragraphStyle: syncPStyle
            ]))
            let textRect = CGRect(
                x: syncChipRect.minX + 9.5,
                y: syncChipRect.minY,
                width: max(8.0, syncChipRect.width - 11.5),
                height: syncChipRect.height
            )
            drawSingleLine(syncStr, in: textRect, alignment: .center)
        } else if jam.syncEnabled {
            drawHairlineCapsule(in: ctx, rect: syncChipRect, accent: .cyan, fillAlpha: 0.10, strokeAlpha: 0.46)
            drawGlowingDot(
                in: ctx,
                center: CGPoint(x: snapHalfPt(syncChipRect.minX + 5.5), y: syncChipRect.midY),
                radius: 1.9,
                color: .cyan
            )
            let syncPStyle = makeTruncatingParagraphStyle(alignment: .center)
            let syncStr = NSMutableAttributedString()
            syncStr.append(NSAttributedString(string: "SYNC", attributes: [
                .font: jamSyncFont,
                .foregroundColor: BarRGBA.cyan.nsColor,
                .paragraphStyle: syncPStyle
            ]))
            syncStr.append(NSAttributedString(string: "·", attributes: [
                .font: jamSyncFont,
                .foregroundColor: BarRGBA.cyan.withAlpha(0.65).nsColor,
                .paragraphStyle: syncPStyle
            ]))
            syncStr.append(NSAttributedString(string: jam.keyDisplayName, attributes: [
                .font: jamSyncFont,
                .foregroundColor: BarRGBA.crispWhite.nsColor,
                .paragraphStyle: syncPStyle
            ]))
            let textRect = CGRect(
                x: syncChipRect.minX + 9.5,
                y: syncChipRect.minY,
                width: max(8.0, syncChipRect.width - 11.5),
                height: syncChipRect.height
            )
            drawSingleLine(syncStr, in: textRect, alignment: .center)
        } else {
            drawHairlineCapsule(in: ctx, rect: syncChipRect, accent: .separator, fillAlpha: 0.05, strokeAlpha: 0.34)
            let offAttr = NSAttributedString(string: "SYNC", attributes: [
                .font: jamSyncFont,
                .foregroundColor: BarRGBA.dimmed.nsColor
            ])
            drawSingleLine(offAttr, in: syncChipRect, alignment: .center)
        }

        // Autotune pill (188..212pt): glowing violet/cyan "AT" badge when ON, dimmed when OFF
        let atChipRect = CGRect(
            x: snapHalfPt(il.autoTuneRect.minX + 0.5),
            y: snapHalfPt((h - chipH) * 0.5),
            width: max(14.0, il.autoTuneRect.width - 1.0),
            height: chipH
        )
        if jam.autoTuneEnabled {
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 4.0, color: BarRGBA.violet.withAlpha(0.65).nsColor.cgColor)
            drawHairlineCapsule(in: ctx, rect: atChipRect, accent: .violet, fillAlpha: 0.22, strokeAlpha: 0.78)
            ctx.restoreGState()

            let atGlow = NSShadow()
            atGlow.shadowColor = BarRGBA.cyan.withAlpha(0.70).nsColor
            atGlow.shadowBlurRadius = 3.5
            atGlow.shadowOffset = .zero
            let atAttr = NSAttributedString(string: "AT", attributes: [
                .font: autoTuneFont,
                .foregroundColor: BarRGBA(0.76, 0.96, 1.00).nsColor,
                .kern: 0.3 as NSNumber,
                .shadow: atGlow
            ])
            drawSingleLine(atAttr, in: atChipRect, alignment: .center)
        } else {
            drawHairlineCapsule(in: ctx, rect: atChipRect, accent: .separator, fillAlpha: 0.04, strokeAlpha: 0.28)
            let atAttr = NSAttributedString(string: "AT", attributes: [
                .font: autoTuneFont,
                .foregroundColor: BarRGBA.dimmed.nsColor,
                .kern: 0.3 as NSNumber
            ])
            drawSingleLine(atAttr, in: atChipRect, alignment: .center)
        }

        // Tone / Kit / Key cycle chip (214..246pt: EP/SYN/8B | 808/909 | ACU/BASS | PAD/LEAD | Am)
        let toneChipRect = CGRect(
            x: snapHalfPt(il.toneRect.minX + 0.5),
            y: snapHalfPt((h - chipH) * 0.5),
            width: max(16.0, il.toneRect.width - 1.0),
            height: chipH
        )
        drawHairlineCapsule(in: ctx, rect: toneChipRect, accent: themeCol, fillAlpha: 0.10, strokeAlpha: 0.44)
        let toneAttr = NSAttributedString(string: inst.activeToneShortLabel, attributes: [
            .font: pianoPatchFont,
            .foregroundColor: themeCol.nsColor
        ])
        drawSingleLine(toneAttr, in: toneChipRect, alignment: .center)

        // Piano-specific subtle Octave Shift controls ([−][+], 246..278pt)
        if let octDown = il.octDownRect, let octUp = il.octUpRect {
            let downColor: BarRGBA = baseOctave > 2 ? .secondary : .separator
            let downAttr = NSAttributedString(string: "−", attributes: [
                .font: NSFont.systemFont(ofSize: 12.0, weight: .medium),
                .foregroundColor: downColor.nsColor
            ])
            drawSingleLine(downAttr, in: octDown, alignment: .center)

            let upColor: BarRGBA = baseOctave < 6 ? .secondary : .separator
            let upAttr = NSAttributedString(string: "+", attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: upColor.nsColor
            ])
            drawSingleLine(upAttr, in: octUp, alignment: .center)
        }

        // Subtle toolbar separator hairline before playing surface
        drawHairlineDivider(in: ctx, x: il.toolbarEndX + 2.0, height: h)

        // 2. Active Instrument Playing Surface
        switch inst.kind {
        case .piano:
            drawPianoSurface(in: ctx, layout: il, state: state, baseOctave: baseOctave)
        case .drums:
            drawDrumsSurface(in: ctx, layout: il, state: state)
        case .guitar:
            drawGuitarSurface(in: ctx, layout: il, state: state)
        case .theremin:
            drawThereminSurface(in: ctx, layout: il, state: state)
        case .dj:
            drawDJSurface(in: ctx, layout: il, state: state)
        }

        // 3. Always-visible pinned far-right clock (separated cleanly from playing surface)
        if let clockRect = il.clockRect, !state.hardware.timeString.isEmpty {
            drawHairlineDivider(in: ctx, x: clockRect.minX - 1.5, height: h)
            drawPinnedClock(
                in: ctx,
                timeString: state.hardware.timeString,
                rect: clockRect,
                theme: state.theme,
                driftX: 0
            )
        }
    }

    private func drawInstrumentMiniIcon(
        in ctx: CGContext,
        kind: InstrumentKind,
        rect: CGRect,
        isActive: Bool,
        themeAccent: BarRGBA
    ) {
        let cx = snapHalfPt(rect.midX)
        let cy = snapHalfPt(rect.midY + (isActive ? 1.0 : 0.0))
        let col: BarRGBA = isActive ? .white : .dimmed
        let alpha: CGFloat = isActive ? 0.96 : 0.82

        ctx.saveGState()
        if isActive {
            ctx.setShadow(offset: .zero, blur: 4.0, color: themeAccent.withAlpha(0.65).nsColor.cgColor)
        }

        switch kind {
        case .piano:
            // Crisp 3-key mini piano icon
            let iconW: CGFloat = 11.0
            let iconH: CGFloat = 8.5
            let r = CGRect(x: snapHalfPt(cx - iconW * 0.5), y: snapHalfPt(cy - iconH * 0.5), width: iconW, height: iconH)
            ctx.addPath(CGPath(roundedRect: r, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
            ctx.setStrokeColor(red: col.r, green: col.g, blue: col.b, alpha: alpha)
            ctx.setLineWidth(0.85)
            ctx.strokePath()

            let d1 = snapHalfPt(r.minX + iconW / 3.0)
            let d2 = snapHalfPt(r.minX + iconW * 2.0 / 3.0)
            ctx.setStrokeColor(red: col.r, green: col.g, blue: col.b, alpha: alpha * 0.52)
            ctx.setLineWidth(0.6)
            ctx.move(to: CGPoint(x: d1, y: r.minY + 0.5))
            ctx.addLine(to: CGPoint(x: d1, y: r.maxY - 0.5))
            ctx.move(to: CGPoint(x: d2, y: r.minY + 0.5))
            ctx.addLine(to: CGPoint(x: d2, y: r.maxY - 0.5))
            ctx.strokePath()

            let bkW: CGFloat = 2.0
            let bkH: CGFloat = 4.6
            ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: alpha)
            ctx.addPath(CGPath(roundedRect: CGRect(x: d1 - bkW * 0.5, y: r.maxY - bkH, width: bkW, height: bkH), cornerWidth: 0.5, cornerHeight: 0.5, transform: nil))
            ctx.addPath(CGPath(roundedRect: CGRect(x: d2 - bkW * 0.5, y: r.maxY - bkH, width: bkW, height: bkH), cornerWidth: 0.5, cornerHeight: 0.5, transform: nil))
            ctx.fillPath()

        case .drums:
            // Crisp 2x2 OLED drum pads mini-grid
            let padW: CGFloat = 4.2
            let padH: CGFloat = 3.8
            let gapX: CGFloat = 1.8
            let gapY: CGFloat = 1.5
            let x0 = snapHalfPt(cx - (padW + gapX * 0.5))
            let y0 = snapHalfPt(cy - (padH + gapY * 0.5))
            let pads = [
                CGRect(x: x0, y: y0 + padH + gapY, width: padW, height: padH),
                CGRect(x: x0 + padW + gapX, y: y0 + padH + gapY, width: padW, height: padH),
                CGRect(x: x0, y: y0, width: padW, height: padH),
                CGRect(x: x0 + padW + gapX, y: y0, width: padW, height: padH)
            ]
            for (idx, pRect) in pads.enumerated() {
                let p = CGPath(roundedRect: pRect, cornerWidth: 1.0, cornerHeight: 1.0, transform: nil)
                if isActive && (idx == 0 || idx == 3) {
                    ctx.addPath(p)
                    ctx.setFillColor(red: themeAccent.r, green: themeAccent.g, blue: themeAccent.b, alpha: 0.42)
                    ctx.fillPath()
                }
                ctx.addPath(p)
                ctx.setStrokeColor(red: col.r, green: col.g, blue: col.b, alpha: alpha)
                ctx.setLineWidth(0.85)
                ctx.strokePath()
            }

        case .guitar:
            // Crisp guitar plucked string wave crossing two subtle fret wires
            let halfW: CGFloat = 5.5
            let fretH: CGFloat = 8.0
            ctx.setStrokeColor(red: col.r, green: col.g, blue: col.b, alpha: alpha * 0.42)
            ctx.setLineWidth(0.7)
            for fx in [snapHalfPt(cx - 2.3), snapHalfPt(cx + 2.3)] {
                ctx.move(to: CGPoint(x: fx, y: cy - fretH * 0.5))
                ctx.addLine(to: CGPoint(x: fx, y: cy + fretH * 0.5))
            }
            ctx.strokePath()

            let wave = CGMutablePath()
            let steps = 16
            for i in 0...steps {
                let u = CGFloat(i) / CGFloat(steps)
                let x = (cx - halfW) + u * (halfW * 2.0)
                let env = sin(.pi * Double(u))
                let y = cy + CGFloat(sin(Double(u) * .pi * 2.0) * env) * 3.0
                if i == 0 { wave.move(to: CGPoint(x: x, y: y)) } else { wave.addLine(to: CGPoint(x: x, y: y)) }
            }
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.addPath(wave)
            ctx.setStrokeColor(red: col.r, green: col.g, blue: col.b, alpha: alpha)
            ctx.setLineWidth(1.2)
            ctx.strokePath()

        case .theremin:
            // Crisp 4-point diamond laser star + horizontal laser filament
            ctx.setStrokeColor(red: col.r, green: col.g, blue: col.b, alpha: alpha * 0.45)
            ctx.setLineWidth(0.75)
            ctx.setLineCap(.round)
            ctx.move(to: CGPoint(x: cx - 5.6, y: cy))
            ctx.addLine(to: CGPoint(x: cx + 5.6, y: cy))
            ctx.strokePath()

            let rOuter: CGFloat = 4.4
            let star = CGMutablePath()
            star.move(to: CGPoint(x: cx, y: cy + rOuter))
            star.addQuadCurve(to: CGPoint(x: cx + rOuter, y: cy), control: CGPoint(x: cx, y: cy))
            star.addQuadCurve(to: CGPoint(x: cx, y: cy - rOuter), control: CGPoint(x: cx, y: cy))
            star.addQuadCurve(to: CGPoint(x: cx - rOuter, y: cy), control: CGPoint(x: cx, y: cy))
            star.addQuadCurve(to: CGPoint(x: cx, y: cy + rOuter), control: CGPoint(x: cx, y: cy))
            star.closeSubpath()
            ctx.addPath(star)
            ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: alpha)
            ctx.fillPath()

        case .dj:
            // Crisp mini DJ turntable deck (vinyl platter circle + groove + tonearm needle)
            let platterCenter = CGPoint(x: snapHalfPt(cx - 1.1), y: cy)
            let platterR: CGFloat = 4.1
            let platterRect = CGRect(
                x: platterCenter.x - platterR,
                y: platterCenter.y - platterR,
                width: platterR * 2.0,
                height: platterR * 2.0
            )
            if isActive {
                ctx.setFillColor(red: themeAccent.r, green: themeAccent.g, blue: themeAccent.b, alpha: 0.28)
                ctx.fillEllipse(in: platterRect)
            }
            ctx.setStrokeColor(red: col.r, green: col.g, blue: col.b, alpha: alpha)
            ctx.setLineWidth(0.95)
            ctx.strokeEllipse(in: platterRect)

            // Subtle vinyl groove arc
            ctx.setStrokeColor(red: col.r, green: col.g, blue: col.b, alpha: alpha * 0.45)
            ctx.setLineWidth(0.6)
            ctx.addArc(
                center: platterCenter,
                radius: 2.5,
                startAngle: .pi * 0.25,
                endAngle: .pi * 1.15,
                clockwise: false
            )
            ctx.strokePath()

            // Center spindle label dot
            let spindleR: CGFloat = 1.25
            ctx.setFillColor(red: col.r, green: col.g, blue: col.b, alpha: alpha)
            ctx.fillEllipse(in: CGRect(
                x: platterCenter.x - spindleR,
                y: platterCenter.y - spindleR,
                width: spindleR * 2.0,
                height: spindleR * 2.0
            ))

            // Tonearm pivot + angled needle touching the vinyl edge
            let pivot = CGPoint(x: cx + 4.3, y: cy + 3.4)
            let pivotR: CGFloat = 0.95
            ctx.fillEllipse(in: CGRect(x: pivot.x - pivotR, y: pivot.y - pivotR, width: pivotR * 2.0, height: pivotR * 2.0))
            ctx.setStrokeColor(red: col.r, green: col.g, blue: col.b, alpha: alpha)
            ctx.setLineWidth(0.95)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.move(to: pivot)
            ctx.addLine(to: CGPoint(x: cx + 3.8, y: cy - 0.5))
            ctx.addLine(to: CGPoint(x: cx + 1.9, y: cy - 2.3))
            ctx.strokePath()
        }

        ctx.restoreGState()
    }

    private func drawPianoScaleDot(
        in ctx: CGContext,
        center: CGPoint,
        isRoot: Bool,
        isPressed: Bool,
        isLiveMusic: Bool,
        onBlackKey: Bool
    ) {
        let dotCol: BarRGBA
        let coreAlpha: CGFloat
        if isPressed {
            dotCol = .white
            coreAlpha = 0.96
        } else if isRoot {
            dotCol = isLiveMusic ? .green : .cyan
            coreAlpha = onBlackKey ? 0.94 : 0.88
        } else {
            dotCol = BarRGBA(0.38, 0.82, 1.00)
            coreAlpha = onBlackKey ? 0.78 : 0.62
        }

        let r: CGFloat = isRoot ? 1.2 : 1.0 // ~2pt crisp OLED scale dot
        let haloR: CGFloat = r * 2.25
        ctx.saveGState()
        ctx.setFillColor(red: dotCol.r, green: dotCol.g, blue: dotCol.b, alpha: coreAlpha * 0.34)
        ctx.fillEllipse(in: CGRect(x: center.x - haloR, y: center.y - haloR, width: haloR * 2.0, height: haloR * 2.0))
        ctx.setFillColor(red: dotCol.r, green: dotCol.g, blue: dotCol.b, alpha: coreAlpha)
        ctx.fillEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2.0, height: r * 2.0))
        ctx.restoreGState()
    }

    private func drawPianoSurface(
        in ctx: CGContext,
        layout il: InstrumentLayout,
        state: BarRenderState,
        baseOctave: Int
    ) {
        let baseMidi = (baseOctave + 1) * 12
        let jam = state.instrument.jam
        let showScaleDots = jam.autoTuneEnabled
        let isLiveMusic = jam.syncEnabled && jam.musicDetected

        // 14 White Keys (full height y = 1 .. 29.5)
        for key in il.whiteKeys {
            let midi = baseMidi + key.semitoneOffset
            let isPressed = state.instrument.activeNotes.contains(midi)
            let drawRect = CGRect(
                x: snapHalfPt(key.rect.minX + 0.75),
                y: snapHalfPt(key.rect.minY),
                width: max(4.0, snapHalfPt(key.rect.width - 1.5)),
                height: snapHalfPt(key.rect.height)
            )
            let keyPath = CGPath(roundedRect: drawRect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)

            ctx.saveGState()
            if !isPressed {
                ctx.addPath(keyPath)
                ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.028)
                ctx.fillPath()
            }
            if isPressed {
                ctx.setShadow(offset: .zero, blur: 4.5, color: CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.72))
                ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)
                ctx.setLineWidth(1.25)
            } else {
                ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.22)
                ctx.setLineWidth(0.75)
            }
            ctx.addPath(keyPath)
            ctx.strokePath()
            ctx.restoreGState()

            if let label = key.rootLabel {
                let labelAttr = NSAttributedString(string: label, attributes: [
                    .font: pianoRootLabelFont,
                    .foregroundColor: (isPressed ? BarRGBA.white : BarRGBA.white.withAlpha(0.36)).nsColor
                ])
                let labelRect = CGRect(x: drawRect.minX, y: drawRect.minY + 1.0, width: drawRect.width, height: 10.0)
                drawSingleLine(labelAttr, in: labelRect, alignment: .center)
            }

            // Subtle 2pt glowing scale dot near bottom of every in-scale white key when Autotune is ON
            if showScaleDots && jam.isInScale(midiNote: midi) {
                let isRoot = (((midi - jam.keyRoot) % 12) + 12) % 12 == 0
                let dotCenter: CGPoint
                if key.rootLabel != nil {
                    dotCenter = CGPoint(
                        x: snapHalfPt(min(drawRect.maxX - 4.5, drawRect.midX + 11.5)),
                        y: snapHalfPt(drawRect.minY + 5.5)
                    )
                } else {
                    dotCenter = CGPoint(
                        x: snapHalfPt(drawRect.midX),
                        y: snapHalfPt(drawRect.minY + 3.5)
                    )
                }
                drawPianoScaleDot(
                    in: ctx,
                    center: dotCenter,
                    isRoot: isRoot,
                    isPressed: isPressed,
                    isLiveMusic: isLiveMusic,
                    onBlackKey: false
                )
            }
        }

        // 10 Black Keys (upper ~62% of strip: y = 11.5 .. 29.5 in unflipped CG coords)
        for key in il.blackKeys {
            let midi = baseMidi + key.semitoneOffset
            let isPressed = state.instrument.activeNotes.contains(midi)
            let drawRect = CGRect(
                x: snapHalfPt(key.rect.minX),
                y: snapHalfPt(key.rect.minY),
                width: max(4.0, snapHalfPt(key.rect.width)),
                height: snapHalfPt(key.rect.height)
            )
            let keyPath = CGPath(roundedRect: drawRect, cornerWidth: 2.0, cornerHeight: 2.0, transform: nil)

            // Punch a clean transparent hole through underlying white-key outlines so zero divider lines bleed
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            ctx.addPath(keyPath)
            ctx.fillPath()
            ctx.restoreGState()

            // Fill with deep true-black obsidian glass (clear when pressed so Metal neon glow shines 100% through)
            ctx.saveGState()
            if !isPressed {
                ctx.addPath(keyPath)
                ctx.setFillColor(red: 0.020, green: 0.020, blue: 0.031, alpha: 0.42) // #050508 over #000000 Metal
                ctx.fillPath()

                // Crisp luminous metallic rim + subtle top-edge hardware bevel
                ctx.addPath(keyPath)
                ctx.setStrokeColor(red: 0.86, green: 0.90, blue: 0.96, alpha: 0.34)
                ctx.setLineWidth(0.85)
                ctx.strokePath()

                let bevelY = drawRect.maxY - 1.0
                ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.14)
                ctx.fill(CGRect(x: drawRect.minX + 2.0, y: bevelY, width: max(0, drawRect.width - 4.0), height: 0.5))
            } else {
                ctx.setShadow(offset: .zero, blur: 5.0, color: CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.82))
                ctx.addPath(keyPath)
                ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.98)
                ctx.setLineWidth(1.25)
                ctx.strokePath()
            }
            ctx.restoreGState()

            // Subtle 2pt glowing scale dot near bottom of every in-scale black key when Autotune is ON
            if showScaleDots && jam.isInScale(midiNote: midi) {
                let isRoot = (((midi - jam.keyRoot) % 12) + 12) % 12 == 0
                let dotCenter = CGPoint(
                    x: snapHalfPt(drawRect.midX),
                    y: snapHalfPt(drawRect.minY + 3.5)
                )
                drawPianoScaleDot(
                    in: ctx,
                    center: dotCenter,
                    isRoot: isRoot,
                    isPressed: isPressed,
                    isLiveMusic: isLiveMusic,
                    onBlackKey: true
                )
            }
        }
    }

    private func drawDrumsSurface(in ctx: CGContext, layout il: InstrumentLayout, state: BarRenderState) {
        let lastPadLabel = (state.instrument.drumKit == .kit909) ? "CRASH" : "808"
        let labels = ["KICK", "SNARE", "CLAP", "CH", "OH", "TOM", "RIM", lastPadLabel]
        let legibilityShadow = makeLegibilityShadow(blur: 4.5, alpha: 0.90)

        for pad in il.drumPads {
            let idx = pad.index
            let isHit = state.instrument.activeDrumPads.contains(idx)
            let padColor = drumPadSignatureColor(index: idx)
            let drawRect = CGRect(
                x: snapHalfPt(pad.rect.minX),
                y: snapHalfPt(pad.rect.minY),
                width: max(6.0, snapHalfPt(pad.rect.width)),
                height: max(6.0, snapHalfPt(pad.rect.height))
            )
            let padPath = CGPath(roundedRect: drawRect, cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)

            ctx.saveGState()
            if !isHit {
                // Dark glass sheen leaving Metal shockwaves 100% visible underneath
                ctx.addPath(padPath)
                ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.024)
                ctx.fillPath()

                ctx.addPath(padPath)
                ctx.setStrokeColor(red: padColor.r, green: padColor.g, blue: padColor.b, alpha: 0.30)
                ctx.setLineWidth(0.85)
                ctx.strokePath()
            } else {
                ctx.setShadow(offset: .zero, blur: 5.0, color: padColor.withAlpha(0.85).nsColor.cgColor)
                ctx.addPath(padPath)
                ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)
                ctx.setLineWidth(1.35)
                ctx.strokePath()
            }
            ctx.restoreGState()

            // Signature colored bottom accent rim inside each OLED pad
            let rimW = max(12.0, drawRect.width * 0.52)
            let rimH: CGFloat = isHit ? 2.0 : 1.5
            let rimRect = CGRect(
                x: snapHalfPt(drawRect.midX - rimW * 0.5),
                y: snapHalfPt(drawRect.minY + 1.5),
                width: rimW,
                height: rimH
            )
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: isHit ? 4.5 : 2.5, color: padColor.withAlpha(isHit ? 0.90 : 0.55).nsColor.cgColor)
            if isHit {
                ctx.setFillColor(
                    red: min(1.0, padColor.r + 0.35),
                    green: min(1.0, padColor.g + 0.35),
                    blue: min(1.0, padColor.b + 0.35),
                    alpha: 1.0
                )
            } else {
                ctx.setFillColor(red: padColor.r, green: padColor.g, blue: padColor.b, alpha: 0.84)
            }
            ctx.addPath(CGPath(roundedRect: rimRect, cornerWidth: rimH * 0.5, cornerHeight: rimH * 0.5, transform: nil))
            ctx.fillPath()
            ctx.restoreGState()

            // Crisp centered monospace pad label
            let label = idx < labels.count ? labels[idx] : "PAD"
            var attrs: [NSAttributedString.Key: Any] = [
                .font: drumPadFont,
                .foregroundColor: (isHit ? BarRGBA.white : BarRGBA.crispWhite.withAlpha(0.86)).nsColor,
                .kern: 0.6 as NSNumber
            ]
            if isHit {
                attrs[.shadow] = legibilityShadow
            }
            let attr = NSAttributedString(string: label, attributes: attrs)
            let labelRect = CGRect(x: drawRect.minX + 2.0, y: drawRect.minY + 2.0, width: max(4.0, drawRect.width - 4.0), height: max(4.0, drawRect.height - 2.0))
            drawSingleLine(attr, in: labelRect, alignment: .center)
        }
    }

    private func drawGuitarSurface(in ctx: CGContext, layout il: InstrumentLayout, state: BarRenderState) {
        let h = currentBounds.height
        let isBass = (state.instrument.guitarTone == .bass)
        let activeAccent = isBass ? BarRGBA.violet : BarRGBA.amber
        let jam = state.instrument.jam
        let pentatonicIntervals = jam.pentatonicIntervals
        let singleInlayFrets: Set<Int> = [2, 4, 6, 8]

        // 1. Subtle fretboard top & bottom neck rails
        ctx.saveGState()
        ctx.setFillColor(red: BarRGBA.separator.r, green: BarRGBA.separator.g, blue: BarRGBA.separator.b, alpha: 0.34)
        ctx.fill(CGRect(x: il.surfaceMinX, y: 1.5, width: il.surfaceRect.width, height: 0.5))
        ctx.fill(CGRect(x: il.surfaceMinX, y: h - 2.0, width: il.surfaceRect.width, height: 0.5))

        // 2. Clean horizontal OLED string guide along y = h * 0.5
        let stringY = snapHalfPt(h * 0.5)
        if isBass {
            ctx.setStrokeColor(red: 0.78, green: 0.72, blue: 0.98, alpha: 0.34)
            ctx.setLineWidth(1.4)
        } else {
            ctx.setStrokeColor(red: 0.98, green: 0.90, blue: 0.70, alpha: 0.28)
            ctx.setLineWidth(0.9)
        }
        ctx.move(to: CGPoint(x: il.surfaceMinX, y: stringY))
        ctx.addLine(to: CGPoint(x: il.surfaceMaxX, y: stringY))
        ctx.strokePath()

        // 3. Razor-thin metallic fret wires (#3F3F46) + slightly brighter nut wire on fret 0
        for (idx, fret) in il.guitarFrets.enumerated() {
            let wireX = snapHalfPt(fret.rect.minX)
            if idx == 0 {
                ctx.setFillColor(red: BarRGBA.dimmed.r, green: BarRGBA.dimmed.g, blue: BarRGBA.dimmed.b, alpha: 0.78)
                ctx.fill(CGRect(x: wireX, y: 2.0, width: 1.25, height: max(4.0, h - 4.0)))
            } else {
                ctx.setFillColor(red: BarRGBA.separator.r, green: BarRGBA.separator.g, blue: BarRGBA.separator.b, alpha: 0.88)
                ctx.fill(CGRect(x: wireX, y: 2.0, width: 1.0, height: max(4.0, h - 4.0)))
                // Subtle metallic string-crossing specular pin
                ctx.setFillColor(red: 0.86, green: 0.90, blue: 0.96, alpha: 0.30)
                ctx.fill(CGRect(x: wireX, y: stringY - 1.0, width: 1.0, height: 2.0))
            }
        }
        // Rightmost bridge terminator wire
        let bridgeX = snapHalfPt(il.surfaceMaxX)
        ctx.setFillColor(red: BarRGBA.separator.r, green: BarRGBA.separator.g, blue: BarRGBA.separator.b, alpha: 0.65)
        ctx.fill(CGRect(x: bridgeX, y: 2.0, width: 1.0, height: max(4.0, h - 4.0)))
        ctx.restoreGState()

        // 4. Fret inlay dots (• on 2, 4, 6, 8; •• on 11) + auto-transposed pentatonic note labels + active highlights
        let activeShadow = NSShadow()
        activeShadow.shadowColor = activeAccent.withAlpha(0.75).nsColor
        activeShadow.shadowBlurRadius = 4.0
        activeShadow.shadowOffset = .zero

        for fret in il.guitarFrets {
            let idx = fret.index
            let isPlucked = state.instrument.activeGuitarFrets.contains(idx)
            let cx = snapHalfPt(fret.rect.midX)

            if isPlucked {
                ctx.saveGState()
                ctx.setShadow(offset: .zero, blur: 4.0, color: activeAccent.withAlpha(0.75).nsColor.cgColor)
                ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.88)
                let capW = max(10.0, fret.rect.width - 8.0)
                let capX = snapHalfPt(cx - capW * 0.5)
                ctx.fill(CGRect(x: capX, y: 1.5, width: capW, height: 1.25))
                ctx.fill(CGRect(x: capX, y: h - 2.75, width: capW, height: 1.25))
                ctx.restoreGState()
            }

            // Guitar fretboard inlay dots positioned cleanly above the string
            let dotY = snapHalfPt(h * 0.74)
            let dotAlpha: CGFloat = isPlucked ? 0.88 : 0.26
            ctx.setFillColor(red: 0.94, green: 0.96, blue: 1.0, alpha: dotAlpha)
            if singleInlayFrets.contains(idx) {
                let r: CGFloat = 1.6
                ctx.fillEllipse(in: CGRect(x: cx - r, y: dotY - r, width: r * 2.0, height: r * 2.0))
            } else if idx == 11 {
                let r: CGFloat = 1.45
                let spread: CGFloat = 3.8
                ctx.fillEllipse(in: CGRect(x: cx - spread - r, y: dotY - r, width: r * 2.0, height: r * 2.0))
                ctx.fillEllipse(in: CGRect(x: cx + spread - r, y: dotY - r, width: r * 2.0, height: r * 2.0))
            }

            // Auto-transposed pentatonic note label at bottom of each fret (matches live Jam keyRoot & isMinor!)
            let degree = idx % max(1, pentatonicIntervals.count)
            let semitone = pentatonicIntervals[degree]
            let pitchClass = (((jam.keyRoot + semitone) % 12) + 12) % 12
            let noteName = JamSyncState.pitchClassNames[pitchClass]
            let isRoot = (degree == 0)
            let labelColor: BarRGBA = isPlucked
                ? .white
                : (isRoot ? activeAccent.withAlpha(0.76) : BarRGBA.crispWhite.withAlpha(0.36))
            var attrs: [NSAttributedString.Key: Any] = [
                .font: guitarNoteFont,
                .foregroundColor: labelColor.nsColor
            ]
            if isPlucked {
                attrs[.shadow] = activeShadow
            }
            let attr = NSAttributedString(string: noteName, attributes: attrs)
            let labelRect = CGRect(x: fret.rect.minX + 1.0, y: 1.5, width: max(4.0, fret.rect.width - 2.0), height: 10.5)
            drawSingleLine(attr, in: labelRect, alignment: .center)
        }
    }

    private func drawDJSurface(in ctx: CGContext, layout il: InstrumentLayout, state: BarRenderState) {
        let labels = ["DROP", "RISER", "ROLL", "CHORD", "ARP", "STAB", "LASER", "CLAP"]
        let holdablePads: Set<Int> = [1, 2, 3, 4] // RISER, ROLL, CHORD, ARP animate continuously while held
        let legibilityShadow = makeLegibilityShadow(blur: 4.5, alpha: 0.90)

        for pad in il.djPads {
            let idx = pad.index
            let isHit = state.instrument.activeDJPads.contains(idx)
            let padColor = djPadSignatureColor(index: idx)
            let drawRect = CGRect(
                x: snapHalfPt(pad.rect.minX),
                y: snapHalfPt(pad.rect.minY),
                width: max(6.0, snapHalfPt(pad.rect.width)),
                height: max(6.0, snapHalfPt(pad.rect.height))
            )
            let padPath = CGPath(roundedRect: drawRect, cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)

            ctx.saveGState()
            if !isHit {
                // Sleek dark-glass OLED pad leaving Metal DJ explosions/shimmers 100% visible underneath
                ctx.addPath(padPath)
                ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.026)
                ctx.fillPath()

                ctx.addPath(padPath)
                ctx.setStrokeColor(red: padColor.r, green: padColor.g, blue: padColor.b, alpha: 0.34)
                ctx.setLineWidth(0.85)
                ctx.strokePath()
            } else {
                ctx.setShadow(offset: .zero, blur: 5.5, color: padColor.withAlpha(0.88).nsColor.cgColor)
                ctx.addPath(padPath)
                ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.98)
                ctx.setLineWidth(1.35)
                ctx.strokePath()
            }
            ctx.restoreGState()

            // Subtle hold-FX micro-dot on continuous pads (RISER / ROLL / CHORD / ARP)
            if holdablePads.contains(idx) && drawRect.width >= 26.0 {
                let dotR: CGFloat = 1.25
                let dotX = snapHalfPt(drawRect.maxX - 5.5)
                let dotY = snapHalfPt(drawRect.maxY - 5.0)
                ctx.setFillColor(
                    red: isHit ? 1.0 : padColor.r,
                    green: isHit ? 1.0 : padColor.g,
                    blue: isHit ? 1.0 : padColor.b,
                    alpha: isHit ? 0.95 : 0.48
                )
                ctx.fillEllipse(in: CGRect(x: dotX - dotR, y: dotY - dotR, width: dotR * 2.0, height: dotR * 2.0))
            }

            // Signature colored bottom accent rim inside each DJ pad
            let rimW = max(14.0, drawRect.width * 0.56)
            let rimH: CGFloat = isHit ? 2.0 : 1.5
            let rimRect = CGRect(
                x: snapHalfPt(drawRect.midX - rimW * 0.5),
                y: snapHalfPt(drawRect.minY + 1.5),
                width: rimW,
                height: rimH
            )
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: isHit ? 4.5 : 2.5, color: padColor.withAlpha(isHit ? 0.92 : 0.58).nsColor.cgColor)
            if isHit {
                ctx.setFillColor(
                    red: min(1.0, padColor.r + 0.35),
                    green: min(1.0, padColor.g + 0.35),
                    blue: min(1.0, padColor.b + 0.35),
                    alpha: 1.0
                )
            } else {
                ctx.setFillColor(red: padColor.r, green: padColor.g, blue: padColor.b, alpha: 0.88)
            }
            ctx.addPath(CGPath(roundedRect: rimRect, cornerWidth: rimH * 0.5, cornerHeight: rimH * 0.5, transform: nil))
            ctx.fillPath()
            ctx.restoreGState()

            // Crisp centered monospace DJ pad label
            let label = idx < labels.count ? labels[idx] : "FX"
            var attrs: [NSAttributedString.Key: Any] = [
                .font: drumPadFont,
                .foregroundColor: (isHit ? BarRGBA.white : BarRGBA.crispWhite.withAlpha(0.88)).nsColor,
                .kern: 0.6 as NSNumber
            ]
            if isHit {
                attrs[.shadow] = legibilityShadow
            }
            let attr = NSAttributedString(string: label, attributes: attrs)
            let labelRect = CGRect(
                x: drawRect.minX + 2.0,
                y: drawRect.minY + 2.0,
                width: max(4.0, drawRect.width - 4.0),
                height: max(4.0, drawRect.height - 2.0)
            )
            drawSingleLine(attr, in: labelRect, alignment: .center)
        }
    }

    private func drawThereminSurface(in ctx: CGContext, layout il: InstrumentLayout, state: BarRenderState) {
        let h = currentBounds.height
        let spanMin = il.surfaceMinX
        let spanW = il.surfaceRect.width
        let isPlaying = !state.instrument.thereminPoints.isEmpty

        // 1. Sleek ribbon frame hairlines (top & bottom boundaries)
        ctx.saveGState()
        ctx.setFillColor(red: BarRGBA.separator.r, green: BarRGBA.separator.g, blue: BarRGBA.separator.b, alpha: 0.24)
        ctx.fill(CGRect(x: spanMin, y: 1.5, width: spanW, height: 0.5))
        ctx.fill(CGRect(x: spanMin, y: h - 2.0, width: spanW, height: 0.5))

        // 2. Faint vertical pitch ticks at musical landmarks (C4, G4, C5, G5, C6 across 2 octaves)
        let ticks: [(label: String, normX: CGFloat, isOctave: Bool)] = [
            ("C4", 0.0, true),
            ("G4", 7.0 / 24.0, false),
            ("C5", 12.0 / 24.0, true),
            ("G5", 19.0 / 24.0, false),
            ("C6", 1.0, true)
        ]

        let tickAlphaScale: CGFloat = isPlaying ? 0.55 : 1.0
        for tick in ticks {
            let x = snapHalfPt(spanMin + tick.normX * spanW)
            let guideAlpha: CGFloat = (tick.isOctave ? 0.18 : 0.11) * tickAlphaScale
            ctx.setFillColor(red: 0.76, green: 0.84, blue: 0.96, alpha: guideAlpha)
            ctx.fill(CGRect(x: x, y: 2.0, width: 0.5, height: max(4.0, h - 4.0)))

            // Crisp micro-notch at top and bottom border
            let notchAlpha: CGFloat = (tick.isOctave ? 0.42 : 0.26) * tickAlphaScale
            ctx.setFillColor(red: 0.84, green: 0.90, blue: 1.0, alpha: notchAlpha)
            ctx.fill(CGRect(x: x, y: 1.5, width: 0.75, height: 3.5))
            ctx.fill(CGRect(x: x, y: h - 5.0, width: 0.75, height: 3.5))

            let labelAlpha: CGFloat = (tick.isOctave ? 0.38 : 0.28) * tickAlphaScale
            let attr = NSAttributedString(string: tick.label, attributes: [
                .font: thereminTickFont,
                .foregroundColor: BarRGBA.secondary.withAlpha(labelAlpha).nsColor
            ])
            let labelW: CGFloat = 22.0
            let labelRect: CGRect
            let align: NSTextAlignment
            if tick.normX <= 0.01 {
                labelRect = CGRect(x: spanMin + 4.0, y: 1.5, width: labelW, height: 10.0)
                align = .left
            } else if tick.normX >= 0.99 {
                labelRect = CGRect(x: il.surfaceMaxX - labelW - 4.0, y: 1.5, width: labelW, height: 10.0)
                align = .right
            } else {
                labelRect = CGRect(x: x - labelW * 0.5, y: 1.5, width: labelW, height: 10.0)
                align = .center
            }
            drawSingleLine(attr, in: labelRect, alignment: align)
        }
        ctx.restoreGState()

        // 3. Subtle PITCH ⇄ / TONE ⇅ micro-hints that fade away completely while playing
        if !isPlaying && spanW > 220.0 {
            let hintAttrs: [NSAttributedString.Key: Any] = [
                .font: thereminHintFont,
                .foregroundColor: BarRGBA.dimmed.withAlpha(0.56).nsColor,
                .kern: 0.8 as NSNumber
            ]
            let pitchAttr = NSAttributedString(string: "PITCH ⇄", attributes: hintAttrs)
            let toneAttr = NSAttributedString(string: "TONE ⇅", attributes: hintAttrs)

            let pitchRect = CGRect(x: spanMin + spanW * 0.08, y: 0, width: spanW * 0.22, height: h)
            let toneRect = CGRect(x: spanMin + spanW * 0.56, y: 0, width: spanW * 0.22, height: h)
            drawSingleLine(pitchAttr, in: pitchRect, alignment: .center)
            drawSingleLine(toneAttr, in: toneRect, alignment: .center)
        }
    }

    // MARK: - Base Layer (Virtual Esc | Quick Apps | Edge REC | Center Stack | Mic Guard | Telemetry | Instruments Micro-Btn)

    private func drawBaseLayer(
        in ctx: CGContext,
        state: BarRenderState,
        edgeWaveActive: Bool,
        notifVisible: Bool,
        driftX: CGFloat
    ) {
        let zones = computeBaseZones(for: currentBounds, state: state)
        let themeCol = BarRGBA.themeAccent(for: state.theme)

        // 0. Optional Virtual Esc (far-left 46pt)
        if let escZone = zones.escZone {
            drawVirtualEsc(in: ctx, zone: escZone, driftX: driftX)
        }

        // 1. Left Zone: Quick-Switch App Strip
        drawQuickApps(
            in: ctx,
            apps: Array(state.apps.prefix(5)),
            zone: zones.leftZone,
            themeAccent: themeCol,
            driftX: driftX
        )

        // 1b. Subtle [✕ REC] indicator when Handy Ambient Edge-Wave is active
        if edgeWaveActive, let badgeRect = zones.edgeHandyBadgeRect, badgeRect.width > 16 {
            drawEdgeHandyBadge(in: ctx, handy: state.handy, rect: badgeRect, driftX: driftX)
        }

        // 2. Center Zone Priority Stack (1..6)
        if zones.centerZone.width > 20 {
            let (centerKey, _) = resolveCenterWidget(state: state, notifVisible: notifVisible)
            switch centerKey {
            case .postAction(let preview):
                drawPostDictationStrip(
                    in: ctx,
                    preview: preview,
                    zone: zones.centerZone,
                    themeAccent: themeCol,
                    driftX: driftX
                )
            case .notification:
                if let notif = state.notification {
                    drawNotificationIndicator(in: ctx, notification: notif, zone: zones.centerZone, driftX: driftX)
                }
            case .agent:
                if let agent = state.agent {
                    drawAgentRadar(
                        in: ctx,
                        agent: agent,
                        zone: zones.centerZone,
                        theme: state.theme,
                        driftX: driftX
                    )
                }
            case .media:
                drawMediaWidget(
                    in: ctx,
                    media: state.media,
                    zone: zones.centerZone,
                    themeAccent: themeCol,
                    driftX: driftX
                )
            case .progress:
                if let progress = state.progress {
                    drawProgressLabel(in: ctx, progress: progress, zone: zones.centerZone, driftX: driftX)
                }
            case .none:
                break
            }
        }

        // 2b. Compact clickable Mic Guard badge beside right telemetry zone
        if let micRect = zones.micGuardRect, micRect.width > 16 {
            drawMicGuardBadge(in: ctx, muted: state.hardware.micMuted, rect: micRect, driftX: driftX)
        }

        // 3. Right Zone: Live Hardware Telemetry Pulse (tappable -> .telemetryPeek)
        drawHardwarePulse(
            in: ctx,
            hardware: state.hardware,
            config: state.telemetryConfig,
            useFahrenheit: state.useFahrenheit,
            theme: state.theme,
            zone: zones.rightZone,
            driftX: driftX
        )

        // 4. Far-Right Minimalist Musical Instruments Micro-Button (tappable -> .instrumentToggle)
        if let instBtnRect = zones.instrumentButtonRect, instBtnRect.width > 12 {
            drawInstrumentMicroButton(in: ctx, rect: instBtnRect, driftX: driftX)
        }
    }

    private func drawInstrumentMicroButton(in ctx: CGContext, rect: CGRect, driftX: CGFloat) {
        // Delicate hairline separator between telemetry clock and instruments micro-button
        drawHairlineDivider(in: ctx, x: rect.minX - 1.0, height: rect.height)

        let cx = snapHalfPt(rect.midX + driftX * 0.5)
        let cy = snapHalfPt(rect.height * 0.5)
        let silver = BarRGBA.dimmed // #71717A muted silver

        ctx.saveGState()
        ctx.setFillColor(red: silver.r, green: silver.g, blue: silver.b, alpha: 0.90)
        ctx.setStrokeColor(red: silver.r, green: silver.g, blue: silver.b, alpha: 0.90)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        // Sleek minimal vector beamed eighth-note pair (♫)
        // Left & right slightly tilted elliptical noteheads
        let headW: CGFloat = 4.0
        let headH: CGFloat = 2.9
        let leftHeadCenter = CGPoint(x: cx - 3.3, y: cy - 3.6)
        let rightHeadCenter = CGPoint(x: cx + 2.9, y: cy - 2.6)

        for headCenter in [leftHeadCenter, rightHeadCenter] {
            ctx.saveGState()
            ctx.translateBy(x: headCenter.x, y: headCenter.y)
            ctx.rotate(by: 0.28)
            ctx.fillEllipse(in: CGRect(x: -headW * 0.5, y: -headH * 0.5, width: headW, height: headH))
            ctx.restoreGState()
        }

        // Slender vertical stems rising from right side of each notehead
        let leftStemX = snapHalfPt(leftHeadCenter.x + 1.55)
        let rightStemX = snapHalfPt(rightHeadCenter.x + 1.55)
        let leftTopY = cy + 3.6
        let rightTopY = cy + 4.7

        ctx.setLineWidth(1.1)
        ctx.move(to: CGPoint(x: leftStemX, y: leftHeadCenter.y + 0.3))
        ctx.addLine(to: CGPoint(x: leftStemX, y: leftTopY))
        ctx.move(to: CGPoint(x: rightStemX, y: rightHeadCenter.y + 0.3))
        ctx.addLine(to: CGPoint(x: rightStemX, y: rightTopY))
        ctx.strokePath()

        // Crisp angled connecting beam across top of the two stems
        ctx.setLineWidth(1.9)
        ctx.move(to: CGPoint(x: leftStemX, y: leftTopY))
        ctx.addLine(to: CGPoint(x: rightStemX, y: rightTopY))
        ctx.strokePath()

        ctx.restoreGState()
    }

    private func drawVirtualEsc(in ctx: CGContext, zone: CGRect, driftX: CGFloat) {
        let attr = NSAttributedString(string: "esc", attributes: [
            .font: escFont,
            .foregroundColor: BarRGBA.secondary.nsColor,
            .kern: 0.4 as NSNumber
        ])
        let rect = CGRect(x: zone.minX + driftX * 0.5, y: 0, width: zone.width - 1.0, height: zone.height)
        drawSingleLine(attr, in: rect, alignment: .center)
        drawHairlineDivider(in: ctx, x: zone.maxX, height: zone.height)
    }

    private func drawEdgeHandyBadge(in ctx: CGContext, handy: HandyVisualState, rect: CGRect, driftX: CGFloat) {
        let info = handyModeStyle(handy.mode)
        let pillH: CGFloat = 19.0
        let pillRect = CGRect(
            x: snapHalfPt(rect.minX + 1.0 + driftX * 0.5),
            y: snapHalfPt((rect.height - pillH) * 0.5 + 1.0),
            width: max(20.0, rect.width - 2.0),
            height: pillH
        )
        drawHairlineCapsule(in: ctx, rect: pillRect, accent: info.color, fillAlpha: 0.12, strokeAlpha: 0.50)

        let label = "✕ \(info.shortTag)"
        let attr = NSAttributedString(string: label, attributes: [
            .font: micBadgeFont,
            .foregroundColor: info.color.nsColor,
            .kern: 0.5 as NSNumber
        ])
        drawSingleLine(attr, in: pillRect, alignment: .center)
    }

    private func drawQuickApps(
        in ctx: CGContext,
        apps: [QuickAppItem],
        zone: CGRect,
        themeAccent: BarRGBA,
        driftX: CGFloat
    ) {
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
                glow.shadowColor = themeAccent.withAlpha(0.55).nsColor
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

            // Active app: razor-thin 1.5pt luminous theme-accent underline (ZERO gray pills!)
            if app.isActive {
                let lineW = max(18.0, min(rect.width - 12.0, measuredW + 10.0))
                let lineX = snapHalfPt(rect.midX - lineW * 0.5 + driftX)
                let lineY: CGFloat = 3.0

                ctx.saveGState()
                ctx.setShadow(
                    offset: .zero,
                    blur: 4.0,
                    color: themeAccent.withAlpha(0.75).nsColor.cgColor
                )
                ctx.setFillColor(red: themeAccent.r, green: themeAccent.g, blue: themeAccent.b, alpha: 0.98)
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
                drawGlowingDot(in: ctx, center: CGPoint(x: dotX, y: dotY), radius: dotR, color: themeAccent)
            }
        }
    }

    private func drawPostDictationStrip(
        in ctx: CGContext,
        preview: String,
        zone: CGRect,
        themeAccent: BarRGBA,
        driftX: CGFloat
    ) {
        let pl = computePostActionLayout(in: zone)
        let h = zone.height

        // Left preview text with glowing emerald check dot
        let dotR: CGFloat = 2.5
        let dotX = pl.previewRect.minX + 6.0 + driftX * 0.5
        drawGlowingDot(in: ctx, center: CGPoint(x: dotX, y: h * 0.5), radius: dotR, color: .green)

        let displayPreview = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        let previewAttr = NSAttributedString(
            string: displayPreview.isEmpty ? "Dictation inserted" : displayPreview,
            attributes: [
                .font: notifFont,
                .foregroundColor: BarRGBA.crispWhite.nsColor,
                .paragraphStyle: makeTruncatingParagraphStyle(alignment: .left)
            ]
        )
        let textX = dotX + 8.0
        let textRect = CGRect(x: textX, y: 0, width: max(16.0, pl.previewRect.maxX - textX), height: h)
        drawSingleLine(previewAttr, in: textRect, alignment: .left)

        // Interactive [⌫ Undo] hairline chip
        let chipH: CGFloat = 20.0
        let undoPill = CGRect(
            x: snapHalfPt(pl.undoRect.minX + 1.0 + driftX * 0.5),
            y: snapHalfPt((h - chipH) * 0.5),
            width: max(20.0, pl.undoRect.width - 2.0),
            height: chipH
        )
        drawHairlineCapsule(in: ctx, rect: undoPill, accent: .amber, fillAlpha: 0.10, strokeAlpha: 0.45)
        let undoAttr = NSAttributedString(string: "⌫ Undo", attributes: [
            .font: postChipFont,
            .foregroundColor: BarRGBA.amber.nsColor
        ])
        drawSingleLine(undoAttr, in: undoPill, alignment: .center)

        // Interactive [📋] copy hairline chip
        let copyPill = CGRect(
            x: snapHalfPt(pl.copyRect.minX + 1.0 + driftX * 0.5),
            y: snapHalfPt((h - chipH) * 0.5),
            width: max(20.0, pl.copyRect.width - 2.0),
            height: chipH
        )
        drawHairlineCapsule(in: ctx, rect: copyPill, accent: themeAccent, fillAlpha: 0.09, strokeAlpha: 0.42)
        let copyAttr = NSAttributedString(string: "📋", attributes: [
            .font: postChipFont,
            .foregroundColor: BarRGBA.crispWhite.nsColor
        ])
        drawSingleLine(copyAttr, in: copyPill, alignment: .center)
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

        let contentW = 14.0 + textW
        let pillW = min(zone.width - 8.0, contentW + 22.0)
        let pillH: CGFloat = 21.0
        let pillX = snapHalfPt(zone.midX - pillW * 0.5 + driftX)
        let pillY = snapHalfPt((zone.height - pillH) * 0.5)
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)

        drawHairlineCapsule(in: ctx, rect: pillRect, accent: accent, fillAlpha: 0.09, strokeAlpha: 0.42)

        let dotX = pillRect.minX + 12.5
        drawGlowingDot(in: ctx, center: CGPoint(x: dotX, y: pillRect.midY), radius: 2.75, color: accent)

        let textRect = CGRect(x: dotX + 8.5, y: 0, width: max(20.0, pillRect.maxX - (dotX + 18.0)), height: zone.height)
        drawSingleLine(attr, in: textRect, alignment: .left)
    }

    private func drawAgentRadar(
        in ctx: CGContext,
        agent: AgentStatusSnapshot,
        zone: CGRect,
        theme: BarTheme,
        driftX: CGFloat
    ) {
        let accent = agentAccentColor(agent, theme: theme)
        let primaryName = agent.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (agent.source.isEmpty ? "AGENT" : agent.source.uppercased())
            : agent.name
        let statusText = agent.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? agent.state.rawValue
            : agent.detail

        let str = NSMutableAttributedString()
        let pStyle = makeTruncatingParagraphStyle(alignment: .left)
        str.append(NSAttributedString(string: "✦ ", attributes: [
            .font: notifFont,
            .foregroundColor: accent.nsColor,
            .paragraphStyle: pStyle
        ]))
        str.append(NSAttributedString(string: primaryName, attributes: [
            .font: NSFont.systemFont(ofSize: 11.0, weight: .semibold),
            .foregroundColor: BarRGBA.white.nsColor,
            .paragraphStyle: pStyle
        ]))
        str.append(NSAttributedString(string: " · ", attributes: [
            .font: notifFont,
            .foregroundColor: BarRGBA.separator.nsColor,
            .paragraphStyle: pStyle
        ]))
        str.append(NSAttributedString(string: statusText, attributes: [
            .font: notifFont,
            .foregroundColor: accent.nsColor,
            .paragraphStyle: pStyle
        ]))
        if agent.activeCount > 1 {
            str.append(NSAttributedString(string: " ×\(agent.activeCount)", attributes: [
                .font: hwBadgeFont,
                .foregroundColor: BarRGBA.secondary.nsColor,
                .paragraphStyle: pStyle
            ]))
        }

        let maxTextW = max(40.0, zone.width - 26.0)
        let textW = min(maxTextW, ceil(str.size().width))
        let pillW = min(zone.width - 6.0, textW + 22.0)
        let pillH: CGFloat = 21.0
        let pillX = snapHalfPt(zone.midX - pillW * 0.5 + driftX)
        let pillY = snapHalfPt((zone.height - pillH) * 0.5)
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)

        let strokeAlpha: CGFloat = (agent.state == .waiting || agent.state == .error) ? 0.62 : 0.44
        let fillAlpha: CGFloat = (agent.state == .waiting || agent.state == .error) ? 0.13 : 0.09
        drawHairlineCapsule(in: ctx, rect: pillRect, accent: accent, fillAlpha: fillAlpha, strokeAlpha: strokeAlpha)

        let textRect = CGRect(x: pillRect.minX + 11.0, y: 0, width: max(20.0, pillRect.width - 20.0), height: zone.height)
        drawSingleLine(str, in: textRect, alignment: .left)
    }

    private func drawMediaWidget(
        in ctx: CGContext,
        media: MediaSnapshot,
        zone: CGRect,
        themeAccent: BarRGBA,
        driftX: CGFloat
    ) {
        let playW: CGFloat = 36.0
        let playCenterX = zone.minX + playW * 0.5 + driftX
        let midY = zone.height * 0.5

        ctx.saveGState()
        if media.isPlaying {
            ctx.setShadow(offset: .zero, blur: 4.0, color: themeAccent.withAlpha(0.45).nsColor.cgColor)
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

        let barY: CGFloat = 5.0
        let barH: CGFloat = 2.0
        let progress = CGFloat(min(1.0, max(0.0, media.progress)))

        ctx.setFillColor(red: BarRGBA.trackDark.r, green: BarRGBA.trackDark.g, blue: BarRGBA.trackDark.b, alpha: 0.95)
        ctx.addPath(CGPath(roundedRect: CGRect(x: scrubMinX, y: barY, width: scrubW, height: barH), cornerWidth: 1.0, cornerHeight: 1.0, transform: nil))
        ctx.fillPath()

        let accent = media.isPlaying ? themeAccent : BarRGBA.mutedText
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

    private func drawMicGuardBadge(in ctx: CGContext, muted: Bool, rect: CGRect, driftX: CGFloat) {
        let accent: BarRGBA = muted ? .red : .orange
        let pillH: CGFloat = 19.0
        let pillRect = CGRect(
            x: snapHalfPt(rect.minX + 1.0 + driftX * 0.5),
            y: snapHalfPt((rect.height - pillH) * 0.5),
            width: max(20.0, rect.width - 2.0),
            height: pillH
        )
        drawHairlineCapsule(
            in: ctx,
            rect: pillRect,
            accent: accent,
            fillAlpha: muted ? 0.16 : 0.11,
            strokeAlpha: muted ? 0.72 : 0.52
        )

        let label = muted ? "✕ MUTE" : "● MIC"
        let attr = NSAttributedString(string: label, attributes: [
            .font: micBadgeFont,
            .foregroundColor: muted ? BarRGBA(1.0, 0.76, 0.78).nsColor : accent.nsColor,
            .kern: 0.3 as NSNumber
        ])
        drawSingleLine(attr, in: pillRect, alignment: .center)
    }

    // MARK: - Right Telemetry Zone (Configurable, °C/°F, Dual-GPU gated, Input Layout)

    private func buildTelemetryAttributedString(
        hardware: HardwareSnapshot,
        config: TelemetryVisibility,
        useFahrenheit: Bool,
        theme: BarTheme
    ) -> (NSAttributedString, NSRange?) {
        let str = NSMutableAttributedString()
        let themeCol = BarRGBA.themeAccent(for: theme)
        var dgpuRange: NSRange?

        func appendSepIfNeeded() {
            if str.length > 0 {
                str.append(NSAttributedString(string: " · ", attributes: [
                    .font: hwFont,
                    .foregroundColor: BarRGBA.separator.nsColor
                ]))
            }
        }

        // 1. CPU Temperature (°C or °F)
        if config.showTemp && hardware.cpuTempC > 0.5 {
            appendSepIfNeeded()
            let tempC = Int(round(hardware.cpuTempC))
            let tempColor: BarRGBA
            if tempC >= 85 {
                tempColor = .red
            } else if tempC >= 70 {
                tempColor = .amber
            } else {
                tempColor = .crispWhite
            }
            let tempLabel: String
            if useFahrenheit {
                let tempF = Int(round(hardware.cpuTempC * 9.0 / 5.0 + 32.0))
                tempLabel = "\(tempF)°F"
            } else {
                tempLabel = "\(tempC)°C"
            }
            str.append(NSAttributedString(string: tempLabel, attributes: [
                .font: hwFont,
                .foregroundColor: tempColor.nsColor
            ]))
        }

        // 2. Power (prefers SMC PSTR systemWatts when available, else batteryWatts)
        if config.showWatts {
            let watts = hardware.systemWatts > 0.05 ? hardware.systemWatts : abs(hardware.batteryWatts)
            if watts > 0.05 {
                appendSepIfNeeded()
                let wattsText = watts >= 100.0
                    ? String(format: "%.0fW", watts)
                    : String(format: "%.1fW", watts)
                let wattsColor: BarRGBA = hardware.isCharging ? .green : .secondary
                str.append(NSAttributedString(string: wattsText, attributes: [
                    .font: hwFont,
                    .foregroundColor: wattsColor.nsColor
                ]))
            }
        }

        // 3. CPU Load %
        if config.showCPU && (hardware.cpuLoadPct > 0 || hardware.cpuTempC > 0.5 || !hardware.timeString.isEmpty) {
            appendSepIfNeeded()
            let pct = max(0, min(100, hardware.cpuLoadPct))
            let cpuColor: BarRGBA = pct >= 85 ? .red : (pct >= 60 ? .amber : .secondary)
            str.append(NSAttributedString(string: "CPU ", attributes: [
                .font: hwUnitFont,
                .foregroundColor: BarRGBA.dimmed.nsColor
            ]))
            str.append(NSAttributedString(string: "\(pct)%", attributes: [
                .font: hwFont,
                .foregroundColor: cpuColor.nsColor
            ]))
        }

        // 4. Fan RPM
        if config.showFan && hardware.fanRPM > 0 {
            appendSepIfNeeded()
            let fanColor: BarRGBA = hardware.fanRPM >= 4500 ? .amber : .secondary
            let fanText = hardware.fanRPM >= 1000
                ? String(format: "%.1fk", Double(hardware.fanRPM) / 1000.0)
                : "\(hardware.fanRPM)"
            str.append(NSAttributedString(string: fanText, attributes: [
                .font: hwFont,
                .foregroundColor: fanColor.nsColor
            ]))
            str.append(NSAttributedString(string: "rpm", attributes: [
                .font: hwUnitFont,
                .foregroundColor: BarRGBA.dimmed.nsColor
            ]))
        }

        // 5. GPU Badge — ONLY when showGPU && hardware.hasDualGPU (hidden on Apple Silicon M1/M2 & 13" Intel!)
        if config.showGPU && hardware.hasDualGPU {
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

        // 6. Keyboard Input Layout (EN / RU / etc.)
        if config.showLayout {
            let trimmedLayout = hardware.inputSourceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedLayout.isEmpty {
                appendSepIfNeeded()
                let layoutTag = String(trimmedLayout.prefix(4)).uppercased()
                str.append(NSAttributedString(string: layoutTag, attributes: [
                    .font: hwBadgeFont,
                    .foregroundColor: themeCol.withAlpha(0.92).nsColor
                ]))
            }
        }

        // 7. Battery Percentage (Clock is drawn in its own dedicated pinned right-edge block so it is never truncated)
        if config.showBattery && (hardware.batteryPct > 0 || hardware.isCharging) {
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
            let prefix = hardware.isCharging ? "⚡" : ""
            str.append(NSAttributedString(string: "\(prefix)\(hardware.batteryPct)%", attributes: [
                .font: hwFont,
                .foregroundColor: pctColor.nsColor
            ]))
        }

        return (str, dgpuRange)
    }

    private func drawPinnedClock(
        in ctx: CGContext,
        timeString: String,
        rect: CGRect,
        theme: BarTheme,
        driftX: CGFloat
    ) {
        guard !timeString.isEmpty, rect.width > 12.0 else { return }
        let themeCol = BarRGBA.themeAccent(for: theme)
        let glow = NSShadow()
        glow.shadowColor = themeCol.withAlpha(0.32).nsColor
        glow.shadowBlurRadius = 3.5
        glow.shadowOffset = .zero

        let attr = NSAttributedString(string: timeString, attributes: [
            .font: hwClockFont,
            .foregroundColor: BarRGBA.white.nsColor,
            .kern: 0.35 as NSNumber,
            .shadow: glow
        ])
        let shifted = CGRect(
            x: rect.minX + driftX * 0.5,
            y: rect.minY,
            width: rect.width,
            height: rect.height
        )
        drawSingleLine(attr, in: shifted, alignment: .center)
    }

    private func drawHardwarePulse(
        in ctx: CGContext,
        hardware: HardwareSnapshot,
        config: TelemetryVisibility,
        useFahrenheit: Bool,
        theme: BarTheme,
        zone: CGRect,
        driftX: CGFloat
    ) {
        let (str, dgpuRange) = buildTelemetryAttributedString(
            hardware: hardware,
            config: config,
            useFahrenheit: useFahrenheit,
            theme: theme
        )
        let hasClock = config.showClock && !hardware.timeString.isEmpty
        guard str.length > 0 || hasClock else { return }

        var metricsRightEdge = zone.maxX - 8.0 + driftX

        // Always pin the crisp white clock at the far-right of the telemetry zone first so it can NEVER be clipped.
        if hasClock {
            let clockAttr = NSAttributedString(string: hardware.timeString, attributes: [.font: hwClockFont])
            let clockW = min(zone.width - 4.0, max(42.0, ceil(clockAttr.size().width) + 12.0))
            let clockRect = CGRect(
                x: snapHalfPt(zone.maxX - clockW - 2.0),
                y: zone.minY,
                width: clockW,
                height: zone.height
            )
            drawPinnedClock(in: ctx, timeString: hardware.timeString, rect: clockRect, theme: theme, driftX: driftX)

            if str.length > 0 && clockRect.minX > zone.minX + 18.0 {
                let divX = clockRect.minX - 2.0
                drawHairlineDivider(in: ctx, x: divX, height: zone.height)
                metricsRightEdge = divX - 7.0 + driftX * 0.5
            } else {
                return
            }
        }

        guard str.length > 0 else { return }
        let availableMetricsW = max(0.0, metricsRightEdge - (zone.minX + 2.0))
        guard availableMetricsW > 12.0 else { return }

        let totalW = min(availableMetricsW, ceil(str.size().width))
        let originX = snapHalfPt(max(zone.minX + 2.0, metricsRightEdge - totalW))
        let drawRect = CGRect(x: originX, y: 0, width: totalW + 2.0, height: zone.height)
        drawSingleLine(str, in: drawRect, alignment: .left)

        // Subtle razor-thin amber alert underline beneath "dGPU" badge when discrete GPU is awake
        if let range = dgpuRange {
            let prefix = str.attributedSubstring(from: NSRange(location: 0, length: range.location))
            let badge = str.attributedSubstring(from: range)
            let badgeX = snapHalfPt(originX + prefix.size().width)
            let badgeW = ceil(badge.size().width)
            if badgeX + badgeW <= metricsRightEdge + 2.0 {
                ctx.saveGState()
                ctx.setShadow(offset: .zero, blur: 3.5, color: BarRGBA.amber.withAlpha(0.75).nsColor.cgColor)
                ctx.setFillColor(red: BarRGBA.amber.r, green: BarRGBA.amber.g, blue: BarRGBA.amber.b, alpha: 0.95)
                ctx.fill(CGRect(x: badgeX, y: 4.5, width: badgeW, height: 1.5))
                ctx.restoreGState()
            }
        }
    }

    // MARK: - Modifier Layers (.ctrl / .fn / .cmd / .opt)

    private func drawModifierLayer(in ctx: CGContext, state: BarRenderState, driftX: CGFloat) {
        let zones = computeBaseZones(for: currentBounds, state: state)
        let tagW = zones.modifierTagWidth
        let h = currentBounds.height
        let themeCol = BarRGBA.themeAccent(for: state.theme)

        let tagLabel: String
        let tagAccent: BarRGBA
        let emptyPlaceholder: String
        switch state.activeLayer {
        case .ctrl:
            tagLabel = "⌃ SYS"
            tagAccent = themeCol
            emptyPlaceholder = "No system toggles"
        case .fn:
            tagLabel = "FN"
            tagAccent = themeCol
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
        let clockReserveW = pinnedClockWidth(for: state)
        if clockReserveW > 8.0, !state.hardware.timeString.isEmpty {
            let clockRect = CGRect(
                x: snapHalfPt(currentBounds.width - clockReserveW - 2.0),
                y: 0,
                width: clockReserveW,
                height: h
            )
            drawHairlineDivider(in: ctx, x: clockRect.minX - 2.0, height: h)
            drawPinnedClock(
                in: ctx,
                timeString: state.hardware.timeString,
                rect: clockRect,
                theme: state.theme,
                driftX: driftX
            )
        }

        guard !slots.isEmpty else {
            let emptyAttr = NSAttributedString(string: emptyPlaceholder, attributes: [
                .font: slotFont,
                .foregroundColor: BarRGBA.dimmed.nsColor
            ])
            let rightPad = clockReserveW > 8.0 ? (clockReserveW + 16.0) : 24.0
            drawSingleLine(emptyAttr, in: CGRect(x: tagW + 12.0, y: 0, width: max(20.0, currentBounds.width - tagW - rightPad), height: h), alignment: .center)
            return
        }

        let slotRects = computeModifierSlotRects(
            in: currentBounds,
            tagWidth: tagW,
            count: slots.count,
            clockReservedWidth: clockReserveW
        )
        for (index, pair) in zip(slots, slotRects).enumerated() {
            let (slot, rect) = pair
            let slotAccent = BarRGBA.parseHex(slot.accentHex, fallback: .crispWhite)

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

    // MARK: - HUD Centered Text Layer (Zero Redraws During Alpha Fade)

    private func redrawHUDTextOverlay(hud: HUDFeedback, theme: BarTheme) {
        let pxW = max(1, Int(round(currentBounds.width * backingScale)))
        let pxH = max(1, Int(round(currentBounds.height * backingScale)))
        guard let ctx = makeBitmapContext(widthPx: pxW, heightPx: pxH) else { return }

        ctx.scaleBy(x: backingScale, y: backingScale)
        ctx.clear(CGRect(origin: .zero, size: currentBounds.size))

        enum HUDLeadingIcon {
            case none
            case dot(BarRGBA)
            case headphones(BarRGBA)
        }

        let themeCol = BarRGBA.themeAccent(for: theme)
        let shadow = makeLegibilityShadow(blur: 6.0, alpha: 0.95)
        let str = NSMutableAttributedString()
        var leadingIcon: HUDLeadingIcon = .none

        switch hud {
        case .none:
            break

        case .volume(let level, let muted):
            if muted {
                leadingIcon = .dot(.red)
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
            leadingIcon = .dot(BarRGBA.parseHex(accentHex, fallback: themeCol))
            str.append(NSAttributedString(string: text, attributes: [
                .font: hudToastFont,
                .foregroundColor: BarRGBA.white.nsColor,
                .kern: 0.4 as NSNumber,
                .shadow: shadow
            ]))

        case .charging(let pct, let watts):
            str.append(NSAttributedString(string: "⚡ ", attributes: [
                .font: hudValueFont,
                .foregroundColor: BarRGBA.green.nsColor,
                .shadow: shadow
            ]))
            str.append(NSAttributedString(string: "\(max(0, min(100, pct)))%", attributes: [
                .font: hudValueFont,
                .foregroundColor: BarRGBA.white.nsColor,
                .shadow: shadow
            ]))
            if watts > 0.5 {
                let wattsStr = watts >= 10.0
                    ? String(format: "%.0fW", watts)
                    : String(format: "%.1fW", watts)
                str.append(NSAttributedString(string: " · ", attributes: [
                    .font: hudLabelFont,
                    .foregroundColor: BarRGBA.secondary.withAlpha(0.75).nsColor,
                    .shadow: shadow
                ]))
                str.append(NSAttributedString(string: wattsStr, attributes: [
                    .font: hudValueFont,
                    .foregroundColor: BarRGBA(0.45, 0.98, 0.65).nsColor,
                    .shadow: shadow
                ]))
            }

        case .audioOutput(let name):
            let pearlyCyan = BarRGBA(0.40, 0.92, 1.00)
            leadingIcon = .headphones(pearlyCyan)
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = trimmed.isEmpty ? "Audio Output" : trimmed
            str.append(NSAttributedString(string: displayName, attributes: [
                .font: hudLabelFont,
                .foregroundColor: BarRGBA.white.nsColor,
                .kern: 0.35 as NSNumber,
                .shadow: shadow
            ]))

        case .telemetryPeek(let text):
            let segments = text.components(separatedBy: " · ")
            for (idx, seg) in segments.enumerated() {
                if idx > 0 {
                    str.append(NSAttributedString(string: " · ", attributes: [
                        .font: hudPeekFont,
                        .foregroundColor: themeCol.withAlpha(0.55).nsColor,
                        .shadow: shadow
                    ]))
                }
                str.append(NSAttributedString(string: seg, attributes: [
                    .font: hudPeekFont,
                    .foregroundColor: BarRGBA.crispWhite.nsColor,
                    .shadow: shadow
                ]))
            }
        }

        if str.length > 0 {
            withAppKitContext(ctx) {
                let maxW = currentBounds.width - 56.0
                let measuredW = min(maxW, ceil(str.size().width))
                let iconOffset: CGFloat
                switch leadingIcon {
                case .none:        iconOffset = 0.0
                case .dot:         iconOffset = 12.0
                case .headphones:  iconOffset = 20.0
                }
                let totalW = measuredW + iconOffset
                let startX = snapHalfPt((currentBounds.width - totalW) * 0.5)

                switch leadingIcon {
                case .none:
                    break
                case .dot(let dotCol):
                    let dotR: CGFloat = 2.75
                    drawGlowingDot(
                        in: ctx,
                        center: CGPoint(x: startX + dotR, y: currentBounds.height * 0.5),
                        radius: dotR,
                        color: dotCol
                    )
                case .headphones(let glyphCol):
                    drawHeadphonesGlyph(
                        in: ctx,
                        center: CGPoint(x: startX + 6.5, y: currentBounds.height * 0.5),
                        color: glyphCol
                    )
                }

                drawSingleLine(
                    str,
                    in: CGRect(x: startX + iconOffset, y: 0, width: measuredW + 2.0, height: currentBounds.height),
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

    // MARK: - Vector & Typography Drawing Utilities

    private func drawHairlineDivider(in ctx: CGContext, x: CGFloat, height h: CGFloat) {
        let snappedX = snapHalfPt(x)
        ctx.setFillColor(red: BarRGBA.hairline.r, green: BarRGBA.hairline.g, blue: BarRGBA.hairline.b, alpha: 0.95)
        ctx.fill(CGRect(x: snappedX, y: (h - 14.0) * 0.5, width: 0.5, height: 14.0))
    }

    private func drawHairlineCapsule(
        in ctx: CGContext,
        rect: CGRect,
        accent: BarRGBA,
        fillAlpha: CGFloat,
        strokeAlpha: CGFloat
    ) {
        let r = rect.height * 0.5
        let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(red: accent.r, green: accent.g, blue: accent.b, alpha: fillAlpha)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(red: accent.r, green: accent.g, blue: accent.b, alpha: strokeAlpha)
        ctx.setLineWidth(0.75)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawGlowingDot(in ctx: CGContext, center: CGPoint, radius: CGFloat, color: BarRGBA) {
        ctx.setFillColor(red: color.r, green: color.g, blue: color.b, alpha: 0.30)
        ctx.fillEllipse(in: CGRect(
            x: center.x - radius * 2.1,
            y: center.y - radius * 2.1,
            width: radius * 4.2,
            height: radius * 4.2
        ))
        ctx.setFillColor(red: color.r, green: color.g, blue: color.b, alpha: 1.0)
        ctx.fillEllipse(in: CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2.0,
            height: radius * 2.0
        ))
    }

    private func drawHeadphonesGlyph(in ctx: CGContext, center: CGPoint, color: BarRGBA) {
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 4.5, color: color.withAlpha(0.75).nsColor.cgColor)
        ctx.setStrokeColor(red: color.r, green: color.g, blue: color.b, alpha: 0.96)
        ctx.setFillColor(red: color.r, green: color.g, blue: color.b, alpha: 0.96)
        ctx.setLineWidth(1.4)
        ctx.setLineCap(.round)

        // Semicircular top headband arc (unflipped CG: 0 -> pi counter-clockwise sweeps through +Y top)
        ctx.addArc(
            center: CGPoint(x: center.x, y: center.y - 0.6),
            radius: 4.8,
            startAngle: 0,
            endAngle: .pi,
            clockwise: false
        )
        ctx.strokePath()

        // Left & right rounded earcups
        let cupW: CGFloat = 2.4
        let cupH: CGFloat = 5.0
        let cupY = center.y - 4.8
        let leftCup = CGRect(x: center.x - 5.9, y: cupY, width: cupW, height: cupH)
        let rightCup = CGRect(x: center.x + 3.5, y: cupY, width: cupW, height: cupH)
        ctx.addPath(CGPath(roundedRect: leftCup, cornerWidth: 1.0, cornerHeight: 1.0, transform: nil))
        ctx.addPath(CGPath(roundedRect: rightCup, cornerWidth: 1.0, cornerHeight: 1.0, transform: nil))
        ctx.fillPath()
        ctx.restoreGState()
    }

    private func drawHeadTruncatedLine(
        _ text: String,
        font: NSFont,
        color: NSColor,
        shadow: NSShadow,
        in rect: CGRect
    ) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .shadow: shadow
        ]
        let full = NSAttributedString(string: text, attributes: attrs)
        if full.size().width <= rect.width {
            drawSingleLine(full, in: rect, alignment: .center)
            return
        }
        let chars = Array(text)
        var lo = 1
        var hi = chars.count
        var best = "…"
        while lo <= hi {
            let mid = (lo + hi) / 2
            let candidate = "…" + String(chars[(chars.count - mid)...])
            if NSAttributedString(string: candidate, attributes: attrs).size().width <= rect.width - 2.0 {
                best = candidate
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        drawSingleLine(NSAttributedString(string: best, attributes: attrs), in: rect, alignment: .center)
    }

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
