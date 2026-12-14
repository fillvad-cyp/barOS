<div align="center">

# BarOS `v0.4.0`

**An alive, true-black `#000000` Metal OLED Touch Bar OS for Apple Silicon & Intel MacBook Pro.**

[![macOS 13+](https://img.shields.io/badge/macOS-13.0%2B-000000?style=flat-square&logo=apple&logoColor=white)](https://github.com/fillvad-cyp/barOS/releases)
[![Universal Binary](https://img.shields.io/badge/arch-arm64%20%2B%20x86__64-38BDF8?style=flat-square)](https://github.com/fillvad-cyp/barOS/releases)
[![Swift 6 + Metal](https://img.shields.io/badge/Swift%206%20%2B%20Metal-Zero%20Deps-F59E0B?style=flat-square)](CONTRACT.md)
[![License: MIT](https://img.shields.io/badge/license-MIT-22C55E?style=flat-square)](LICENSE)
[![Release](https://img.shields.io/github/v/release/fillvad-cyp/barOS?style=flat-square&color=A855F7)](https://github.com/fillvad-cyp/barOS/releases)

`~1 MB Universal Binary (M1/M2 + Intel)` · `0.0% Idle CPU (0 FPS at rest)` · `< 35 MB RAM` · `Zero Xcode.app Required`

</div>

---

**BarOS v0.4** replaces macOS's stock Touch Bar with a razor-sharp, full-width (`2008×60 px @2x`) OLED surface driven by runtime-compiled Metal GPU shaders, tactile keyboard light choreography, a **5-instrument multi-touch OLED Musical Instruments & Live DJ Jam Studio** (with real-time **CoreAudio Process Tap** BPM & key detection for **Yandex Music web/app, Spotify, and YouTube**), and a zero-idle-CPU Unix socket bus (`/tmp/touchbar-os.sock`).

Built natively in Swift 6, Objective-C (`DFRFoundation`), AppKit, Metal, `CoreAudio`, and `AVFoundation` — with zero Electron, zero SwiftUI bloat, zero BlackHole drivers, and zero subscriptions.

## What Makes BarOS Unforgettable

### Live DJ Jam Sync & 5-Instrument OLED Studio
Turn your Touch Bar into a 5-instrument multi-touch OLED synth & live DJ performance studio anytime from the subtle far-right micro-button, the `⌃` layer, Menu Bar (**`🎵 Музыкальные инструменты ▸`**), **Settings → Музыкальные инструменты**, or `barctl instrument <piano|drums|guitar|theremin|dj>`:

- **🎧 Live DJ Jam Sync (CoreAudio Process Tap — Yandex Music web/app, Spotify, YouTube!)**:
  - On macOS 14.2+, BarOS taps system audio natively via `AudioHardwareCreateProcessTap` while **excluding BarOS's own synth** — zero feedback loop, zero BlackHole/Loopback driver required!
  - Lazily starts *only* while Musical Instruments mode + Jam Sync are active, and tears down completely on exit (`0.0%` idle CPU).
  - Real-time **BPM & Beat Phase Tracker** (`75–168 BPM`) + **12-Bin Goertzel Chromagram & Krumhansl-Kessler 24-Key Detector** locks onto your playing track's tempo and key (`Am`, `Fm`, `Cm`, `G`, etc.) within ~2–3 seconds and drives a crisp **top 2 px OLED Beat Pulse** across the bar!
  - Seamless manual BPM & Key (`C–B`, Minor/Major) fallback on macOS 13 or whenever Audio Capture permission isn't granted.
- **✨ Autotune Scale Lock (Never Hit a Wrong Note)**:
  - **🎹 Polyphonic OLED Piano**: 2-octave dark-glass keyboard (`C4–B5`, shiftable `C2–C6`, up to 10-finger chords & glissando, **Warm Rhodes EP** / **Neon OLED Synth** / **Retro 8-Bit**) — with **Autotune** snapping off-scale hits to the nearest in-key note with a subtle 32 ms glide + delicate in-key scale dots on OLED keys!
  - **🎸 Karplus-Strong Guitar & Bass (Auto-Key)**: 12-fret physical-modeling pentatonic fretboard (**Acoustic Pluck** / **Funk Electric Bass**) that auto-transposes live to the playing track's exact Key & Mode (Major/Minor).
  - **✨ XY Laser Theremin (Autotune Ribbon)**: Continuous 4-voice multi-touch OLED plasma ribbon (**Ambient Space Pad** / **Sci-Fi Theremin Lead**) with live **38 ms liquid Autotune pitch-snap** onto the song's exact scale degrees!
- **🥁 808 / 909 Drum Pads + BPM-Synced Trap/DJ Drum Rolls**:
  - 8 multi-touch OLED beat pads (`KICK`, `SNARE`, `CLAP`, `CH`, `OH`, `TOM`, `RIM`, `808/CRASH`) with synthesized **Classic TR-808** and **Electro 909** kits.
  - **Hold any pad** while Jam Sync is ON to trigger a **BPM-synced 1/16th trap/DJ roll**, with soft beat quantization keeping every hit locked in the pocket!
- **🎛️ 5th Instrument — DJ Performance Pad Studio (`barctl instrument dj`)**:
  - 8 live **Beat- & Key-Synced DJ FX Pads** — `DROP`, `RISER`, `ROLL`, `CHORD`, `ARP`, `STAB`, `LASER`, `CLAP` — all synthesized in real time by BarOS's audio engine tuned to your track's live BPM & musical key!
- **Zero-Dependency Lazy `AVAudioEngine`**: Real-time DSP synthesizer initializes *only* when entering Musical Instruments mode and tears down immediately on exit (`0.0%` CPU & `0 MB` audio buffer at rest). Works with both Touch Bar multi-touch and mouse click/drag in the Desktop Preview Window!

### Alive OLED Micro-FX
Every keystroke and system moment feels unmistakably physical on pure `#000000` OLED glass — waking Metal to silky `60 FPS` for `220–560 ms`, then instantly suspending back to `0 FPS` / `0.0%` CPU:

- **Boosted Vivid Metal Shaders + Instant Preview**: Crisp, high-contrast OLED waves you can test anytime in one click with **`🧪 Тест Micro-FX`** inside **Settings → Основные**.
- **Enter Shockwave & `⌘+Enter` Send Impulse**: Neon silk wavefronts born directly above your physical `Return` key (`x = 0.86`).
- **Shortcut Light Grammar**:
  - **`⌘C` Copy**: Twin violet ribbons glide inward from both edges to center *(also triggers automatically on clipboard changes even without Accessibility!)*.
  - **`⌘V` Paste**: Cyan silk bloom expands outward from center.
  - **`⌘S` Save**: Razor-thin emerald light bead sweeps left → right.
  - **`⌘Z` Undo**: Warm amber rollback sweep right → left.
  - **`⌘W` / `⌘Q`**: Crisp inward center collapse.
  - **`⌘⇧3` / `⌘⇧4` / `⌘⇧5`**: Crisp white horizontal camera shutter slit closing to `#000000`.
- **Keylight Horizon** *(optional `Full Keylight` mode)*: Tiny 2–3 px bottom-edge OLED sparks directly above each physical key you press, with a wider shimmer over the Spacebar.
- **System Waves & Glints**: Language Sweep on `EN`/`RU` layout switches, emerald Charging Wave when plugging in power, pearly cyan acoustic ripple on AirPods / audio output switches, and delicate brand-colored **App Glint** on app switches.

### Handy 2.0 Dynamic Island
First-class bidirectional voice dictation bridge streaming 16-bin microphone FFT levels at `60 FPS` into BarOS's Metal aurora shader:

- 3 selectable styles: **Dynamic Island (Split)**, **Ambient Edge Wave**, and **Full Cinema Aurora**.
- Live elapsed timer, preset badge switcher, streaming partial transcript, reverse Touch Bar controls (`Cancel` / `Finish` / `Copy`), and post-dictation action strip. See [`HANDY_BRIDGE.md`](HANDY_BRIDGE.md).

### V3 Code Agent Radar
Live Touch Bar pill for **V3 Code**, **Claude Code**, **Codex**, and custom shell tasks (`thinking` / `coding` / `waiting` / `done` / `error`) — with a gentle breathing amber edge pulse the moment an agent needs approval or emerald pulse when a build completes.

### Fluid Gestures, Clean Modifier Layers & Zero-Sudo Telemetry
- **Anywhere-on-Bar Multi-Touch**:
  - **2-finger slide**: Smooth CoreAudio volume + liquid Metal wave
  - **3-finger slide**: Smooth `DisplayServices` display brightness
  - **2-finger tap**: Media Play / Pause · **1-finger swipe / drag on media**: Next / Previous / Scrub
  - **3-finger tap**: Mic Mute toggle *(configurable)* · **4-finger tap**: Hide / Show BarOS *(configurable)*
- **Smart Debounced Modifier Layers** *(zero flicker on `⌘C`/`⌘V`/`⌘Tab`)*:
  - **Hold `⌃ Control`** *(or `Fn` in Settings)*: 5 crisp toggles — **Audio Output Switcher**, **Mic Mute**, **`🎵 Инструменты`**, **Micro-FX Mode**, and **OLED Theme** (**Cyber Cyan**, **Pure Mono**, **Amber CRT**, **Emerald Matrix**, **Sakura Neon**)
  - **Hold `⌘`**: Privacy-safe 5-slot Clipboard History *(auto-skips 1Password / concealed / transient entries)*
  - **Hold `⌥`**: Context-aware actions for the frontmost app (**V3 Code**, **Browsers**, **IDEs & Terminals**, **Finder**, **Telegram**, plus custom profiles in `config.json`)
- **Zero-Sudo M1/M2 & Intel Telemetry + Mic Guard**:
  - Live SoC / CPU die temp (`°C` / `°F`), system Watts (`SMC PSTR`), optional CPU% & Fan RPM, Intel dual-GPU `iGPU/dGPU` badge *(auto-hidden on Apple Silicon)*, `EN`/`RU` input layout, battery %, and clock — tap to peek RAM, Fan RPM, and battery time remaining.
  - **Mic Guard**: Live red pill whenever any app activates your microphone (tap to mute).
- **Desktop Touch Bar Preview & Compact 2-Tab Settings**:
  - No Touch Bar? BarOS automatically opens its floating **Touch Bar Preview Window** (`1x / 1.5x` zoom, clickable hit targets & full mouse play for all 5 instruments including DJ Pads & Jam Sync toggles, built-in `🎵 Инструменты`, `⚡ FX Wave`, `Handy Split`, `V3 Agent`, `Aurora`, and `2008×60 @2x` `Save PNG`).
  - Clean 2-tab native AppKit **Settings (`⌘,`)** (**`Основные`** with **`🧪 Тест Micro-FX`** & **`Музыкальные инструменты`** with **🎧 DJ Jam Sync** controls) + Global Toggle Hotkey **`⌃⌥⌘B`** + **Launch at Login**.

---

## Compatibility Matrix

| Mac Model | Architecture | Touch Bar Hardware | Telemetry Sensors | Virtual `esc` |
| --- | --- | --- | --- | --- |
| **MacBook Pro 13" M1 / M2** (`MacBookPro17,1`, `Mac14,7`) | `arm64` native | Full-width DFR | SoC die temp (SMC `Tp0*` + `IOHID`), Watts, Battery, RAM | Physical Esc (off in `auto`) |
| **MacBook Pro 16" 2019** (`MacBookPro16,1`) | `x86_64` native | Full-width DFR | Intel SMC (`TC0*`, `F0Ac`/`F1Ac`, `PSTR`), `iGPU`/`dGPU` badge | Physical Esc (off in `auto`) |
| **MacBook Pro 13" / 15" (2016–2020)** | `x86_64` native | Full-width DFR | Intel SMC temp, fan, watts, battery | **Auto-enabled** on 2016–2019 models without physical Esc |
| **Any Non-Touch-Bar Mac (M1–M4 / Intel)** | Universal | Desktop Preview Window (auto-opens) | Full Apple Silicon / Intel telemetry | Configurable (`always` / `never`) |

- **Requires:** macOS 13.0 (Ventura) or later *(macOS 14.2+ for CoreAudio Process Tap live audio Jam Sync; automatic manual BPM/Key fallback on macOS 13)*. SIP remains **fully enabled**.
- **GPU Safety:** `NSSupportsAutomaticGraphicsSwitching = true` + explicit low-power `MTLDevice` selection ensures dual-GPU Intel MacBook Pros never wake the discrete AMD GPU.

---

## How BarOS Compares

| Feature | **BarOS v0.4** | Stock macOS | BetterTouchTool | Pock | MTMR |
| --- | :---: | :---: | :---: | :---: | :---: |
| **Idle CPU** | **`0.0%` (0 FPS)** | `~0.1%` | `1–4%` | `0.5–2%` | `0.5–2%` |
| **Memory Footprint** | **`16–32 MB`** | System | `80–200 MB` | `45–90 MB` | `40–80 MB` |
| **Metal GPU Micro-FX Shaders** | **Yes (60 FPS on-demand)** | No | No | No | No |
| **5-Instrument OLED Studio + Live DJ Jam Sync** | **Built-in (`CoreAudio` Tap + Autotune)** | No | No | No | No |
| **Universal `arm64` + `x86_64`** | **Yes** | Yes | Yes | Partial | Intel / fork |
| **Zero-Sudo M1/M2 & Intel Telemetry** | **Built-in** | No | Plugins | Limited | Shell scripts |
| **Unix Socket IPC, CLI & V3 Agent Radar** | **`barctl` + NDJSON** | No | AppleScript | No | No |
| **Desktop Preview Window + `@2x` PNG** | **Built-in** | No | No | No | No |
| **License & Price** | **MIT (Free & OSS)** | Bundled | Paid | Free / OSS | Free / OSS |

---

## Installation

### Option 1: One-Line Installer (Recommended)

Downloads the latest Universal Release, verifies SHA-256, clears Gatekeeper quarantine (`xattr -cr`), links `barctl`, and launches BarOS:

```bash
curl -fsSL https://raw.githubusercontent.com/fillvad-cyp/barOS/main/packaging/install.sh | bash
```

Prefer compiling locally from source (requires only Xcode Command Line Tools)?

```bash
curl -fsSL https://raw.githubusercontent.com/fillvad-cyp/barOS/main/packaging/install.sh | bash -s -- --from-source
```

### Option 2: Homebrew Cask

```bash
brew install --cask --no-quarantine fillvad-cyp/tap/baros
```

*(Or from a local checkout: `brew install --cask --no-quarantine ./packaging/baros.rb`.)*

### Option 3: Build From Source (No Xcode.app Needed)

Only Apple's lightweight Command Line Tools (`xcode-select --install`) are required:

```bash
git clone https://github.com/fillvad-cyp/barOS.git
cd barOS
./build-mac.sh --universal
open -g -a /Applications/BarOS.app
```

You can also link the bundled CLI anytime from **BarOS Menu Bar → Install barctl CLI…**.

---

## `barctl` CLI & Remote SSH Forwarding

BarOS exposes a fast NDJSON Unix domain socket at `/tmp/touchbar-os.sock` (mode `0600`) controlled via `barctl`:

```bash
# Daemon health & full diagnostics JSON
barctl ping
barctl doctor

# Musical Instruments & Live DJ Jam Studio (Piano, 808/909 Drums, Guitar/Bass, Laser Theremin, DJ Pads)
barctl instrument piano                   # open Piano (optional: electricPiano | neonSynth | chiptune)
barctl instrument drums 909               # open 808/909 Drum Pads + 1/16 BPM Hold Roll (kit808 | kit909)
barctl instrument guitar bass             # open Auto-Key Karplus-Strong Guitar/Bass (acoustic | bass)
barctl instrument theremin lead           # open Autotune XY Laser Theremin (pad | lead)
barctl instrument dj                      # open 8-pad Beat- & Key-Synced DJ Performance Studio
barctl instrument toggle                  # on | off | toggle
barctl piano patch neonSynth              # backwards-compatible Piano alias

# Live DJ Jam Sync (CoreAudio Process Tap BPM & Key + Autotune + Beat Quantize)
barctl jam on                             # on | off — enable live audio BPM/Key tracking
barctl jam autotune on                    # on | off — snap Piano & Theremin to playing song's scale
barctl jam quantize on                    # on | off — beat-quantized hits & 1/16 BPM drum rolls

# Alive OLED Micro-FX pulses & mode
barctl fx enter                           # enter | cmd_enter | copy | paste | save | undo | close | shutter | spark | lang | glint
barctl fx spark 0.45 "#38BDF8"
barctl fx-mode fullKeylight               # shortcutsAndEnter | fullKeylight | off

# Switch OLED theme live
barctl theme cyberCyan                    # cyberCyan | pureMono | amberCRT | emeraldMatrix | sakuraNeon

# AI Agent Radar (V3 Code / Claude Code / Codex)
barctl agent coding v3code "Building Metal shaders" --name "V3 · barOS" --count 3 --progress 0.65
barctl agent waiting v3code "Needs approval" --name "V3 · barOS"
barctl agent done v3code "All checks passed" --name "V3 · barOS"

# Handy 2.0 voice style, demo & reverse event stream
barctl handy style split                  # split | edge | full
barctl handy demo 5
barctl listen

# Toast, notifications, progress, media, and aurora demo
barctl toast "Deploy complete" "#22C55E" 2.5
barctl notify telegram "Alex: Ready to ship?" 2 "#2AABEE"
barctl progress 0.72 "Compiling" build "#38BDF8"
barctl media "Midnight City" "M83" play 0.42
barctl aurora demo
barctl clear all

# Forward commands from a remote Linux/dev box to your MacBook over SSH
barctl --ssh my-macbook toast "Remote tests green!" "#22C55E"
# Or set BAROS_SSH_HOST=my-macbook once in your shell profile
```

---

## V3 Code, Claude Code, Codex & Handy 2.0 Integrations

### AI Coding Agents & Shell Wrapper

Ready-to-use hooks live under [`integrations/`](integrations/):

- **V3 Code / Claude Code / Codex**: Hook agent lifecycle events (`coding`, `waiting`, `done`, `error`) directly into `barctl agent` so your Touch Bar gently pulses amber the moment an agent needs approval or emerald when a run finishes.
- **Any long-running CLI command**: Wrap builds, tests, or deploys with `integrations/baros-run.sh` to show live progress + completion toast automatically (works locally and over `BAROS_SSH_HOST`).

### Handy 2.0 Voice Dictation Bridge

See [`HANDY_BRIDGE.md`](HANDY_BRIDGE.md) for the complete zero-dependency Rust bridge that streams 16-bin microphone FFT levels at 60 FPS into BarOS's Metal aurora shader and supports bidirectional Touch Bar controls (`Cancel`, `Finish`, `Copy`, preset & style switching) with automatic fallback when BarOS isn't running.

---

## Configuration & Shortcuts

Settings are persisted at **`~/.config/baros/config.json`** and can be edited either through the compact 2-tab **Settings… (`⌘,`)** window (**`Основные`** & **`Музыкальные инструменты`**) or directly in any editor (reload live with `barctl config reload`):

| Shortcut / Control | Action |
| --- | --- |
| **`⌃⌥⌘B`** | Global hotkey to Hide / Show BarOS (or Desktop Preview) |
| **`⌘,`** | Open compact native BarOS Settings window |
| **Menu Bar → `🎵 Музыкальные инструменты ▸`** | Open Piano, 808/909 Drum Pads, Guitar/Bass, XY Laser Theremin, or DJ-Пульт (Beat & Key FX) |
| **Menu Bar → Touch Bar Preview…** | Open floating `1x / 1.5x` preview window + `@2x` PNG export |
| **Menu Bar → Copy Diagnostics** | Copy `barctl doctor` JSON for bug reports |

<details>
<summary>Example <code>~/.config/baros/config.json</code> (including custom <code>⌥</code> app profiles)</summary>

```json
{
  "clipboardHistoryEnabled": true,
  "customOptProfiles": {
    "com.apple.Xcode": [
      {
        "accentHex": "#22C55E",
        "id": "xcode.build",
        "label": "Build",
        "shortcutKeyCode": 11,
        "shortcutModifiers": ["cmd"]
      }
    ]
  },
  "drumKit": "kit808",
  "enableAppGlint": true,
  "enableAudioWave": true,
  "enableChargingWave": true,
  "enableLayoutFlash": true,
  "enableMicGuard": true,
  "enableTouchRipple": true,
  "fourFingerTapAction": "toggle_hide",
  "guitarTone": "acoustic",
  "handyDisplayStyle": "split",
  "hardwareLayerModifier": "control",
  "jamAutoTuneEnabled": true,
  "jamBeatQuantizeEnabled": true,
  "jamManualBPM": 120,
  "jamManualIsMinor": true,
  "jamManualRoot": 9,
  "jamSyncEnabled": true,
  "microFXMode": "shortcutsAndEnter",
  "pianoPatch": "electricPiano",
  "pinnedApps": ["org.v3code.app", "com.mitchellh.ghostty"],
  "selectedInstrument": "piano",
  "showInstrumentButton": true,
  "telemetry": {
    "showBattery": true,
    "showCPU": false,
    "showClock": true,
    "showFan": false,
    "showGPU": true,
    "showLayout": true,
    "showTemp": true,
    "showWatts": true
  },
  "theme": "cyberCyan",
  "thereminTone": "pad",
  "threeFingerTapAction": "mic_mute",
  "use24HourClock": true,
  "useFahrenheit": false,
  "virtualEscMode": "auto"
}
```

</details>

---

## Troubleshooting

- **"BarOS.app is damaged" or Gatekeeper warning on first launch:**
  BarOS is open-source and ad-hoc signed without paid Apple notarization. Clear the quarantine flag once:
  ```bash
  xattr -cr /Applications/BarOS.app
  open -a /Applications/BarOS.app
  ```
- **Keyboard Micro-FX, Dock unread badges, or `⌥` app shortcuts aren't firing:**
  Click **BarOS Menu Bar → ⚠ Grant Accessibility Permission…** (or **Settings → Grant Accessibility…**) and enable **BarOS** in **System Settings → Privacy & Security → Accessibility**. Use **`🧪 Тест Micro-FX`** in **Settings → Основные** to preview OLED waves immediately.
- **Live DJ Jam Sync shows `Ручной режим` instead of `● Слушаю трек`:**
  Live system audio tracking requires **macOS 14.2+** and **System Audio Recording Only** permission (macOS prompts automatically the first time Jam Sync starts — you can also verify under **System Settings → Privacy & Security → Screen & System Audio Recording**). Without it (or on macOS 13), BarOS seamlessly uses your manual BPM & Key (`Settings → Музыкальные инструменты`) to keep Autotune, Drum Rolls, and DJ Pads locked in time and in key.
- **Holding `Fn` shows F1–F12 instead of BarOS hardware toggles:**
  macOS intercepts `Fn` when *"Press 🌐/Fn key to show F1, F2, etc."* is enabled. By default BarOS binds the Hardware Layer to **`⌃ Control`** so it works immediately without changing macOS keyboard settings. You can switch to `Fn` anytime in **Settings → System**.
- **Verify sensors, GPU, Micro-FX, DJ Jam Sync, and Touch Bar state:**
  Run `barctl doctor` (or click **Menu Bar → Copy Diagnostics**) to inspect the active Metal GPU, temperature sensor source, Micro-FX mode, Musical Instruments & DJ Jam Sync telemetry (`Jam Sync`, `Jam Audio Tap`, `Jam BPM`, `Jam Key`, `Autotune`), DFR hardware status, Accessibility, and Input Monitoring status.
- **Restore the stock macOS Touch Bar:**
  Press **`⌃⌥⌘B`** to toggle BarOS off temporarily, or choose **Quit BarOS** from the menu bar to restore the stock Touch Bar immediately.

---

## Contributing & License

Contributions are welcome! See [`CONTRIBUTING.md`](CONTRIBUTING.md) and [`CONTRACT.md`](CONTRACT.md) to get started.

Licensed under the [MIT License](LICENSE) © 2026 `fillvad-cyp`.
