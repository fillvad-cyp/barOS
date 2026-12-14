# Contributing to BarOS

Thank you for your interest in improving **BarOS**! BarOS is a lightweight, open-source, native Swift + Objective-C + Metal Touch Bar replacement built for Apple Silicon (M1/M2) and Intel Touch Bar MacBook Pros — and testable on any Mac via the built-in Desktop Touch Bar Preview Window.

## Prerequisites

- **macOS 13.0 (Ventura) or later**
- **Xcode Command Line Tools** (`xcode-select --install`) — **no Xcode.app required**
  - Metal shaders compile at runtime via `MTLDevice.makeLibrary(source:options:)`, so `xcrun metal` is never needed.
  - Zero external SwiftPM or CocoaPods runtime dependencies.

## Building Locally

```bash
# Native build + local install to /Applications/BarOS.app and ~/.local/bin/barctl
./build-mac.sh

# Universal Binary (arm64 + x86_64) without overwriting /Applications
./build-mac.sh --universal --no-install

# Full release bundle (.dmg + .zip)
./build-mac.sh --universal --dmg --zip --no-install
```

## Developing Without a Physical Touch Bar

BarOS automatically detects whether the host Mac has DFR Touch Bar hardware (`BarOSHasDFRHardware()`).
On non-Touch-Bar Macs (e.g., Apple Silicon MacBook Air or 14"/16" Pro), BarOS launches straight into the floating **Touch Bar Preview Window** (`1004×30 pt` / `2008×60 px @2x`):

- Click directly inside the OLED preview strip to trigger hit targets and touch ripples.
- Toggle `1x / 1.5x` zoom for pixel inspection.
- Use **Demo Aurora**, **Demo Handy Split**, and **Demo V3 Agent** to exercise Metal shader paths.
- Click **Save PNG** to export a crisp `2008×60` `@2x` screenshot for PRs and bug reports.

## Project Architecture

See [`CONTRACT.md`](CONTRACT.md) for the complete cross-module API contract.

| Directory | Responsibility |
| --- | --- |
| `Sources/Core/` | Shared render state (`TouchBarState.swift`), JSON config (`BarConfig.swift`), `DFRBridge.{h,m}`, multi-touch `GestureEngine.swift`, `BarCanvasView.swift` & `TouchBarSessionController` |
| `Sources/Renderer/` | Runtime-compiled MSL shaders (`MetalShaders.swift`) and hybrid Metal + CoreGraphics OLED renderer (`BarOLEDViewRenderer.swift`) |
| `Sources/System/` | CoreAudio/DisplayServices/MediaRemote/TIS/AX controls (`HardwareControls.swift`), Apple Silicon & Intel zero-sudo telemetry (`HardwareTelemetry.swift`), modifier layers & app profiles (`LayerController.swift`) |
| `Sources/IPC/` | Non-blocking kqueue NDJSON Unix socket server (`IPCServer.swift`) |
| `Sources/UI/` | Native AppKit Desktop Preview (`PreviewWindowController.swift`) and Settings (`SettingsWindowController.swift`) |
| `Sources/AppMain.swift` | Single-instance guard, Carbon global hotkey (`⌃⌥⌘B`), Menu Bar, Launch at Login, wiring |
| `CLI/barctl.swift` | Standalone CLI client + `--ssh` remote forwarding |
| `integrations/` | Hooks and shell helpers for V3 Code, Claude Code, Codex, and CLI commands |
| `packaging/` | Homebrew Cask (`baros.rb`) and curl installer (`install.sh`) |

## Non-Negotiable Performance Invariants

Every pull request must preserve BarOS's core hardware invariants:

1. **`0.0%` idle CPU**: At rest, `barctl ping` must report `"animating":false` and the 60 Hz display loop must be suspended to `0 FPS`.
2. **`< 35 MB` resident RAM**: Keep AppKit UI pure and native (no SwiftUI/WebView bloat); preview and settings windows must deallocate cleanly on close.
3. **True `#000000` OLED black**: Background pixels at rest must remain pure black to prevent OLED power draw and burn-in.
4. **Never wake the AMD dGPU on dual-GPU Intel Macs**: Keep `NSSupportsAutomaticGraphicsSwitching = true` and select the low-power integrated GPU (`MTLDevice.isLowPower`).
5. **Zero-sudo telemetry & privacy-first defaults**: No privileged helpers, auto-skip password manager clipboard entries, and keep Calendar Next-Up strictly opt-in.

## Pull Request Checklist

- [ ] `./build-mac.sh --universal --no-install` succeeds with zero errors or Objective-C `-Werror` warnings.
- [ ] `codesign --verify --deep --strict build/BarOS.app` passes.
- [ ] `barctl ping` reports `"animating":false` when idle.
- [ ] `barctl doctor` returns clean JSON with valid GPU/sensor detection.
- [ ] Any IPC protocol or CLI changes are documented in `README.md` / `CONTRACT.md` / `HANDY_BRIDGE.md`.
- [ ] No personal machine paths, tokens, or IP addresses are committed.

## Reporting Bugs

Please open an issue using the **Bug Report** template and include the JSON output from `barctl doctor` (or **BarOS Menu Bar → Copy Diagnostics**).
