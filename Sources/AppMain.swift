import Cocoa
import ApplicationServices
import CoreGraphics
import Carbon
import Darwin
import ServiceManagement

// MARK: - Carbon Global Hotkey Registrar (⌃⌥⌘B)

private final class GlobalHotKeyRegistrar: @unchecked Sendable {
    private static let signature: OSType = 0x42524F53 // 'BROS'
    private static let hotKeyIDNumber: UInt32 = 1

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRef: EventHotKeyRef?
    private let onTrigger: @Sendable () -> Void

    init(onTrigger: @escaping @Sendable () -> Void) {
        self.onTrigger = onTrigger
    }

    @discardableResult
    func register(keyCode: UInt32, modifiers: UInt32) -> Bool {
        unregister()
        guard let target = GetApplicationEventTarget() else { return false }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, eventRef, userData -> OSStatus in
            guard let eventRef, let userData else {
                return OSStatus(eventNotHandledErr)
            }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr,
                  hotKeyID.signature == GlobalHotKeyRegistrar.signature,
                  hotKeyID.id == GlobalHotKeyRegistrar.hotKeyIDNumber else {
                return OSStatus(eventNotHandledErr)
            }
            let registrar = Unmanaged<GlobalHotKeyRegistrar>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async {
                registrar.onTrigger()
            }
            return noErr
        }

        let userData = Unmanaged.passUnretained(self).toOpaque()
        var handlerRef: EventHandlerRef?
        let installStatus = InstallEventHandler(target, callback, 1, &eventType, userData, &handlerRef)
        guard installStatus == noErr, let installedHandler = handlerRef else {
            return false
        }
        eventHandlerRef = installedHandler

        let hotKeyID = EventHotKeyID(signature: Self.signature, id: Self.hotKeyIDNumber)
        var hkRef: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(keyCode, modifiers, hotKeyID, target, 0, &hkRef)
        guard registerStatus == noErr, let registeredKey = hkRef else {
            RemoveEventHandler(installedHandler)
            eventHandlerRef = nil
            return false
        }
        hotKeyRef = registeredKey
        return true
    }

    func unregister() {
        if let hkRef = hotKeyRef {
            UnregisterEventHotKey(hkRef)
            hotKeyRef = nil
        }
        if let handlerRef = eventHandlerRef {
            RemoveEventHandler(handlerRef)
            eventHandlerRef = nil
        }
    }

    deinit {
        unregister()
    }
}

// MARK: - BarOSAppDelegate

@MainActor
final class BarOSAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let fallbackVersion = "0.4.2"

    private var renderer: BarOLEDMetalRenderer!
    private var session: TouchBarSessionController!
    private var layerController: LayerController!
    private var ipcServer: BarIPCServer!
    private var hasDFRHardware: Bool = true

    private var previewWindowController: PreviewWindowController?
    private var settingsWindowController: SettingsWindowController?
    private var hotKeyRegistrar: GlobalHotKeyRegistrar?
    private var configObserverID: UUID?

    private var statusItem: NSStatusItem?
    private var accessibilityMenuItem: NSMenuItem?
    private var toggleMenuItem: NSMenuItem?
    private var instrumentsParentMenuItem: NSMenuItem?
    private var instrumentMenuItems: [InstrumentKind: NSMenuItem] = [:]
    private var exitInstrumentMenuItem: NSMenuItem?
    private var launchAtLoginMenuItem: NSMenuItem?
    private var sigIntSource: DispatchSourceSignal?
    private var sigTermSource: DispatchSourceSignal?
    private var accessibilityWasTrusted: Bool = AXIsProcessTrusted()
    private var accessibilityWatchTimer: Timer?
    private var accessibilityWatchTicksRemaining: Int = 0
    private var accessibilityRequestObserver: NSObjectProtocol?
    private var instrumentOpenObserver: NSObjectProtocol?

    private var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? Self.fallbackVersion
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent App Nap from delaying Touch Bar wake / IPC responses while keeping 0 FPS idle.
        ProcessInfo.processInfo.disableAutomaticTermination("BarOS Touch Bar daemon")

        // Apply persisted ~/.config/baros/config.json before first render frame.
        BarConfigStore.shared.applyCurrentToStateStore()
        syncVirtualEscState()

        configObserverID = BarConfigStore.shared.addObserver { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.syncVirtualEscState()
                }
            }
        }

        hasDFRHardware = BarOSHasDFRHardware()
        renderer = BarOLEDMetalRenderer()
        session = TouchBarSessionController(renderer: renderer)
        layerController = LayerController()
        ipcServer = BarIPCServer()

        wireSubsystems()
        setupMainMenu()
        setupMenuBar()
        installGlobalHotKey()
        installSignalHandlers()

        accessibilityRequestObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("BarOSRequestAccessibilityReset"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.requestAccessibilityPermission()
            }
        }

        instrumentOpenObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("BarOSOpenInstrumentMode"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let rawKind = note.object as? String
            MainActor.assumeIsolated {
                guard let self else { return }
                let targetKind = rawKind.flatMap { InstrumentKind(rawValue: $0) }
                    ?? BarConfigStore.shared.current.selectedInstrument
                self.ensureBarVisibleForInstrument()
                self.layerController.openInstrumentMode(targetKind)
                self.updateMenuState()
            }
        }

        layerController.start()
        ipcServer.start()

        if !AXIsProcessTrusted() {
            startAccessibilityGrantWatch(durationSeconds: 90)
        }

        if hasDFRHardware {
            session.present()
            let accent = BarConfigStore.shared.current.theme.accentHex
            BarStateStore.shared.showHUD(
                .toast(text: "BarOS v\(appVersion) · 2F Vol · 3F Bri", accentHex: accent),
                holdSeconds: 2.0
            )
        } else {
            openPreviewWindow()
            BarStateStore.shared.showHUD(
                .toast(text: "No Touch Bar detected — Preview Mode", accentHex: "#38BDF8"),
                holdSeconds: 3.0
            )
        }

        updateMenuState()
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopAccessibilityGrantWatch()
        if let token = accessibilityRequestObserver {
            NotificationCenter.default.removeObserver(token)
            accessibilityRequestObserver = nil
        }
        if let token = instrumentOpenObserver {
            NotificationCenter.default.removeObserver(token)
            instrumentOpenObserver = nil
        }
        hotKeyRegistrar?.unregister()
        hotKeyRegistrar = nil
        if let obsID = configObserverID {
            BarConfigStore.shared.removeObserver(obsID)
            configObserverID = nil
        }
        if BarStateStore.shared.state.instrument.isActive {
            layerController?.exitInstrumentMode()
        }
        previewWindowController?.close()
        previewWindowController = nil
        settingsWindowController?.close()
        settingsWindowController = nil
        session?.dismiss()
        ipcServer?.stop()
        layerController?.stop()
    }

    // MARK: - Subsystem Wiring

    private func ensureBarVisibleForInstrument() {
        if hasDFRHardware && !session.isPresented {
            session.present()
        } else if !hasDFRHardware && previewWindowController?.window?.isVisible != true {
            openPreviewWindow()
        }
    }

    private func wireSubsystems() {
        layerController.onKeystroke = { [weak sessionRef = self.session] ts in
            sessionRef?.recordKeystroke(at: ts)
        }

        layerController.onRequestToggleHide = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.toggleBar()
                }
            }
        }

        layerController.onHandyAction = { [weak ipc = self.ipcServer] action, value in
            ipc?.broadcastHandyAction(action: action, value: value)
        }

        ipcServer.onInstrumentRequest = { [weak self] action, kind in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let inst = BarStateStore.shared.state.instrument
                    switch action.lowercased() {
                    case "on", "open", "show", "start", "enable":
                        let targetKind = kind ?? BarConfigStore.shared.current.selectedInstrument
                        self.ensureBarVisibleForInstrument()
                        self.layerController.openInstrumentMode(targetKind)
                    case "select":
                        let targetKind = kind ?? BarConfigStore.shared.current.selectedInstrument
                        if inst.isActive {
                            self.layerController.selectInstrument(targetKind)
                        } else {
                            self.ensureBarVisibleForInstrument()
                            self.layerController.openInstrumentMode(targetKind)
                        }
                    case "off", "close", "hide", "stop", "exit", "disable":
                        if inst.isActive {
                            self.layerController.exitInstrumentMode()
                        }
                    default:
                        if let targetKind = kind {
                            if inst.isActive && inst.kind == targetKind {
                                self.layerController.exitInstrumentMode()
                            } else {
                                self.ensureBarVisibleForInstrument()
                                self.layerController.openInstrumentMode(targetKind)
                            }
                        } else {
                            if !inst.isActive {
                                self.ensureBarVisibleForInstrument()
                            }
                            self.layerController.toggleInstrumentMode()
                        }
                    }
                    self.updateMenuState()
                }
            }
        }

        ipcServer.onConfigReload = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    BarConfigStore.shared.reload()
                    self?.syncVirtualEscState()
                }
            }
        }

        ipcServer.onDoctorRequest = { [weak self] in
            guard let self else { return ["ok": false] }
            if Thread.isMainThread {
                return MainActor.assumeIsolated { self.buildDiagnosticsPayload() }
            } else {
                return DispatchQueue.main.sync {
                    MainActor.assumeIsolated { self.buildDiagnosticsPayload() }
                }
            }
        }
    }

    private func syncVirtualEscState() {
        let needsEsc = TouchBarSessionController.computeNeedsVirtualEsc()
        BarStateStore.shared.update { state in
            state.needsVirtualEsc = needsEsc
        }
    }

    private func installGlobalHotKey() {
        let registrar = GlobalHotKeyRegistrar { [weak self] in
            MainActor.assumeIsolated {
                self?.toggleBar()
            }
        }
        registrar.register(
            keyCode: UInt32(kVK_ANSI_B),
            modifiers: UInt32(controlKey | optionKey | cmdKey)
        )
        hotKeyRegistrar = registrar
    }

    // MARK: - Diagnostics (`barctl doctor` & Copy Diagnostics)

    private func buildDiagnosticsPayload() -> [String: Any] {
        var diag = layerController.collectDiagnostics()
        let bounds = session.currentCanvasBounds
        let cfg = BarConfigStore.shared.current

        diag["ok"] = true
        diag["version"] = appVersion
        diag["hardwareModel"] = TouchBarSessionController.detectHardwareModel()
        diag["activeGPUName"] = renderer.activeGPUName
        diag["hasDFRHardware"] = hasDFRHardware
        diag["touchBarPresented"] = session.isPresented
        diag["touchBarWindowVisible"] = session.isCanvasWindowVisible
        diag["canvasWidth"] = Int(round(bounds.width))
        diag["canvasHeight"] = Int(round(bounds.height))
        diag["dfrPlacementWidth"] = Int(round(BarOSGetTouchBarPlacementSize().width))
        diag["touchBarWindowWidth"] = Int(round(session.canvasView.window?.frame.width ?? 0))
        diag["touchBarSuperviewWidth"] = Int(round(session.canvasView.superview?.bounds.width ?? 0))
        diag["accessibilityTrusted"] = AXIsProcessTrusted()
        diag["inputMonitoringTrusted"] = CGPreflightListenEventAccess()
        diag["launchAtLogin"] = (SMAppService.mainApp.status == .enabled)
        diag["socketPath"] = ipcServer.socketPath
        diag["configPath"] = BarConfigStore.configFileURL.path
        let state = BarStateStore.shared.state
        diag["animating"] = BarStateStore.shared.needsContinuousAnimation()
        diag["theme"] = cfg.theme.rawValue
        diag["handyStyle"] = cfg.handyDisplayStyle.rawValue
        diag["microFXMode"] = cfg.microFXMode.rawValue
        diag["instrumentActive"] = state.instrument.isActive
        diag["instrumentKind"] = state.instrument.kind.rawValue
        diag["pianoPatch"] = state.instrument.pianoPatch.rawValue
        diag["drumKit"] = state.instrument.drumKit.rawValue
        diag["guitarTone"] = state.instrument.guitarTone.rawValue
        diag["thereminTone"] = state.instrument.thereminTone.rawValue
        diag["showInstrumentButton"] = cfg.showInstrumentButton
        diag["jamSyncEnabled"] = state.instrument.jam.syncEnabled
        diag["jamAudioTapActive"] = state.instrument.jam.audioTapActive
        diag["jamBPM"] = (state.instrument.jam.bpm * 10.0).rounded() / 10.0
        diag["jamKey"] = state.instrument.jam.keyDisplayName
        diag["jamAutoTuneEnabled"] = state.instrument.jam.autoTuneEnabled
        diag["hardwareLayerModifier"] = cfg.hardwareLayerModifier
        diag["virtualEscMode"] = cfg.virtualEscMode
        diag["needsVirtualEsc"] = state.needsVirtualEsc
        return diag
    }

    // MARK: - Minimal Main Menu (⌘, / ⌘W / ⌘Q while Settings or Preview is focused)

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "BarOS")
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsWindow), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit BarOS", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Menu Bar (`NSStatusItem`)

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = item.button {
            if let sym = NSImage(systemSymbolName: "rectangle.compress.vertical", accessibilityDescription: "BarOS") {
                sym.isTemplate = true
                btn.image = sym
            } else {
                btn.title = "▬"
            }
            btn.toolTip = "BarOS v\(appVersion) — TouchBar OS"
        }

        let menu = NSMenu()
        menu.delegate = self

        let header = NSMenuItem(title: "BarOS v\(appVersion)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let accessWarning = NSMenuItem(
            title: "⚠ Grant Accessibility Permission…",
            action: #selector(requestAccessibilityPermission),
            keyEquivalent: ""
        )
        accessWarning.target = self
        menu.addItem(accessWarning)
        self.accessibilityMenuItem = accessWarning

        menu.addItem(.separator())

        let toggleItem = NSMenuItem(title: "Hide TouchBar OS", action: #selector(toggleBar), keyEquivalent: "b")
        toggleItem.keyEquivalentModifierMask = [.control, .option, .command]
        toggleItem.target = self
        menu.addItem(toggleItem)
        self.toggleMenuItem = toggleItem

        let instrumentsMenu = NSMenu(title: "Музыкальные инструменты")
        instrumentsMenu.autoenablesItems = false
        instrumentsMenu.delegate = self

        instrumentMenuItems.removeAll()
        for kind in InstrumentKind.allCases {
            let title: String
            switch kind {
            case .piano:
                title = "🎹 Пианино"
            case .drums:
                title = "🥁 Барабаны (808 / 909)"
            case .guitar:
                title = "🎸 Гитара / Бас"
            case .theremin:
                title = "✨ Терменвокс (Laser Ribbon)"
            case .dj:
                title = "🎛️ DJ-Пульт (Beat & Key FX)"
            }
            let instItem = NSMenuItem(
                title: title,
                action: #selector(selectInstrumentFromMenu(_:)),
                keyEquivalent: ""
            )
            instItem.target = self
            instItem.representedObject = kind.rawValue
            instrumentsMenu.addItem(instItem)
            instrumentMenuItems[kind] = instItem
        }

        instrumentsMenu.addItem(.separator())

        let exitInstItem = NSMenuItem(
            title: "Выключить режим",
            action: #selector(exitInstrumentModeFromMenu),
            keyEquivalent: ""
        )
        exitInstItem.target = self
        instrumentsMenu.addItem(exitInstItem)
        self.exitInstrumentMenuItem = exitInstItem

        let instrumentsParent = NSMenuItem(title: "🎵 Музыкальные инструменты", action: nil, keyEquivalent: "")
        instrumentsParent.submenu = instrumentsMenu
        menu.addItem(instrumentsParent)
        self.instrumentsParentMenuItem = instrumentsParent

        let previewItem = NSMenuItem(title: "Touch Bar Preview…", action: #selector(openPreviewWindow), keyEquivalent: "")
        previewItem.target = self
        menu.addItem(previewItem)

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsWindow), keyEquivalent: ",")
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)
        self.launchAtLoginMenuItem = loginItem

        let installCLIItem = NSMenuItem(title: "Install barctl CLI…", action: #selector(installBarctlCLI), keyEquivalent: "")
        installCLIItem.target = self
        menu.addItem(installCLIItem)

        let diagItem = NSMenuItem(title: "Copy Diagnostics", action: #selector(copyDiagnostics), keyEquivalent: "")
        diagItem.target = self
        menu.addItem(diagItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit BarOS", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateMenuState()
    }

    private func updateMenuState() {
        let trusted = AXIsProcessTrusted()
        if trusted && !accessibilityWasTrusted {
            handleAccessibilityBecameTrusted()
        } else if !trusted {
            accessibilityWasTrusted = false
        }
        accessibilityMenuItem?.isHidden = trusted
        if hasDFRHardware {
            toggleMenuItem?.title = session.isPresented ? "Hide TouchBar OS" : "Show TouchBar OS"
        } else {
            let previewVisible = previewWindowController?.window?.isVisible ?? false
            toggleMenuItem?.title = previewVisible ? "Hide Touch Bar Preview" : "Show Touch Bar Preview"
        }
        let inst = BarStateStore.shared.state.instrument
        instrumentsParentMenuItem?.state = inst.isActive ? .on : .off
        for (kind, item) in instrumentMenuItems {
            item.state = (inst.isActive && inst.kind == kind) ? .on : .off
        }
        exitInstrumentMenuItem?.isEnabled = inst.isActive
        launchAtLoginMenuItem?.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
    }

    // MARK: - Menu & Hotkey Actions

    @objc private func toggleBar() {
        if hasDFRHardware {
            if session.isPresented && BarStateStore.shared.state.instrument.isActive {
                layerController.exitInstrumentMode()
            }
            session.toggle()
        } else if let existing = previewWindowController, existing.window?.isVisible == true {
            if BarStateStore.shared.state.instrument.isActive {
                layerController.exitInstrumentMode()
            }
            existing.close()
        } else {
            openPreviewWindow()
        }
        updateMenuState()
    }

    @objc private func selectInstrumentFromMenu(_ sender: NSMenuItem) {
        guard let rawKind = sender.representedObject as? String,
              let kind = InstrumentKind(rawValue: rawKind) else {
            return
        }
        ensureBarVisibleForInstrument()
        layerController.openInstrumentMode(kind)
        updateMenuState()
    }

    @objc private func exitInstrumentModeFromMenu() {
        if BarStateStore.shared.state.instrument.isActive {
            layerController.exitInstrumentMode()
        }
        updateMenuState()
    }

    @objc private func openPreviewWindow() {
        if let existing = previewWindowController {
            existing.showPreview()
            return
        }
        let controller = PreviewWindowController(stateStore: .shared) { [weak self] in
            self?.previewWindowController = nil
            self?.updateMenuState()
        }
        previewWindowController = controller
        controller.showPreview()
        updateMenuState()
    }

    @objc private func openSettingsWindow() {
        if let existing = settingsWindowController {
            existing.showSettings()
            return
        }
        let controller = SettingsWindowController(
            onCopyDiagnostics: { [weak self] in
                self?.copyDiagnostics()
            },
            onClose: { [weak self] in
                self?.settingsWindowController = nil
            }
        )
        settingsWindowController = controller
        controller.showSettings()
    }

    @objc private func requestAccessibilityPermission() {
        if AXIsProcessTrusted() {
            handleAccessibilityBecameTrusted()
            return
        }

        // Ad-hoc rebuilds change the binary CDHash, leaving stale rows in System Settings -> Accessibility
        // that appear toggleable without granting trust to the new binary. Resetting the untrusted entry
        // via `tccutil` first ensures macOS registers the exact running binary cleanly.
        let bundleId = Bundle.main.bundleIdentifier
        DispatchQueue.global(qos: .utility).async {
            if let bid = bundleId, !bid.isEmpty {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                proc.arguments = ["reset", "Accessibility", bid]
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                try? proc.run()
                proc.waitUntilExit()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                MainActor.assumeIsolated {
                    let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                    _ = AXIsProcessTrustedWithOptions(options)
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                        NSWorkspace.shared.open(url)
                    }
                    self?.startAccessibilityGrantWatch(durationSeconds: 180)
                }
            }
        }
    }

    private func startAccessibilityGrantWatch(durationSeconds: Int) {
        stopAccessibilityGrantWatch()
        guard !AXIsProcessTrusted() else {
            handleAccessibilityBecameTrusted()
            return
        }
        accessibilityWatchTicksRemaining = max(1, durationSeconds / 1)
        let timer = Timer(timeInterval: 1.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if AXIsProcessTrusted() {
                    self.handleAccessibilityBecameTrusted()
                    return
                }
                self.accessibilityWatchTicksRemaining -= 1
                if self.accessibilityWatchTicksRemaining <= 0 {
                    self.stopAccessibilityGrantWatch()
                }
            }
        }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        accessibilityWatchTimer = timer
    }

    private func stopAccessibilityGrantWatch() {
        accessibilityWatchTimer?.invalidate()
        accessibilityWatchTimer = nil
        accessibilityWatchTicksRemaining = 0
    }

    private func handleAccessibilityBecameTrusted() {
        stopAccessibilityGrantWatch()
        let newlyGranted = !accessibilityWasTrusted
        accessibilityWasTrusted = true
        accessibilityMenuItem?.isHidden = true
        layerController.refreshAccessibilityMonitors()
        NotificationCenter.default.post(
            name: Notification.Name("BarOSAccessibilityDidGrant"),
            object: nil
        )
        if newlyGranted {
            BarStateStore.shared.showHUD(
                .toast(text: "✓ Accessibility Active · Micro-FX On", accentHex: "#22C55E"),
                holdSeconds: 2.0
            )
            BarStateStore.shared.emitFX(.saveGlint, x: 0.0, accentHex: "#22C55E", duration: 0.36)
        }
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
                BarStateStore.shared.showHUD(.toast(text: "Launch at Login: Off", accentHex: "#94A3B8"), holdSeconds: 1.5)
            } else {
                try service.register()
                BarStateStore.shared.showHUD(.toast(text: "Launch at Login: On", accentHex: "#22C55E"), holdSeconds: 1.5)
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Could Not Update Launch at Login"
            alert.informativeText = "\(error.localizedDescription)\n\nMake sure BarOS.app is installed in /Applications and approve BarOS under System Settings → General → Login Items."
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
        updateMenuState()
    }

    @objc private func installBarctlCLI() {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(execDir.appendingPathComponent("barctl"))
        }
        candidates.append(URL(fileURLWithPath: "/Applications/BarOS.app/Contents/MacOS/barctl"))

        guard let bundledBarctl = candidates.first(where: { fm.isExecutableFile(atPath: $0.path) }) else {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Bundled barctl Binary Not Found"
            alert.informativeText = "Expected barctl inside BarOS.app/Contents/MacOS/barctl. Rebuild or reinstall BarOS.app to include the CLI binary."
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return
        }

        let targetDir: URL
        let homebrewBin = URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true)
        let usrLocalBin = URL(fileURLWithPath: "/usr/local/bin", isDirectory: true)
        let homeLocalBin = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)

        if isWritableDirectory(homebrewBin) {
            targetDir = homebrewBin
        } else if isWritableDirectory(usrLocalBin) {
            targetDir = usrLocalBin
        } else {
            targetDir = homeLocalBin
        }

        let linkURL = targetDir.appendingPathComponent("barctl")
        do {
            try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: linkURL.path) || (try? fm.attributesOfItem(atPath: linkURL.path)) != nil {
                try fm.removeItem(at: linkURL)
            }
            try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: bundledBarctl.path)

            BarStateStore.shared.showHUD(.toast(text: "✓ Installed barctl CLI", accentHex: "#22C55E"), holdSeconds: 1.8)

            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "barctl CLI Installed"
            var info = "Linked:\n\(linkURL.path)\n→ \(bundledBarctl.path)"
            if targetDir.path == homeLocalBin.path {
                info += "\n\nEnsure ~/.local/bin is in your shell PATH:\nexport PATH=\"$HOME/.local/bin:$PATH\""
            }
            alert.informativeText = info
            alert.addButton(withTitle: "OK")
            alert.runModal()
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Could Not Install barctl CLI"
            alert.informativeText = "Failed to link \(linkURL.path): \(error.localizedDescription)"
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    private func isWritableDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        return FileManager.default.isWritableFile(atPath: url.path)
    }

    @objc private func copyDiagnostics() {
        let payload = buildDiagnosticsPayload()
        let jsonString: String
        if JSONSerialization.isValidJSONObject(payload),
           let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            jsonString = str
        } else {
            jsonString = "{\"ok\":true,\"version\":\"\(appVersion)\"}"
        }

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(jsonString, forType: .string)
        BarStateStore.shared.showHUD(.toast(text: "✓ Diagnostics copied", accentHex: "#38BDF8"), holdSeconds: 1.6)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func installSignalHandlers() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let sInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sInt.setEventHandler {
            MainActor.assumeIsolated {
                NSApp.terminate(nil)
            }
        }
        sInt.resume()
        sigIntSource = sInt

        let sTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sTerm.setEventHandler {
            MainActor.assumeIsolated {
                NSApp.terminate(nil)
            }
        }
        sTerm.resume()
        sigTermSource = sTerm
    }
}

// MARK: - Entry Point (with Single-Instance Guard)

@main
enum BarOSMain {
    @MainActor
    static func main() {
        // Single-Instance Guard: exit cleanly before touching the live IPC socket if already running.
        if let bundleId = Bundle.main.bundleIdentifier, !bundleId.isEmpty {
            let currentPID = ProcessInfo.processInfo.processIdentifier
            let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
                .filter { $0.processIdentifier != currentPID && !$0.isTerminated }
            if !existing.isEmpty {
                Darwin.exit(0)
            }
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = BarOSAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
