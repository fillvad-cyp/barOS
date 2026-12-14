import Foundation
import CoreGraphics
import AppKit
import QuartzCore

// MARK: - Section 1: Shared Data Types

public enum BarLayer: String, Equatable, Sendable {
    case base
    case ctrl
    case fn
    case cmd
    case opt
}

public enum BarTheme: String, Equatable, Sendable, Codable, CaseIterable {
    case cyberCyan
    case pureMono
    case amberCRT
    case emeraldMatrix
    case sakuraNeon

    public var displayName: String {
        switch self {
        case .cyberCyan: return "Cyber Cyan"
        case .pureMono: return "Pure Mono"
        case .amberCRT: return "Amber CRT"
        case .emeraldMatrix: return "Emerald Matrix"
        case .sakuraNeon: return "Sakura Neon"
        }
    }

    public var accentHex: String {
        switch self {
        case .cyberCyan: return "#38BDF8"
        case .pureMono: return "#F8FAFC"
        case .amberCRT: return "#F59E0B"
        case .emeraldMatrix: return "#22C55E"
        case .sakuraNeon: return "#F472B6"
        }
    }

    public func next() -> BarTheme {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .cyberCyan }
        return all[(idx + 1) % all.count]
    }
}

public enum MicroFXMode: String, Equatable, Sendable, Codable, CaseIterable {
    case shortcutsAndEnter
    case fullKeylight
    case off

    public var displayName: String {
        switch self {
        case .shortcutsAndEnter: return "Shortcuts & Enter"
        case .fullKeylight: return "Full Keylight Horizon"
        case .off: return "Off"
        }
    }

    public var shortLabel: String {
        switch self {
        case .shortcutsAndEnter: return "FX: Smart"
        case .fullKeylight: return "FX: Keys"
        case .off: return "FX: Off"
        }
    }

    public func next() -> MicroFXMode {
        switch self {
        case .shortcutsAndEnter: return .fullKeylight
        case .fullKeylight: return .off
        case .off: return .shortcutsAndEnter
        }
    }
}

public enum MicroFXKind: Int32, Equatable, Sendable {
    case enterWave = 1
    case cmdEnterWave = 2
    case copyIn = 3
    case pasteOut = 4
    case saveGlint = 5
    case undoSweep = 6
    case closeCollapse = 7
    case shutter = 8
    case keySpark = 9
    case languageSweep = 10
    case appGlint = 11
}

public struct MicroFXPulse: Equatable, Sendable {
    public var id: UInt64
    public var kind: MicroFXKind
    public var x: Float
    public var width: Float
    public var accentHex: String
    public var timestamp: TimeInterval
    public var duration: TimeInterval

    public init(
        id: UInt64,
        kind: MicroFXKind,
        x: Float = 0.5,
        width: Float = 0.06,
        accentHex: String = "#38BDF8",
        timestamp: TimeInterval = Date().timeIntervalSince1970,
        duration: TimeInterval = 0.44
    ) {
        self.id = id
        self.kind = kind
        self.x = x
        self.width = width
        self.accentHex = accentHex
        self.timestamp = timestamp
        self.duration = duration
    }
}

// MARK: - Musical Instruments & Live DJ Jam Sync

public enum InstrumentKind: String, Equatable, Sendable, Codable, CaseIterable {
    case piano
    case drums
    case guitar
    case theremin
    case dj

    public var shortLabel: String {
        switch self {
        case .piano: return "Keys"
        case .drums: return "Drums"
        case .guitar: return "Guitar"
        case .theremin: return "Laser"
        case .dj: return "DJ"
        }
    }

    public var displayName: String {
        switch self {
        case .piano: return "Пианино (Piano)"
        case .drums: return "Барабаны (Drum Pads)"
        case .guitar: return "Гитара / Бас (Guitar)"
        case .theremin: return "Терменвокс (Laser Ribbon)"
        case .dj: return "DJ-Пульт (Beat & Key FX)"
        }
    }

    public var emoji: String {
        switch self {
        case .piano: return "🎹"
        case .drums: return "🥁"
        case .guitar: return "🎸"
        case .theremin: return "✨"
        case .dj: return "🎛️"
        }
    }

    public func next() -> InstrumentKind {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .piano }
        return all[(idx + 1) % all.count]
    }
}

public enum PianoPatch: String, Equatable, Sendable, Codable, CaseIterable {
    case electricPiano
    case neonSynth
    case chiptune

    public var shortLabel: String {
        switch self {
        case .electricPiano: return "EP"
        case .neonSynth: return "SYN"
        case .chiptune: return "8B"
        }
    }

    public var displayName: String {
        switch self {
        case .electricPiano: return "Warm Rhodes EP"
        case .neonSynth: return "Neon OLED Synth"
        case .chiptune: return "Retro 8-Bit"
        }
    }

    public func next() -> PianoPatch {
        switch self {
        case .electricPiano: return .neonSynth
        case .neonSynth: return .chiptune
        case .chiptune: return .electricPiano
        }
    }
}

public enum DrumKit: String, Equatable, Sendable, Codable, CaseIterable {
    case kit808
    case kit909

    public var shortLabel: String {
        switch self {
        case .kit808: return "808"
        case .kit909: return "909"
        }
    }

    public var displayName: String {
        switch self {
        case .kit808: return "Classic TR-808"
        case .kit909: return "Electro 909"
        }
    }

    public func next() -> DrumKit {
        self == .kit808 ? .kit909 : .kit808
    }
}

public enum GuitarTone: String, Equatable, Sendable, Codable, CaseIterable {
    case acoustic
    case bass

    public var shortLabel: String {
        switch self {
        case .acoustic: return "ACU"
        case .bass: return "BASS"
        }
    }

    public var displayName: String {
        switch self {
        case .acoustic: return "Acoustic Pluck"
        case .bass: return "Funk Electric Bass"
        }
    }

    public func next() -> GuitarTone {
        self == .acoustic ? .bass : .acoustic
    }
}

public enum ThereminTone: String, Equatable, Sendable, Codable, CaseIterable {
    case pad
    case lead

    public var shortLabel: String {
        switch self {
        case .pad: return "PAD"
        case .lead: return "LEAD"
        }
    }

    public var displayName: String {
        switch self {
        case .pad: return "Ambient Space Pad"
        case .lead: return "Sci-Fi Theremin Lead"
        }
    }

    public func next() -> ThereminTone {
        self == .pad ? .lead : .pad
    }
}

public struct ThereminTouchPoint: Equatable, Sendable {
    public var id: UInt64
    public var x: Float
    public var y: Float

    public init(id: UInt64, x: Float, y: Float) {
        self.id = id
        self.x = x
        self.y = y
    }
}

/// Real-time DJ Jam Sync state detected from system audio (Yandex Music web/app, Spotify, YouTube)
/// via CoreAudio Process Tap (excluding BarOS's own synth) or manual tap-tempo fallback.
public struct JamSyncState: Equatable, Sendable {
    public static let pitchClassNames: [String] = [
        "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"
    ]

    public var syncEnabled: Bool = true
    public var autoTuneEnabled: Bool = true
    public var beatQuantizeEnabled: Bool = true

    /// True while CoreAudio Process Tap is live and streaming system audio.
    public var audioTapActive: Bool = false
    /// True when active music above noise floor is detected in the system audio tap.
    public var musicDetected: Bool = false

    /// Locked BPM (65..180).
    public var bpm: Double = 120.0
    /// Root pitch class `0...11` (`0=C, 9=A`).
    public var keyRoot: Int = 9
    /// `true` = Natural Minor, `false` = Major.
    public var isMinor: Bool = true
    /// Timestamp (Unix epoch seconds) of the most recent detected beat onset (drives OLED beat pulse).
    public var lastBeatTimestamp: TimeInterval = 0
    /// Beat index in 4/4 bar (`0, 1, 2, 3`; `0` = downbeat!).
    public var beatIndex: Int = 0
    /// Live bass/music energy `0...1` for OLED beat-edge breathing.
    public var liveEnergy: Float = 0

    public init() {}

    public var keyDisplayName: String {
        let idx = ((keyRoot % 12) + 12) % 12
        return Self.pitchClassNames[idx] + (isMinor ? "m" : "")
    }

    /// Semitone intervals for the active diatonic scale (Major or Natural Minor).
    public var scaleIntervals: [Int] {
        isMinor ? [0, 2, 3, 5, 7, 8, 10] : [0, 2, 4, 5, 7, 9, 11]
    }

    /// Pentatonic intervals for guitar fretboard auto-transposition (zero wrong notes!).
    public var pentatonicIntervals: [Int] {
        isMinor ? [0, 3, 5, 7, 10] : [0, 2, 4, 7, 9]
    }

    public func isInScale(midiNote: Int) -> Bool {
        let rel = (((midiNote - keyRoot) % 12) + 12) % 12
        return scaleIntervals.contains(rel)
    }

    /// Autotunes any MIDI note cleanly to the nearest scale degree of the current musical key.
    public func quantizeMidiNote(_ midiNote: Int) -> Int {
        let rel = (((midiNote - keyRoot) % 12) + 12) % 12
        if scaleIntervals.contains(rel) {
            return midiNote
        }
        var bestDelta = 0
        var bestAbs = 99
        for iv in scaleIntervals {
            for shift in [-12, 0, 12] {
                let d = (iv + shift) - rel
                if abs(d) < bestAbs {
                    bestAbs = abs(d)
                    bestDelta = d
                }
            }
        }
        return max(24, min(108, midiNote + bestDelta))
    }

    /// Autotunes a continuous MIDI pitch float (e.g. Theremin) onto the nearest scale note.
    public func quantizeContinuousMidi(_ midiFloat: Double) -> Double {
        let nearestInt = Int(midiFloat.rounded())
        return Double(quantizeMidiNote(nearestInt))
    }
}

public struct InstrumentState: Equatable, Sendable {
    public var isActive: Bool = false
    public var kind: InstrumentKind = .piano

    // Live DJ Jam Sync (Auto BPM + Auto Key + Autotune + Beat Quantize)
    public var jam: JamSyncState = JamSyncState()

    // Piano (2 octaves: 24 semitones)
    public var baseOctave: Int = 4
    public var pianoPatch: PianoPatch = .electricPiano
    public var activeNotes: Set<Int> = []
    public var recentNoteReleases: [Int: TimeInterval] = [:]

    // Drums (8 pads: indices 0...7)
    public var drumKit: DrumKit = .kit808
    public var activeDrumPads: Set<Int> = []
    public var recentDrumHits: [Int: TimeInterval] = [:]

    // Guitar (12 pentatonic frets: indices 0...11, auto-transposed to jam key!)
    public var guitarTone: GuitarTone = .acoustic
    public var activeGuitarFrets: Set<Int> = []
    public var recentGuitarPlucks: [Int: TimeInterval] = [:]

    // Theremin / Laser Ribbon (multi-touch continuous XY + Autotune snap!)
    public var thereminTone: ThereminTone = .pad
    public var thereminPoints: [ThereminTouchPoint] = []
    public var lastThereminReleaseX: Float = -1
    public var lastThereminReleaseTime: TimeInterval = 0

    // DJ Performance Pads (8 beat & key-synced live FX pads: indices 0...7)
    public var activeDJPads: Set<Int> = []
    public var recentDJHits: [Int: TimeInterval] = [:]

    public init() {}

    public var activeToneShortLabel: String {
        switch kind {
        case .piano: return pianoPatch.shortLabel
        case .drums: return drumKit.shortLabel
        case .guitar: return guitarTone.shortLabel
        case .theremin: return thereminTone.shortLabel
        case .dj: return jam.keyDisplayName
        }
    }
}

public struct TelemetryVisibility: Equatable, Sendable, Codable {
    public var showTemp: Bool = true
    public var showWatts: Bool = true
    public var showCPU: Bool = false
    public var showFan: Bool = false
    public var showGPU: Bool = true
    public var showLayout: Bool = true
    public var showBattery: Bool = true
    public var showClock: Bool = true

    public init(
        showTemp: Bool = true,
        showWatts: Bool = true,
        showCPU: Bool = false,
        showFan: Bool = false,
        showGPU: Bool = true,
        showLayout: Bool = true,
        showBattery: Bool = true,
        showClock: Bool = true
    ) {
        self.showTemp = showTemp
        self.showWatts = showWatts
        self.showCPU = showCPU
        self.showFan = showFan
        self.showGPU = showGPU
        self.showLayout = showLayout
        self.showBattery = showBattery
        self.showClock = showClock
    }
}

public enum HUDFeedback: Equatable, Sendable {
    case none
    case volume(level: Float, muted: Bool)
    case brightness(level: Float)
    case toast(text: String, accentHex: String)
    case charging(pct: Int, watts: Double)
    case audioOutput(name: String)
    case telemetryPeek(text: String)
}

public enum HandyMode: String, Equatable, Sendable {
    case hidden
    case recording
    case transcribing
    case processing
}

public enum HandyDisplayStyle: String, Equatable, Sendable, Codable, CaseIterable {
    case split
    case edge
    case full

    public var displayName: String {
        switch self {
        case .split: return "Dynamic Island (Split)"
        case .edge: return "Ambient Edge Wave"
        case .full: return "Full Cinema Aurora"
        }
    }

    public func next() -> HandyDisplayStyle {
        switch self {
        case .split: return .edge
        case .edge: return .full
        case .full: return .split
        }
    }
}

public struct HandyPostAction: Equatable, Sendable {
    public var preview: String
    public var timestamp: TimeInterval

    public init(preview: String, timestamp: TimeInterval) {
        self.preview = preview
        self.timestamp = timestamp
    }
}

public struct HandyVisualState: Equatable, Sendable {
    public var mode: HandyMode = .hidden
    public var levels: [Float] = Array(repeating: 0, count: 16)
    public var displayStyle: HandyDisplayStyle = .split
    public var startedAt: TimeInterval = 0
    public var activePreset: String = "Clean"
    public var availablePresets: [String] = ["Raw", "Clean", "EN"]
    public var partialText: String = ""
    public var postAction: HandyPostAction? = nil

    public init() {}

    public init(
        mode: HandyMode,
        levels: [Float] = Array(repeating: 0, count: 16),
        displayStyle: HandyDisplayStyle = .split,
        startedAt: TimeInterval = 0,
        activePreset: String = "Clean",
        availablePresets: [String] = ["Raw", "Clean", "EN"],
        partialText: String = "",
        postAction: HandyPostAction? = nil
    ) {
        self.mode = mode
        self.levels = levels
        self.displayStyle = displayStyle
        self.startedAt = startedAt
        self.activePreset = activePreset
        self.availablePresets = availablePresets
        self.partialText = partialText
        self.postAction = postAction
    }
}

public enum AgentActivityState: String, Equatable, Sendable {
    case idle
    case thinking
    case coding
    case waiting
    case done
    case error
}

public struct AgentStatusSnapshot: Equatable, Sendable {
    public var source: String
    public var name: String
    public var state: AgentActivityState
    public var detail: String
    public var activeCount: Int
    public var progress: Double?
    public var accentHex: String
    public var timestamp: TimeInterval

    public init(
        source: String,
        name: String,
        state: AgentActivityState,
        detail: String = "",
        activeCount: Int = 1,
        progress: Double? = nil,
        accentHex: String = "#38BDF8",
        timestamp: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.source = source
        self.name = name
        self.state = state
        self.detail = detail
        self.activeCount = activeCount
        self.progress = progress
        self.accentHex = accentHex
        self.timestamp = timestamp
    }
}

public struct HardwareSnapshot: Equatable, Sendable {
    public var cpuTempC: Double = 0
    public var fanRPM: Int = 0
    public var batteryWatts: Double = 0
    public var systemWatts: Double = 0
    public var batteryPct: Int = 0
    public var isCharging: Bool = false
    public var timeRemainingMin: Int = -1
    public var cpuLoadPct: Int = 0
    public var ramUsedGB: Double = 0
    public var ramTotalGB: Double = 0
    public var hasDualGPU: Bool = false
    public var dgpuActive: Bool = false
    public var inputSourceLabel: String = ""
    public var micInUseByApp: Bool = false
    public var micMuted: Bool = false
    public var audioOutputName: String = ""
    public var timeString: String = ""
    public init() {}

    public init(
        cpuTempC: Double,
        fanRPM: Int = 0,
        batteryWatts: Double = 0,
        systemWatts: Double = 0,
        batteryPct: Int = 0,
        isCharging: Bool = false,
        timeRemainingMin: Int = -1,
        cpuLoadPct: Int = 0,
        ramUsedGB: Double = 0,
        ramTotalGB: Double = 0,
        hasDualGPU: Bool = false,
        dgpuActive: Bool = false,
        inputSourceLabel: String = "",
        micInUseByApp: Bool = false,
        micMuted: Bool = false,
        audioOutputName: String = "",
        timeString: String = ""
    ) {
        self.cpuTempC = cpuTempC
        self.fanRPM = fanRPM
        self.batteryWatts = batteryWatts
        self.systemWatts = systemWatts
        self.batteryPct = batteryPct
        self.isCharging = isCharging
        self.timeRemainingMin = timeRemainingMin
        self.cpuLoadPct = cpuLoadPct
        self.ramUsedGB = ramUsedGB
        self.ramTotalGB = ramTotalGB
        self.hasDualGPU = hasDualGPU
        self.dgpuActive = dgpuActive
        self.inputSourceLabel = inputSourceLabel
        self.micInUseByApp = micInUseByApp
        self.micMuted = micMuted
        self.audioOutputName = audioOutputName
        self.timeString = timeString
    }
}

public struct MediaSnapshot: Equatable, Sendable {
    public var title: String = ""
    public var artist: String = ""
    public var appName: String = ""
    public var isPlaying: Bool = false
    public var progress: Double = 0
    public var duration: Double = 0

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
    public var app: String
    public var title: String
    public var unread: Int
    public var accentHex: String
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
    public var value: Double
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
    public var name: String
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
    public var id: String
    public var label: String
    public var accentHex: String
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

public struct BarRenderState: Equatable, Sendable {
    public var activeLayer: BarLayer = .base
    public var theme: BarTheme = .cyberCyan
    public var microFXMode: MicroFXMode = .shortcutsAndEnter
    public var showInstrumentButton: Bool = true
    public var telemetryConfig: TelemetryVisibility = TelemetryVisibility()
    public var useFahrenheit: Bool = false
    public var needsVirtualEsc: Bool = false
    public var enableTouchRipple: Bool = true

    public var hud: HUDFeedback = .none
    public var hudAlpha: Float = 0
    public var instrument: InstrumentState = InstrumentState()
    public var handy: HandyVisualState = HandyVisualState()
    public var hardware: HardwareSnapshot = HardwareSnapshot()
    public var media: MediaSnapshot = MediaSnapshot()
    public var notification: BarNotification? = nil
    public var agent: AgentStatusSnapshot? = nil
    public var progress: BarProgress? = nil

    public var apps: [QuickAppItem] = []
    public var ctrlSlots: [BarActionSlot] = []
    public var fnSlots: [BarActionSlot] = []
    public var cmdSlots: [BarActionSlot] = []
    public var optSlots: [BarActionSlot] = []
    public var frontmostAppName: String = ""

    public var touchX: Float = -1
    public var touchCount: Int = 0
    public var lastTapX: Float = -1
    public var lastTapTimestamp: TimeInterval = 0
    public var layoutFlashTimestamp: TimeInterval = 0
    public var layoutFlashAccentHex: String = "#38BDF8"
    public var fxPulses: [MicroFXPulse] = []

    public var demoAuroraActive: Bool = false
    public var animationTime: Double = 0

    public init() {}
}

// MARK: - Section 3: Renderer Contract Protocols & Hit Targets

public enum BarHitTarget: Equatable, Sendable {
    case none
    case virtualEsc
    case app(bundleId: String)
    case mediaScrub(normalizedProgress: Double)
    case mediaPlayPause
    case notification(app: String)
    case agent(source: String)
    case micGuardToggle
    case telemetryPeek
    case instrumentToggle
    case instrumentExit
    case instrumentSelect(InstrumentKind)
    case instrumentOctaveDown
    case instrumentOctaveUp
    case instrumentToneCycle
    case instrumentJamSyncToggle
    case instrumentAutoTuneToggle
    case pianoKey(midiNote: Int)
    case drumPad(index: Int)
    case guitarFret(index: Int)
    case thereminSurface(normX: Float, normY: Float)
    case djPad(index: Int)
    case handyControl(action: String)
    case actionSlot(id: String)
}

public protocol BarRendererProtocol: AnyObject {
    func attach(to view: NSView)
    func layout(bounds: CGRect)
    func render(state: BarRenderState, dt: Double)
    func hitTestAction(at point: CGPoint, state: BarRenderState) -> BarHitTarget
}

// MARK: - System Delegate & Thread-Safe State Store

public protocol BarSystemDelegate: AnyObject {
    func adjustVolume(delta: Float) -> (level: Float, muted: Bool)
    func adjustBrightness(delta: Float) -> Float
    func togglePlayPause()
    func nextTrack()
    func previousTrack()
    func seekMedia(normalizedProgress: Double)
    func activateApp(bundleId: String)
    func executeAction(id: String)
    func openNotificationApp(_ app: String)
    func pressEscape()
    func toggleMicMute()
    func showTelemetryPeek()
    func openAgentApp(_ source: String)
    func handleHandyControl(_ action: String)
    func handleThreeFingerTap()
    func handleFourFingerTap()
    func handleAppLongPress(bundleId: String)

    // Musical Instruments & Live DJ Jam Sync
    func toggleInstrumentMode()
    func openInstrumentMode(_ kind: InstrumentKind)
    func exitInstrumentMode()
    func selectInstrument(_ kind: InstrumentKind)
    func instrumentShiftOctave(delta: Int)
    func instrumentCycleTone()
    func instrumentToggleJamSync()
    func instrumentToggleAutoTune()
    func pianoNoteOn(midiNote: Int, velocity: Float)
    func pianoNoteOff(midiNote: Int)
    func drumPadHit(index: Int, velocity: Float)
    func drumPadRelease(index: Int)
    func guitarPluck(fret: Int, velocity: Float)
    func guitarRelease(fret: Int)
    func thereminVoiceBegan(id: UInt64, normX: Float, normY: Float)
    func thereminVoiceMoved(id: UInt64, normX: Float, normY: Float)
    func thereminVoiceEnded(id: UInt64)
    func djPadPress(index: Int, velocity: Float)
    func djPadRelease(index: Int)
}

public extension BarSystemDelegate {
    func nextTrack() {}
    func previousTrack() {}
    func pressEscape() {}
    func toggleMicMute() {}
    func showTelemetryPeek() {}
    func openAgentApp(_ source: String) {}
    func handleHandyControl(_ action: String) {}
    func handleThreeFingerTap() {}
    func handleFourFingerTap() {}
    func handleAppLongPress(bundleId: String) {}
    func toggleInstrumentMode() {}
    func openInstrumentMode(_ kind: InstrumentKind) {}
    func exitInstrumentMode() {}
    func selectInstrument(_ kind: InstrumentKind) {}
    func instrumentShiftOctave(delta: Int) {}
    func instrumentCycleTone() {}
    func instrumentToggleJamSync() {}
    func instrumentToggleAutoTune() {}
    func pianoNoteOn(midiNote: Int, velocity: Float) {}
    func pianoNoteOff(midiNote: Int) {}
    func drumPadHit(index: Int, velocity: Float) {}
    func drumPadRelease(index: Int) {}
    func guitarPluck(fret: Int, velocity: Float) {}
    func guitarRelease(fret: Int) {}
    func thereminVoiceBegan(id: UInt64, normX: Float, normY: Float) {}
    func thereminVoiceMoved(id: UInt64, normX: Float, normY: Float) {}
    func thereminVoiceEnded(id: UInt64) {}
    func djPadPress(index: Int, velocity: Float) {}
    func djPadRelease(index: Int) {}
}

public struct TransientAnimationSnapshot: Equatable, Sendable {
    public let hadHUD: HUDFeedback
    public let hadDemoAurora: Bool

    public var wasActive: Bool {
        hadHUD != .none || hadDemoAurora
    }

    public init(hadHUD: HUDFeedback = .none, hadDemoAurora: Bool = false) {
        self.hadHUD = hadHUD
        self.hadDemoAurora = hadDemoAurora
    }
}

private struct UncheckedStateMutator: @unchecked Sendable {
    let apply: (inout BarRenderState) -> Void
}

public final class BarStateStore: @unchecked Sendable {
    public static let shared = BarStateStore()

    public static let hudFadeDuration: TimeInterval = 0.28
    public static let notificationPulseDuration: TimeInterval = 8.0
    public static let touchRippleDuration: TimeInterval = 0.28
    public static let layoutFlashDuration: TimeInterval = 0.42
    public static let handyPostActionDuration: TimeInterval = 5.5
    public static let agentPulseDuration: TimeInterval = 6.0
    public static let instrumentGlowDecayDuration: TimeInterval = 0.38
    public static let jamBeatPulseDuration: TimeInterval = 0.26
    public static let maxFXPulses: Int = 8

    private let lock = NSLock()
    private var _state = BarRenderState()
    private var nextFXPulseID: UInt64 = 1

    private var hudEnvelopeActive: Bool = false
    private var hudHoldUntil: CFTimeInterval = 0
    private var hudFallbackScheduled: Bool = false
    private var hudFallbackWorkItem: DispatchWorkItem?
    private var extraObservers: [UUID: @Sendable (Bool) -> Void] = [:]

    public var state: BarRenderState {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    public weak var systemDelegate: BarSystemDelegate?
    public var onStateChanged: ((_ needsContinuousAnimation: Bool) -> Void)?

    public init() {}

    @discardableResult
    public func addStateObserver(_ handler: @escaping @Sendable (Bool) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        extraObservers[id] = handler
        lock.unlock()
        return id
    }

    public func removeObserver(_ id: UUID) {
        removeStateObserver(id)
    }

    public func removeStateObserver(_ id: UUID) {
        lock.lock()
        extraObservers.removeValue(forKey: id)
        lock.unlock()
    }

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

    public func emitFX(
        _ kind: MicroFXKind,
        x: Float = 0.5,
        width: Float = 0.06,
        accentHex: String? = nil,
        duration: TimeInterval? = nil
    ) {
        let now = Date().timeIntervalSince1970
        let defaultDuration: TimeInterval
        switch kind {
        case .enterWave: defaultDuration = 0.48
        case .cmdEnterWave: defaultDuration = 0.56
        case .copyIn: defaultDuration = 0.44
        case .pasteOut: defaultDuration = 0.44
        case .saveGlint: defaultDuration = 0.42
        case .undoSweep: defaultDuration = 0.40
        case .closeCollapse: defaultDuration = 0.34
        case .shutter: defaultDuration = 0.32
        case .keySpark: defaultDuration = 0.34
        case .languageSweep: defaultDuration = 0.44
        case .appGlint: defaultDuration = 0.38
        }
        let dur = max(0.15, min(1.2, duration ?? defaultDuration))
        let clampedX = max(0.0, min(1.0, x))
        let clampedW = max(0.015, min(0.6, width))

        update { [weak self] state in
            guard let self else { return }
            let resolvedHex = accentHex ?? state.theme.accentHex
            state.fxPulses.removeAll { now - $0.timestamp >= $0.duration }
            self.lock.lock()
            let pulseID = self.nextFXPulseID
            self.nextFXPulseID &+= 1
            self.lock.unlock()

            state.fxPulses.append(MicroFXPulse(
                id: pulseID,
                kind: kind,
                x: clampedX,
                width: clampedW,
                accentHex: resolvedHex,
                timestamp: now,
                duration: dur
            ))
            if state.fxPulses.count > Self.maxFXPulses {
                state.fxPulses.removeFirst(state.fxPulses.count - Self.maxFXPulses)
            }
        }
    }

    public func triggerTouchRipple(normalizedX: Float) {
        let clamped = max(0.0, min(1.0, normalizedX))
        let now = Date().timeIntervalSince1970
        update { state in
            guard state.enableTouchRipple else { return }
            state.lastTapX = clamped
            state.lastTapTimestamp = now
        }
    }

    public func triggerLayoutFlash(accentHex: String) {
        let now = Date().timeIntervalSince1970
        update { state in
            state.layoutFlashTimestamp = now
            state.layoutFlashAccentHex = accentHex
        }
        emitFX(.languageSweep, x: 0.90, width: 0.14, accentHex: accentHex, duration: 0.44)
    }

    public func showHUD(_ hud: HUDFeedback, holdSeconds: Double = 1.1) {
        if Thread.isMainThread {
            performShowHUDOnMain(hud, holdSeconds: holdSeconds)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.performShowHUDOnMain(hud, holdSeconds: holdSeconds)
            }
        }
    }

    /// Returns `true` when any transient HUD overlay (toast, volume/brightness slider, charging wave,
    /// audio output wave, telemetry peek) or Demo Aurora animation is currently visible.
    public var hasTransientAnimation: Bool {
        lock.lock()
        let active = (_state.hud != .none && _state.hudAlpha > 0.001) || _state.demoAuroraActive
        lock.unlock()
        return active
    }

    /// Immediately cancels any active transient HUD overlay or Demo Aurora animation so a tap
    /// can skip straight to the settled underlying layer and execute the tapped action in one tap.
    @discardableResult
    public func dismissTransientAnimations() -> TransientAnimationSnapshot {
        if Thread.isMainThread {
            return performDismissTransientAnimationsOnMain()
        } else {
            return DispatchQueue.main.sync {
                performDismissTransientAnimationsOnMain()
            }
        }
    }

    public func needsContinuousAnimation() -> Bool {
        let current = state
        return Self.evaluateContinuousAnimation(for: current)
    }

    internal func advanceAnimation(dt: Double) -> BarRenderState {
        let clampedDt = max(0.0, min(dt, 0.1))
        let nowEpoch = Date().timeIntervalSince1970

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
                    next.hudAlpha = remaining * remaining * (3.0 - 2.0 * remaining)
                }
            }
        }

        if !next.fxPulses.isEmpty {
            next.fxPulses.removeAll { nowEpoch - $0.timestamp >= $0.duration }
        }

        if !next.instrument.recentNoteReleases.isEmpty {
            next.instrument.recentNoteReleases = next.instrument.recentNoteReleases.filter {
                nowEpoch - $0.value < Self.instrumentGlowDecayDuration
            }
        }
        if !next.instrument.recentDrumHits.isEmpty {
            next.instrument.recentDrumHits = next.instrument.recentDrumHits.filter {
                nowEpoch - $0.value < Self.instrumentGlowDecayDuration
            }
        }
        if !next.instrument.recentGuitarPlucks.isEmpty {
            next.instrument.recentGuitarPlucks = next.instrument.recentGuitarPlucks.filter {
                nowEpoch - $0.value < Self.instrumentGlowDecayDuration
            }
        }
        if !next.instrument.recentDJHits.isEmpty {
            next.instrument.recentDJHits = next.instrument.recentDJHits.filter {
                nowEpoch - $0.value < Self.instrumentGlowDecayDuration
            }
        }
        if next.instrument.lastThereminReleaseTime > 0 &&
           nowEpoch - next.instrument.lastThereminReleaseTime >= Self.instrumentGlowDecayDuration {
            next.instrument.lastThereminReleaseTime = 0
            next.instrument.lastThereminReleaseX = -1
        }

        if let post = next.handy.postAction {
            if nowEpoch - post.timestamp >= Self.handyPostActionDuration {
                next.handy.postAction = nil
            }
        }

        lock.lock()
        _state = next
        lock.unlock()

        return next
    }

    // MARK: - Private Helpers (Main Thread)

    private func notifyObservers(needsAnim: Bool) {
        onStateChanged?(needsAnim)
        lock.lock()
        let observers = Array(extraObservers.values)
        lock.unlock()
        for observer in observers {
            observer(needsAnim)
        }
    }

    private func performUpdateOnMain(_ mutate: (inout BarRenderState) -> Void) {
        lock.lock()
        let previous = _state
        var next = previous
        lock.unlock()

        mutate(&next)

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
        notifyObservers(needsAnim: needsAnim)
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
        notifyObservers(needsAnim: needsAnim)
    }

    private func performDismissTransientAnimationsOnMain() -> TransientAnimationSnapshot {
        lock.lock()
        let previous = _state
        var next = previous
        lock.unlock()

        let hadHUD: HUDFeedback = (previous.hud != .none && previous.hudAlpha > 0.001) ? previous.hud : .none
        let hadDemo = previous.demoAuroraActive
        let snapshot = TransientAnimationSnapshot(hadHUD: hadHUD, hadDemoAurora: hadDemo)

        let needsClear = hadHUD != .none
            || hadDemo
            || previous.hud != .none
            || previous.hudAlpha > 0
            || hudEnvelopeActive

        guard needsClear else {
            return snapshot
        }

        next.hud = .none
        next.hudAlpha = 0
        next.demoAuroraActive = false
        hudEnvelopeActive = false
        cancelHUDFallback()

        lock.lock()
        _state = next
        lock.unlock()

        let needsAnim = Self.evaluateContinuousAnimation(for: next)
        notifyObservers(needsAnim: needsAnim)
        return snapshot
    }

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

            self.notifyObservers(needsAnim: Self.evaluateContinuousAnimation(for: next))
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

        let now = Date().timeIntervalSince1970

        if state.instrument.isActive {
            let inst = state.instrument
            if !inst.activeNotes.isEmpty || !inst.activeDrumPads.isEmpty ||
               !inst.activeGuitarFrets.isEmpty || !inst.activeDJPads.isEmpty ||
               !inst.thereminPoints.isEmpty {
                return true
            }
            if inst.recentNoteReleases.values.contains(where: { now - $0 < instrumentGlowDecayDuration }) { return true }
            if inst.recentDrumHits.values.contains(where: { now - $0 < instrumentGlowDecayDuration }) { return true }
            if inst.recentGuitarPlucks.values.contains(where: { now - $0 < instrumentGlowDecayDuration }) { return true }
            if inst.recentDJHits.values.contains(where: { now - $0 < instrumentGlowDecayDuration }) { return true }
            if inst.lastThereminReleaseTime > 0 && now - inst.lastThereminReleaseTime < instrumentGlowDecayDuration {
                return true
            }
            if inst.jam.syncEnabled && inst.jam.musicDetected && inst.jam.lastBeatTimestamp > 0 &&
               now - inst.jam.lastBeatTimestamp < jamBeatPulseDuration {
                return true
            }
        }

        if state.fxPulses.contains(where: { let age = now - $0.timestamp; return age >= -0.05 && age < $0.duration }) {
            return true
        }

        if state.enableTouchRipple && state.lastTapTimestamp > 0 {
            let rippleAge = now - state.lastTapTimestamp
            if rippleAge >= -0.05 && rippleAge < touchRippleDuration {
                return true
            }
        }

        if state.layoutFlashTimestamp > 0 {
            let flashAge = now - state.layoutFlashTimestamp
            if flashAge >= -0.05 && flashAge < layoutFlashDuration {
                return true
            }
        }

        if let notification = state.notification, notification.unread > 0 {
            let age = now - notification.timestamp
            if age >= -1.0 && age < notificationPulseDuration {
                return true
            }
        }

        if let agent = state.agent {
            switch agent.state {
            case .waiting, .done, .error:
                let age = now - agent.timestamp
                if age >= -1.0 && age < agentPulseDuration {
                    return true
                }
            case .thinking, .coding, .idle:
                break
            }
        }

        return false
    }
}
