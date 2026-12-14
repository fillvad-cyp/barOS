# barOS — Agent Project Notes

- **Target hardware:** `MacBookPro16,1` (16" 2019, Intel i7-9750H x86_64, Intel UHD 630 + AMD Radeon Pro 5300M, macOS 15.8.3, SIP enabled, Xcode CLT `swiftc 6.1.2` + `clang 17`, NO Xcode.app).
- **SSH access:** `ssh macbook-pro` (`w4f@100.79.234.64` over Tailscale). Always use `bash -s` (remote login shell is `zsh`).
- **Metal shaders:** Compiled at runtime via `MTLDevice.makeLibrary(source:options:)` in `Sources/Renderer/MetalShaders.swift` (no `xcrun metal` / Xcode.app needed).
- **DFR private API:** `Sources/Core/DFRBridge.m` uses `DFRFoundation` `DFRSystemModalShowsCloseBoxWhenFrontMost(NO)` + `presentSystemModalTouchBar:placement:systemTrayItemIdentifier:` (`placement = 1`).
- **Hardware telemetry:** Zero-sudo 80-byte x86_64 `AppleSMC` IOKit struct in `Sources/System/HardwareTelemetry.swift` (`TC0P`/`TC0E` die temp, `F0Ac`/`F1Ac` fan RPM) + `AppleSmartBattery` + `DisplayServices.framework` + `MediaRemote.framework`.
- **Architecture contract:** See `CONTRACT.md` and `HANDY_BRIDGE.md`.
- **Performance invariants:** Stay `< 35 MB` RAM, `0.0%` idle CPU (`animating: false` at rest via `barctl ping`), `NSSupportsAutomaticGraphicsSwitching = true` (never wake AMD dGPU), pure `#000000` OLED background.
