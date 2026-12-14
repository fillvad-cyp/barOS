# BarOS (TouchBar OS) — Shared Swift/ObjC Interface Contract (v0.4 "DJ Live Jam Sync & Micro-FX Boost")

Shared data types are ALREADY updated on disk in:
- `Sources/Core/TouchBarState.swift`
- `Sources/Core/BarConfig.swift`

Read those two files FIRST! Every delegate owns ONLY its assigned files (strictly disjoint, zero overlap).

## New in v0.4
1. **Real-Time Live DJ Jam Sync (`Sources/System/LiveJamEngine.swift` — NEW!)**:
   - Uses macOS 14.2+ **CoreAudio Process Tap** (`CATapDescription(stereoGlobalTapButExcludeProcesses: [selfProcessAudioObjID])` + `AudioHardwareCreateProcessTap` + private aggregate device + `AudioDeviceCreateIOProcIDWithBlock`) to listen directly to **Yandex Music (website OR desktop app), Spotify, YouTube — ANY audio playing on Mac**, while **EXCLUDING BarOS's own synth** so there is ZERO feedback loop and ZERO BlackHole driver needed!
   - Lazily started ONLY while `state.instrument.isActive && state.instrument.jam.syncEnabled` (torn down completely on exit -> `0.0%` idle CPU!).
   - Real-time **BPM & Beat Phase Tracker** (low-pass kick/bass onset flux + comb-filter autocorrelation `75...168 BPM`) + **12-Bin Goertzel Chromagram + Krumhansl-Kessler 24-Key Detector** (locks onto `Am`, `Fm`, `Cm`, `G`, etc. within ~2–3s!).
   - Clean fallback on macOS 13 or if Audio Capture permission isn't granted: uses `jamManualBPM` + `jamManualRoot`/`jamManualIsMinor` and still powers Beat Quantize, Drum Rolls, Autotune, and DJ Pads!
2. **Autotune / Scale Lock + BPM-Synced Drum Rolls + 5th Instrument `🎛️ DJ`**:
   - **Piano:** `autoTuneEnabled` snaps any off-scale key to nearest in-key note with subtle 32ms autotune glide + shows subtle scale dots on in-key OLED keys!
   - **Guitar / Bass:** auto-transposes 12-fret pentatonic fretboard to the detected song's exact Key & Mode (Major/Minor)!
   - **Theremin / Laser Ribbon:** live **Autotune pitch-snap** (38ms liquid glide onto exact scale degrees of the song)!
   - **Drums:** holding a drum pad while Jam Sync is ON triggers a **BPM-synced 1/16th trap/DJ roll**! Soft beat quantization keeps hits locked in pocket!
   - **5th Instrument `🎛️ DJ` (`.dj`)**: 8 Beat- & Key-Synced DJ Performance Pads (`DROP`, `RISER`, `ROLL`, `CHORD`, `ARP`, `STAB`, `LASER`, `CLAP`) — all synthesized real-time in `PianoSynth` tuned to the song's live BPM & Key!
   - **Top 2px OLED Beat Pulse** in Instrument Mode synced to `jam.lastBeatTimestamp` & `jam.beatIndex` (`0` = bright downbeat!).
3. **Micro-FX Reliability & Visibility Fix**:
   - Boost Micro-FX shader visibility & richness in `MetalShaders.swift` (crisp, vivid, unmistakable on physical OLED!).
   - Add zero-permission clipboard-change `.copyIn` trigger in `LayerController.swift` (works even without Accessibility!).
   - Add `inputMonitoringTrusted` (`CGPreflightListenEventAccess()`) to `barctl doctor` + add a **"🧪 Тест Micro-FX"** preview button + Accessibility status hint right inside `SettingsWindowController.swift`!

## Delegate Ownership
- **Delegate 1 (`baros-dj-core`)**: `Sources/Core/GestureEngine.swift`, `Sources/Core/BarCanvasView.swift`
- **Delegate 2 (`baros-dj-renderer`)**: `Sources/Renderer/MetalShaders.swift`, `Sources/Renderer/BarOLEDViewRenderer.swift`
- **Delegate 3 (`baros-dj-audio-jam`)**: `Sources/System/LiveJamEngine.swift` (NEW), `Sources/System/PianoSynth.swift`, `Sources/System/LayerController.swift`
- **Delegate 4 (`baros-dj-ui-cli`)**: `Sources/UI/SettingsWindowController.swift`, `Sources/UI/PreviewWindowController.swift`, `Sources/AppMain.swift`, `Sources/IPC/IPCServer.swift`, `CLI/barctl.swift`, `Resources/Info.plist`, `build-mac.sh`, `README.md`
