import Foundation

/// Persisted user configuration loaded from `~/.config/baros/config.json`.
/// Zero idle overhead: loaded once at launch and updated on explicit save or IPC reload.
public struct BarCustomSlotConfig: Codable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var accentHex: String
    public var shortcutKeyCode: Int?
    public var shortcutModifiers: [String]?
    public var shellCommand: String?

    public init(
        id: String,
        label: String,
        accentHex: String = "#E5E7EB",
        shortcutKeyCode: Int? = nil,
        shortcutModifiers: [String]? = nil,
        shellCommand: String? = nil
    ) {
        self.id = id
        self.label = label
        self.accentHex = accentHex
        self.shortcutKeyCode = shortcutKeyCode
        self.shortcutModifiers = shortcutModifiers
        self.shellCommand = shellCommand
    }
}

public struct BarConfigData: Codable, Equatable, Sendable {
    public var theme: BarTheme = .cyberCyan
    public var hardwareLayerModifier: String = "control"
    public var handyDisplayStyle: HandyDisplayStyle = .split
    public var microFXMode: MicroFXMode = .shortcutsAndEnter

    // Musical Instruments & Live DJ Jam Sync
    public var selectedInstrument: InstrumentKind = .piano
    public var pianoPatch: PianoPatch = .electricPiano
    public var drumKit: DrumKit = .kit808
    public var guitarTone: GuitarTone = .acoustic
    public var thereminTone: ThereminTone = .pad
    public var showInstrumentButton: Bool = true
    public var jamSyncEnabled: Bool = true
    public var jamAutoTuneEnabled: Bool = true
    public var jamBeatQuantizeEnabled: Bool = true
    public var jamManualBPM: Double = 120.0
    public var jamManualRoot: Int = 9       // 9 = A (Am default)
    public var jamManualIsMinor: Bool = true

    public var use24HourClock: Bool = true
    public var useFahrenheit: Bool = false
    public var clipboardHistoryEnabled: Bool = true
    public var telemetry: TelemetryVisibility = TelemetryVisibility()
    public var virtualEscMode: String = "auto"
    public var pinnedApps: [String] = []

    public var enableTouchRipple: Bool = true
    public var enableChargingWave: Bool = true
    public var enableLayoutFlash: Bool = true
    public var enableAppGlint: Bool = true
    public var enableAudioWave: Bool = true
    public var enableMicGuard: Bool = true

    public var threeFingerTapAction: String = "mic_mute"
    public var fourFingerTapAction: String = "toggle_hide"
    public var customOptProfiles: [String: [BarCustomSlotConfig]] = [:]

    private enum CodingKeys: String, CodingKey {
        case theme, hardwareLayerModifier, handyDisplayStyle, microFXMode
        case selectedInstrument, pianoPatch, drumKit, guitarTone, thereminTone
        case showInstrumentButton, showPianoButton
        case jamSyncEnabled, jamAutoTuneEnabled, jamBeatQuantizeEnabled
        case jamManualBPM, jamManualRoot, jamManualIsMinor
        case use24HourClock, useFahrenheit, clipboardHistoryEnabled, telemetry
        case virtualEscMode, pinnedApps
        case enableTouchRipple, enableChargingWave, enableLayoutFlash, enableAppGlint, enableAudioWave, enableMicGuard
        case threeFingerTapAction, fourFingerTapAction, customOptProfiles
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = BarConfigData()
        self.theme = try c.decodeIfPresent(BarTheme.self, forKey: .theme) ?? d.theme
        self.hardwareLayerModifier = try c.decodeIfPresent(String.self, forKey: .hardwareLayerModifier) ?? d.hardwareLayerModifier
        self.handyDisplayStyle = try c.decodeIfPresent(HandyDisplayStyle.self, forKey: .handyDisplayStyle) ?? d.handyDisplayStyle
        self.microFXMode = try c.decodeIfPresent(MicroFXMode.self, forKey: .microFXMode) ?? d.microFXMode
        self.selectedInstrument = try c.decodeIfPresent(InstrumentKind.self, forKey: .selectedInstrument) ?? d.selectedInstrument
        self.pianoPatch = try c.decodeIfPresent(PianoPatch.self, forKey: .pianoPatch) ?? d.pianoPatch
        self.drumKit = try c.decodeIfPresent(DrumKit.self, forKey: .drumKit) ?? d.drumKit
        self.guitarTone = try c.decodeIfPresent(GuitarTone.self, forKey: .guitarTone) ?? d.guitarTone
        self.thereminTone = try c.decodeIfPresent(ThereminTone.self, forKey: .thereminTone) ?? d.thereminTone
        if let v = try c.decodeIfPresent(Bool.self, forKey: .showInstrumentButton) {
            self.showInstrumentButton = v
        } else if let legacy = try c.decodeIfPresent(Bool.self, forKey: .showPianoButton) {
            self.showInstrumentButton = legacy
        } else {
            self.showInstrumentButton = d.showInstrumentButton
        }
        self.jamSyncEnabled = try c.decodeIfPresent(Bool.self, forKey: .jamSyncEnabled) ?? d.jamSyncEnabled
        self.jamAutoTuneEnabled = try c.decodeIfPresent(Bool.self, forKey: .jamAutoTuneEnabled) ?? d.jamAutoTuneEnabled
        self.jamBeatQuantizeEnabled = try c.decodeIfPresent(Bool.self, forKey: .jamBeatQuantizeEnabled) ?? d.jamBeatQuantizeEnabled
        self.jamManualBPM = try c.decodeIfPresent(Double.self, forKey: .jamManualBPM) ?? d.jamManualBPM
        self.jamManualRoot = try c.decodeIfPresent(Int.self, forKey: .jamManualRoot) ?? d.jamManualRoot
        self.jamManualIsMinor = try c.decodeIfPresent(Bool.self, forKey: .jamManualIsMinor) ?? d.jamManualIsMinor

        self.use24HourClock = try c.decodeIfPresent(Bool.self, forKey: .use24HourClock) ?? d.use24HourClock
        self.useFahrenheit = try c.decodeIfPresent(Bool.self, forKey: .useFahrenheit) ?? d.useFahrenheit
        self.clipboardHistoryEnabled = try c.decodeIfPresent(Bool.self, forKey: .clipboardHistoryEnabled) ?? d.clipboardHistoryEnabled
        self.telemetry = try c.decodeIfPresent(TelemetryVisibility.self, forKey: .telemetry) ?? d.telemetry
        self.virtualEscMode = try c.decodeIfPresent(String.self, forKey: .virtualEscMode) ?? d.virtualEscMode
        self.pinnedApps = try c.decodeIfPresent([String].self, forKey: .pinnedApps) ?? d.pinnedApps
        self.enableTouchRipple = try c.decodeIfPresent(Bool.self, forKey: .enableTouchRipple) ?? d.enableTouchRipple
        self.enableChargingWave = try c.decodeIfPresent(Bool.self, forKey: .enableChargingWave) ?? d.enableChargingWave
        self.enableLayoutFlash = try c.decodeIfPresent(Bool.self, forKey: .enableLayoutFlash) ?? d.enableLayoutFlash
        self.enableAppGlint = try c.decodeIfPresent(Bool.self, forKey: .enableAppGlint) ?? d.enableAppGlint
        self.enableAudioWave = try c.decodeIfPresent(Bool.self, forKey: .enableAudioWave) ?? d.enableAudioWave
        self.enableMicGuard = try c.decodeIfPresent(Bool.self, forKey: .enableMicGuard) ?? d.enableMicGuard
        self.threeFingerTapAction = try c.decodeIfPresent(String.self, forKey: .threeFingerTapAction) ?? d.threeFingerTapAction
        self.fourFingerTapAction = try c.decodeIfPresent(String.self, forKey: .fourFingerTapAction) ?? d.fourFingerTapAction
        self.customOptProfiles = try c.decodeIfPresent([String: [BarCustomSlotConfig]].self, forKey: .customOptProfiles) ?? d.customOptProfiles
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(theme, forKey: .theme)
        try c.encode(hardwareLayerModifier, forKey: .hardwareLayerModifier)
        try c.encode(handyDisplayStyle, forKey: .handyDisplayStyle)
        try c.encode(microFXMode, forKey: .microFXMode)
        try c.encode(selectedInstrument, forKey: .selectedInstrument)
        try c.encode(pianoPatch, forKey: .pianoPatch)
        try c.encode(drumKit, forKey: .drumKit)
        try c.encode(guitarTone, forKey: .guitarTone)
        try c.encode(thereminTone, forKey: .thereminTone)
        try c.encode(showInstrumentButton, forKey: .showInstrumentButton)
        try c.encode(jamSyncEnabled, forKey: .jamSyncEnabled)
        try c.encode(jamAutoTuneEnabled, forKey: .jamAutoTuneEnabled)
        try c.encode(jamBeatQuantizeEnabled, forKey: .jamBeatQuantizeEnabled)
        try c.encode(jamManualBPM, forKey: .jamManualBPM)
        try c.encode(jamManualRoot, forKey: .jamManualRoot)
        try c.encode(jamManualIsMinor, forKey: .jamManualIsMinor)
        try c.encode(use24HourClock, forKey: .use24HourClock)
        try c.encode(useFahrenheit, forKey: .useFahrenheit)
        try c.encode(clipboardHistoryEnabled, forKey: .clipboardHistoryEnabled)
        try c.encode(telemetry, forKey: .telemetry)
        try c.encode(virtualEscMode, forKey: .virtualEscMode)
        try c.encode(pinnedApps, forKey: .pinnedApps)
        try c.encode(enableTouchRipple, forKey: .enableTouchRipple)
        try c.encode(enableChargingWave, forKey: .enableChargingWave)
        try c.encode(enableLayoutFlash, forKey: .enableLayoutFlash)
        try c.encode(enableAppGlint, forKey: .enableAppGlint)
        try c.encode(enableAudioWave, forKey: .enableAudioWave)
        try c.encode(enableMicGuard, forKey: .enableMicGuard)
        try c.encode(threeFingerTapAction, forKey: .threeFingerTapAction)
        try c.encode(fourFingerTapAction, forKey: .fourFingerTapAction)
        try c.encode(customOptProfiles, forKey: .customOptProfiles)
    }
}

public final class BarConfigStore: @unchecked Sendable {
    public static let shared = BarConfigStore()

    public static let configDirectoryURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("baros", isDirectory: true)
    }()

    public static let configFileURL: URL = {
        configDirectoryURL.appendingPathComponent("config.json", isDirectory: false)
    }()

    public static let configDidChangeNotification = Notification.Name("BarOSConfigDidChange")

    private let lock = NSLock()
    private var _config: BarConfigData
    private var listeners: [UUID: @Sendable (BarConfigData) -> Void] = [:]

    public var current: BarConfigData {
        lock.lock()
        defer { lock.unlock() }
        return _config
    }

    public init() {
        self._config = Self.loadFromDisk() ?? BarConfigData()
    }

    @discardableResult
    public func addObserver(_ handler: @escaping @Sendable (BarConfigData) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        listeners[id] = handler
        lock.unlock()
        return id
    }

    public func removeObserver(_ id: UUID) {
        lock.lock()
        listeners.removeValue(forKey: id)
        lock.unlock()
    }

    public func reload() {
        let loaded = Self.loadFromDisk() ?? BarConfigData()
        lock.lock()
        let changed = (loaded != _config)
        _config = loaded
        let currentListeners = Array(listeners.values)
        lock.unlock()

        applyToStateStore(loaded)
        if changed {
            notifyListeners(loaded, listeners: currentListeners)
        }
    }

    public func update(_ mutate: (inout BarConfigData) -> Void) {
        lock.lock()
        var next = _config
        mutate(&next)
        let changed = (next != _config)
        _config = next
        let currentListeners = Array(listeners.values)
        lock.unlock()

        Self.saveToDisk(next)
        applyToStateStore(next)
        if changed {
            notifyListeners(next, listeners: currentListeners)
        }
    }

    public func applyCurrentToStateStore() {
        applyToStateStore(current)
    }

    private func applyToStateStore(_ cfg: BarConfigData) {
        BarStateStore.shared.update { state in
            state.theme = cfg.theme
            state.telemetryConfig = cfg.telemetry
            state.useFahrenheit = cfg.useFahrenheit
            state.handy.displayStyle = cfg.handyDisplayStyle
            state.enableTouchRipple = cfg.enableTouchRipple
            state.microFXMode = cfg.microFXMode
            state.showInstrumentButton = cfg.showInstrumentButton
            state.instrument.kind = cfg.selectedInstrument
            state.instrument.pianoPatch = cfg.pianoPatch
            state.instrument.drumKit = cfg.drumKit
            state.instrument.guitarTone = cfg.guitarTone
            state.instrument.thereminTone = cfg.thereminTone
            state.instrument.jam.syncEnabled = cfg.jamSyncEnabled
            state.instrument.jam.autoTuneEnabled = cfg.jamAutoTuneEnabled
            state.instrument.jam.beatQuantizeEnabled = cfg.jamBeatQuantizeEnabled
            if !state.instrument.jam.audioTapActive {
                state.instrument.jam.bpm = max(65, min(180, cfg.jamManualBPM))
                state.instrument.jam.keyRoot = ((cfg.jamManualRoot % 12) + 12) % 12
                state.instrument.jam.isMinor = cfg.jamManualIsMinor
            }
        }
    }

    private func notifyListeners(_ cfg: BarConfigData, listeners: [@Sendable (BarConfigData) -> Void]) {
        DispatchQueue.main.async {
            for listener in listeners {
                listener(cfg)
            }
            NotificationCenter.default.post(name: Self.configDidChangeNotification, object: nil)
        }
    }

    private static func loadFromDisk() -> BarConfigData? {
        guard let data = try? Data(contentsOf: configFileURL) else { return nil }
        return try? JSONDecoder().decode(BarConfigData.self, from: data)
    }

    private static func saveToDisk(_ config: BarConfigData) {
        do {
            try FileManager.default.createDirectory(at: configDirectoryURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(config)
            try data.write(to: configFileURL, options: .atomic)
        } catch {
            // Non-fatal
        }
    }
}
