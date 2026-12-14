import Cocoa

@MainActor
final class BarOSAppDelegate: NSObject, NSApplicationDelegate {
    private var renderer: BarOLEDMetalRenderer!
    private var session: TouchBarSessionController!
    private var layerController: LayerController!
    private var ipcServer: BarIPCServer!
    private var statusItem: NSStatusItem?
    private var toggleMenuItem: NSMenuItem?
    private var auroraStopWork: DispatchWorkItem?
    private var sigIntSource: DispatchSourceSignal?
    private var sigTermSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent App Nap from delaying Touch Bar wake / IPC responses while keeping 0 FPS idle.
        ProcessInfo.processInfo.disableAutomaticTermination("BarOS Touch Bar daemon")

        renderer = BarOLEDMetalRenderer()
        session = TouchBarSessionController(renderer: renderer)
        layerController = LayerController()
        ipcServer = BarIPCServer()

        layerController.onKeystroke = { [weak self] ts in
            self?.session.recordKeystroke(at: ts)
        }
        layerController.onRequestToggleHide = { [weak self] in
            DispatchQueue.main.async {
                self?.toggleBar()
            }
        }

        setupMenuBar()
        installSignalHandlers()

        layerController.start()
        ipcServer.start()
        session.present()
        updateMenuState()

        BarStateStore.shared.showHUD(.toast(text: "BarOS Active · 2F Vol · 3F Bri", accentHex: "#38BDF8"), holdSeconds: 2.0)
    }

    func applicationWillTerminate(_ notification: Notification) {
        auroraStopWork?.cancel()
        session?.dismiss()
        ipcServer?.stop()
        layerController?.stop()
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = item.button {
            if let sym = NSImage(systemSymbolName: "rectangle.compress.vertical", accessibilityDescription: "BarOS") {
                sym.isTemplate = true
                btn.image = sym
            } else {
                btn.title = "▬"
            }
            btn.toolTip = "BarOS — TouchBar OS"
        }

        let menu = NSMenu()
        let header = NSMenuItem(title: "BarOS · TouchBar OS", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let toggleItem = NSMenuItem(title: "Hide TouchBar OS", action: #selector(toggleBar), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)
        self.toggleMenuItem = toggleItem

        let representItem = NSMenuItem(title: "Re-present Full Width", action: #selector(representBar), keyEquivalent: "")
        representItem.target = self
        menu.addItem(representItem)

        let auroraItem = NSMenuItem(title: "Demo Aurora (5s)", action: #selector(triggerDemoAurora), keyEquivalent: "")
        auroraItem.target = self
        menu.addItem(auroraItem)

        menu.addItem(.separator())

        let hint = NSMenuItem(title: "2F Slide: Vol · 3F: Bri · Hold Fn/⌘/⌥", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit BarOS", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
    }

    private func updateMenuState() {
        toggleMenuItem?.title = session.isPresented ? "Hide TouchBar OS" : "Show TouchBar OS"
    }

    @objc private func toggleBar() {
        session.toggle()
        updateMenuState()
    }

    @objc private func representBar() {
        session.present()
        updateMenuState()
    }

    @objc private func triggerDemoAurora() {
        auroraStopWork?.cancel()
        BarStateStore.shared.update { $0.demoAuroraActive = true }
        let work = DispatchWorkItem {
            BarStateStore.shared.update { $0.demoAuroraActive = false }
        }
        auroraStopWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: work)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func installSignalHandlers() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let sInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sInt.setEventHandler { NSApp.terminate(nil) }
        sInt.resume()
        sigIntSource = sInt

        let sTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sTerm.setEventHandler { NSApp.terminate(nil) }
        sTerm.resume()
        sigTermSource = sTerm
    }
}

@main
enum BarOSMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = BarOSAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
