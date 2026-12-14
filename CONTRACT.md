# BarOS (TouchBar OS) — Shared Swift/ObjC Interface Contract

Target: `MacBookPro16,1` (Intel x86_64, macOS 15.8.3, Xcode CLT `swiftc 6.1.2` + `clang 17`, NO Xcode.app).
Touch Bar physical canvas: **1004 x 30 pt** (`2008 x 60 px @2x` true-black OLED, 60 Hz, direct multi-touch, physical Esc & Touch ID already present on 16" 2019).
All Swift files compile together as a single module (`BarOS`) using `-import-objc-header Sources/Core/DFRBridge.h` and `-parse-as-library`.
**CRITICAL RULE:** Do NOT duplicate type names across subdirectories. Every directory implements ONLY the exact symbols assigned below.

---

## 1. Shared Data Types (Owned by Agent 1: `Sources/Core/TouchBarState.swift`)

```swift
import Foundation
import CoreGraphics

public enum BarLayer: String, Equatable {
    case base
    case fn
    case cmd
    case opt
}

public enum HUDFeedback: Equatable {
    case none
    case volume(level: Float, muted: Bool)        // 0.0...1.0
    case brightness(level: Float)                // 0.0...1.0
    case toast(text: String, accentHex: String)
}

public enum HandyMode: String, Equatable {
    case hidden
    case recording
    case transcribing
    case processing
}

public struct HandyVisualState: Equatable {
    public var mode: HandyMode = .hidden
    public var levels: [Float] = Array(repeating: 0, count: 16)
    public init() {}
}

public struct HardwareSnapshot: Equatable {
    public var cpuTempC: Double = 0          // 0 if unavailable
    public var fanRPM: Int = 0
    public var batteryWatts: Double = 0      // positive = discharge watts
    public var batteryPct: Int = 0
    public var isCharging: Bool = false
    public var cpuLoadPct: Int = 0
    public var dgpuActive: Bool = false
    public var timeString: String = ""       // "16:45"
    public init() {}
}

public struct MediaSnapshot: Equatable {
    public var title: String = ""
    public var artist: String = ""
    public var appName: String = ""
    public var isPlaying: Bool = false
    public var progress: Double = 0          // 0.0...1.0
    public var duration: Double = 0          // seconds
    public init() {}
}

public struct BarNotification: Equatable {
    public var app: String                   // e.g. "telegram"
    public var title: String                 // e.g. "TG · 3" or sender preview
    public var unread: Int
    public var accentHex: String             // e.g. "#2AABEE"
    public var timestamp: TimeInterval
    public init(app: String, title: String, unread: Int, accentHex: String, timestamp: TimeInterval) { ... }
}

public struct BarProgress: Equatable {
    public var source: String
    public var label: String
    public var value: Double                 // 0.0...1.0
    public var accentHex: String
    public init(source: String, label: String, value: Double, accentHex: String) { ... }
}

public struct QuickAppItem: Equatable {
    public var bundleId: String
    public var name: String                  // short 3-8 char display label
    public var isActive: Bool
    public var unreadBadge: Int
    public init(bundleId: String, name: String, isActive: Bool, unreadBadge: Int = 0) { ... }
}

public struct BarActionSlot: Equatable {
    public var id: String                    // action identifier passed to ActionHandler
    public var label: String                 // short crisp OLED label
    public var accentHex: String             // "#FFFFFF", "#38BDF8", "#F59E0B", "#EF4444", "#22C55E"
    public var isActive: Bool
    public init(id: String, label: String, accentHex: String = "#E5E7EB", isActive: Bool = false) { ... }
}

/// Complete immutable render snapshot passed from Core -> Renderer on MainActor/MainThread.
public struct BarRenderState: Equatable {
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
```

### State Store & Callback Protocols (Owned by Agent 1: `Sources/Core/TouchBarState.swift`)

```swift
public protocol BarSystemDelegate: AnyObject {
    func adjustVolume(delta: Float) -> (level: Float, muted: Bool)
    func adjustBrightness(delta: Float) -> Float
    func togglePlayPause()
    func seekMedia(normalizedProgress: Double)
    func activateApp(bundleId: String)
    func executeAction(id: String)
    func openNotificationApp(_ app: String)
}

public final class BarStateStore {
    public static let shared = BarStateStore()
    public private(set) var state = BarRenderState()
    public weak var systemDelegate: BarSystemDelegate?
    /// Called on main thread whenever visual state changes (drives 0-FPS idle / on-demand redraw).
    public var onStateChanged: ((_ needsContinuousAnimation: Bool) -> Void)?

    public func update(_ mutate: @escaping (inout BarRenderState) -> Void)
    public func showHUD(_ hud: HUDFeedback, holdSeconds: Double = 1.1)
    public func needsContinuousAnimation() -> Bool
}
```

---

## 2. Objective-C DFR Bridge (Owned by Agent 1: `Sources/Core/DFRBridge.h` & `DFRBridge.m`)

```objc
#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN
void BarOSDisableCloseBox(void);
BOOL BarOSPresentFullWidthTouchBar(NSTouchBar *bar, NSString *trayIdentifier);
void BarOSDismissTouchBar(NSTouchBar *bar);
NS_ASSUME_NONNULL_END
```

---

## 3. Metal + OLED Renderer Contract (Owned by Agent 2: `Sources/Renderer/MetalRenderer.swift` & `MetalShaders.swift`)

- `public final class BarOLEDView: NSView` — OR `public final class MetalOLEDLayerController` attached to Agent 1's `BarCanvasView`!
- Let's make the boundary crystal-clear and zero-conflict:
  - Agent 1 owns `BarCanvasView: NSView` (handles `NSTouchTypeDirect` events, calls `GestureEngine`, owns a `BarRendererProtocol` instance).
  - Agent 2 owns `Sources/Renderer/MetalShaders.swift` and `Sources/Renderer/BarOLEDViewRenderer.swift`, providing:
    ```swift
    public protocol BarRendererProtocol: AnyObject {
        func attach(to view: NSView)
        func layout(bounds: CGRect)
        func render(state: BarRenderState, dt: Double)
        /// Returns hit-target metadata for 1-finger tap/drag at view-local point (x in 0..1004, y in 0..30).
        func hitTestAction(at point: CGPoint, state: BarRenderState) -> BarHitTarget
    }

    public enum BarHitTarget: Equatable {
        case none
        case app(bundleId: String)
        case mediaScrub(normalizedProgress: Double)
        case mediaPlayPause
        case notification(app: String)
        case actionSlot(id: String)
    }

    public final class BarOLEDMetalRenderer: BarRendererProtocol {
        public init()
        ...
    }
    ```
  - **CRITICAL:** `MetalShaders.swift` embeds MSL source string and compiles via `device.makeLibrary(source:options:)` at runtime (with graceful CoreGraphics fallback if `MTLCreateSystemDefaultDevice()` is ever nil!). True `#000000` OLED black background, **zero Apple gray pill boxes**, crisp `@2x` text/lines, 60 FPS GPU aurora shader + neon volume/brightness wave + edge notification pulse, **0 FPS when idle**!

---

## 4. System Controls, Telemetry & Layers (Owned by Agent 3: `Sources/System/`)

- `Sources/System/HardwareControls.swift`:
  - `public final class HardwareControls` (volume via CoreAudio, brightness via `dlopen` `DisplayServices.framework`, media via `dlopen` `MediaRemote.framework`, caffeinate assertion via `IOPMAssertionCreateWithName`, mic mute toggle via CoreAudio default input device).
- `Sources/System/HardwareTelemetry.swift`:
  - `public final class HardwareTelemetry` (2-second timer polling `AppleSMC` temp/fan via IOKit, `AppleSmartBattery` watts/pct/charging, `host_processor_info` CPU%, dGPU active state, clock string -> calls `BarStateStore.shared.update { $0.hardware = ... }`).
- `Sources/System/LayerController.swift`:
  - `public final class LayerController: BarSystemDelegate` (implements `BarSystemDelegate`, observes `NSWorkspace` running/frontmost apps, monitors `NSPasteboard` for last 5 clipboard snippets for `⌘` layer, monitors modifier flags `Fn` / `⌘` / `⌥` with 220ms hold debounce for `⌘`/`⌥` so normal `⌘C`/`⌘V` never flickers, registers `BarStateStore.shared.systemDelegate = self`, exposes `start()` and `stop()`).

---

## 5. Unix Socket IPC & `barctl` CLI (Owned by Agent 4: `Sources/IPC/` & `CLI/`)

- `Sources/IPC/IPCServer.swift`:
  - `public final class BarIPCServer` listening on `/tmp/touchbar-os.sock` (`chmod 0600`).
  - `public init(socketPath: String = "/tmp/touchbar-os.sock")`, `public func start()`, `public func stop()`.
  - Parses NDJSON messages and updates `BarStateStore.shared`:
    - `{"type":"ping"}` -> responds `{"ok":true,"version":"0.1.0","layer":"..."}`
    - `{"type":"handy","state":"recording"|"transcribing"|"processing"|"hidden","levels":[...]}`
    - `{"type":"notify","app":"telegram","title":"...","unread":3,"color":"#2AABEE"}`
    - `{"type":"media","app":"...","title":"...","artist":"...","playing":true,"progress":0.4}`
    - `{"type":"progress","source":"...","label":"...","value":0.5,"color":"#38BDF8"}`
    - `{"type":"toast","text":"...","color":"#22C55E","duration":1.5}`
    - `{"type":"demo_aurora","enabled":true|false}`
    - `{"type":"clear","target":"notify"|"progress"|"handy"|"all"}`
- `CLI/barctl.swift` (standalone Swift CLI compiled into `~/.local/bin/barctl` with zero dependencies beyond Foundation/Darwin).

---

## 6. App Entrypoint & Build (Coordinator will wire `Sources/AppMain.swift` + `build-mac.sh` once Agents 1-4 land, compile `/Applications/BarOS.app`, and smoke-test live!)
