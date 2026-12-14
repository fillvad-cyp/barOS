# barOS — Agent Project Notes

- **Target hardware:** Universal Binary (`arm64` + `x86_64`, `LSMinimumSystemVersion = 13.0`):
  - **Apple Silicon (`arm64`):** MacBook Pro 13" M1 (`MacBookPro17,1`) & M2 (`Mac14,7`)
  - **Intel (`x86_64`):** MacBook Pro 16" (2019 `MacBookPro16,1`, Intel UHD 630 + AMD Radeon Pro 5300M) and 13"/15" Touch Bar models (2016–2020)
  - **Non-Touch-Bar Macs:** Auto-opens the floating Desktop Preview Window (`PreviewWindowController`) when `BarOSHasDFRHardware()` is false
- **Toolchain:** Xcode Command Line Tools (`swiftc 6.1+` + `clang 17`), NO Xcode.app required. All Swift files compile as one module via `build-mac.sh` (`--universal`, `--arch`, `--dmg`, `--zip`, `--no-install`).
- **Metal shaders:** Compiled at runtime via `MTLDevice.makeLibrary(source:options:)` in `Sources/Renderer/MetalShaders.swift` (no `xcrun metal` needed). Selects low-power GPU (`isLowPower`) on dual-GPU Intel Macs.
- **DFR private API:** `Sources/Core/DFRBridge.m` uses `DFRFoundation` `DFRSystemModalShowsCloseBoxWhenFrontMost(NO)` + `presentSystemModalTouchBar:placement:systemTrayItemIdentifier:` (`placement = 1`) and detects Touch Bar hardware via `BarOSHasDFRHardware()`.
- **Hardware telemetry:** Zero-sudo telemetry in `Sources/System/HardwareTelemetry.swift`:
  - Apple Silicon (`arm64`): SMC `Tp0*` + `IOHIDEventSystemClient` (`PMU tdie*` / `SOC MTR Temp Sensor*`) fallback
  - Intel (`x86_64`): 80-byte `AppleSMC` IOKit struct (`TC0P`/`TC0E` die temp, `F0Ac`/`F1Ac` fan RPM, `PSTR` system watts)
  - Shared: `AppleSmartBattery`, Mach RAM, `DisplayServices.framework`, `CoreAudio`, `MediaRemote.framework` (+ `DistributedNotificationCenter` fallback), Carbon `TIS` input layout, opt-in `EventKit`.
- **Architecture contract:** See `CONTRACT.md` and `HANDY_BRIDGE.md`.
- **Performance invariants:** Stay `< 35 MB` RAM, `0.0%` idle CPU (`animating: false` at rest via `barctl ping`), `NSSupportsAutomaticGraphicsSwitching = true` (never wake AMD dGPU), pure `#000000` OLED background.
