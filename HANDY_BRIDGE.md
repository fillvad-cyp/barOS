# Handy ↔ BarOS Touch Bar Bridge Guide

This guide explains how to connect `handy-fork` to **BarOS** over `/tmp/touchbar-os.sock` so Handy's live 16-bin FFT spectrum drives BarOS's Metal OLED aurora shader whenever BarOS is running — and automatically falls back to Handy's standalone ObjC system-modal Touch Bar (`src-tauri/objc/touchbar.m`) when BarOS is not running.

## Design Properties

- **Zero Touch Bar conflicts:** When BarOS is reachable, Handy never presents `presentSystemModalTouchBar:`. If BarOS starts mid-session, Handy explicitly dismisses its standalone modal bar (`HANDY_TB_HIDDEN`).
- **Zero idle overhead:** Uses a 2-second negative-probe backoff when `/tmp/touchbar-os.sock` is absent, and keeps a single persistent non-blocking `UnixStream` while BarOS is running (zero per-frame `connect()` churn).
- **Audio-thread safe:** `update_levels()` uses `try_lock()`, non-blocking writes, and a pre-allocated reusable line buffer — it never blocks the microphone callback.
- **Crash-safe failsafe:** BarOS automatically resets `handy` to `.hidden` if no `recording` updates arrive for 10 seconds, so a crashed Handy process can never freeze the Touch Bar.
- **Zero ObjC changes required:** `handy-fork/src-tauri/objc/touchbar.m` stays untouched as the standalone fallback.

---

## Wire Protocol (NDJSON over `/tmp/touchbar-os.sock`)

Each frame is a single UTF-8 JSON line terminated by `\n`:

```json
{"type":"handy","state":"recording","levels":[0.120,0.450,0.780,0.640,0.510,0.420,0.360,0.290,0.240,0.190,0.150,0.120,0.090,0.070,0.050,0.030]}
{"type":"handy","state":"transcribing"}
{"type":"handy","state":"processing"}
{"type":"handy","state":"hidden"}
```

- `state`: `"recording" | "transcribing" | "processing" | "hidden"` (numeric codes `0..=3` are also accepted by `BarIPCServer`).
- `levels`: optional array of up to 16 floats in `0.0...1.0` (clamped and zero-padded to 16 bins by `BarIPCServer`).

---

## Minimal Rust Hook (`handy-fork/src-tauri/src/touchbar.rs`)

Replace `handy-fork/src-tauri/src/touchbar.rs` with the following drop-in implementation (stdlib only — no new `Cargo.toml` dependencies):

```rust
//! macOS Touch Bar live audio-reactive OLED animation bridge.
//! Streams 16-bin FFT levels to BarOS (`/tmp/touchbar-os.sock`) when available,
//! falling back cleanly to Handy's standalone ObjC modal Touch Bar otherwise.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i32)]
pub enum TouchBarState {
    Hidden = 0,
    Recording = 1,
    Transcribing = 2,
    Processing = 3,
}

#[cfg(target_os = "macos")]
mod macos {
    use super::TouchBarState;
    use std::fmt::Write as _;
    use std::io::{ErrorKind, Write as _};
    use std::os::unix::net::UnixStream;
    use std::path::Path;
    use std::sync::{Mutex, OnceLock};
    use std::time::{Duration, Instant};

    const BAROS_SOCK: &str = "/tmp/touchbar-os.sock";
    const PROBE_BACKOFF: Duration = Duration::from_secs(2);

    unsafe extern "C" {
        fn handy_touchbar_set_state(state: i32);
        fn handy_touchbar_update_levels(levels: *const f32, len: usize);
    }

    struct BarOsBridge {
        stream: Option<UnixStream>,
        last_probe: Option<Instant>,
        state: TouchBarState,
        fallback_active: bool,
        line_buf: String,
    }

    impl BarOsBridge {
        fn new() -> Self {
            Self {
                stream: None,
                last_probe: None,
                state: TouchBarState::Hidden,
                fallback_active: false,
                line_buf: String::with_capacity(256),
            }
        }

        fn state_name(state: TouchBarState) -> &'static str {
            match state {
                TouchBarState::Hidden => "hidden",
                TouchBarState::Recording => "recording",
                TouchBarState::Transcribing => "transcribing",
                TouchBarState::Processing => "processing",
            }
        }

        fn ensure_connected(&mut self) -> bool {
            if self.stream.is_some() {
                return true;
            }
            if let Some(last) = self.last_probe {
                if last.elapsed() < PROBE_BACKOFF {
                    return false;
                }
            }
            self.last_probe = Some(Instant::now());

            if !Path::new(BAROS_SOCK).exists() {
                return false;
            }

            match UnixStream::connect(BAROS_SOCK) {
                Ok(stream) => {
                    let _ = stream.set_nonblocking(true);
                    self.stream = Some(stream);
                    true
                }
                Err(_) => false,
            }
        }

        /// Returns `true` if BarOS owns the Touch Bar (sent or transiently backpressured),
        /// or `false` if BarOS is unavailable and Handy should use its standalone fallback.
        fn write_line_buf(&mut self) -> bool {
            let Some(stream) = self.stream.as_mut() else {
                return false;
            };
            match stream.write_all(self.line_buf.as_bytes()) {
                Ok(()) => true,
                Err(e) if e.kind() == ErrorKind::WouldBlock => {
                    // Drop single frame rather than blocking the audio callback.
                    true
                }
                Err(_) => {
                    self.stream = None;
                    self.last_probe = Some(Instant::now());
                    false
                }
            }
        }

        fn dismiss_fallback_if_needed(&mut self) {
            if self.fallback_active {
                self.fallback_active = false;
                unsafe {
                    handy_touchbar_set_state(TouchBarState::Hidden as i32);
                }
            }
        }
    }

    fn bridge() -> &'static Mutex<BarOsBridge> {
        static BRIDGE: OnceLock<Mutex<BarOsBridge>> = OnceLock::new();
        BRIDGE.get_or_init(|| Mutex::new(BarOsBridge::new()))
    }

    pub fn set_state(state: TouchBarState) {
        let Ok(mut guard) = bridge().lock() else { return };
        guard.state = state;

        // When BarOS is running, stream state over Unix socket and suppress standalone modal bar.
        if guard.ensure_connected() {
            guard.line_buf.clear();
            let _ = writeln!(
                guard.line_buf,
                r#"{{"type":"handy","state":"{}"}}"#,
                BarOsBridge::state_name(state)
            );
            if guard.write_line_buf() {
                guard.dismiss_fallback_if_needed();
                return;
            }
        }

        // BarOS unavailable: fall back to Handy's standalone ObjC Touch Bar.
        guard.fallback_active = state != TouchBarState::Hidden;
        unsafe {
            handy_touchbar_set_state(state as i32);
        }
    }

    pub fn update_levels(levels: &[f32]) {
        if levels.is_empty() {
            return;
        }
        // Never block the audio callback thread.
        let Ok(mut guard) = bridge().try_lock() else { return };

        if guard.state == TouchBarState::Recording && guard.stream.is_some() {
            guard.line_buf.clear();
            guard.line_buf.push_str(r#"{"type":"handy","state":"recording","levels":["#);
            for i in 0..16 {
                if i > 0 {
                    guard.line_buf.push(',');
                }
                let raw = levels.get(i).copied().unwrap_or(0.0);
                let val = if raw.is_finite() { raw.clamp(0.0, 1.0) } else { 0.0 };
                let _ = write!(guard.line_buf, "{:.3}", val);
            }
            guard.line_buf.push_str("]}\n");

            if guard.write_line_buf() {
                return;
            }

            // BarOS exited mid-recording: seamlessly activate standalone fallback.
            guard.fallback_active = true;
            unsafe {
                handy_touchbar_set_state(TouchBarState::Recording as i32);
            }
        }

        if guard.fallback_active {
            unsafe {
                handy_touchbar_update_levels(levels.as_ptr(), levels.len());
            }
        }
    }
}

pub fn set_state(state: TouchBarState) {
    #[cfg(target_os = "macos")]
    macos::set_state(state);
    #[cfg(not(target_os = "macos"))]
    {
        let _ = state;
    }
}

pub fn update_levels(levels: &[f32]) {
    #[cfg(target_os = "macos")]
    macos::update_levels(levels);
    #[cfg(not(target_os = "macos"))]
    {
        let _ = levels;
    }
}
```

> **Note on ObjC (`src-tauri/objc/touchbar.m`):** No modifications to `touchbar.m` are required because all routing happens in `touchbar.rs` before the C ABI boundary. Rust's Unix runtime ignores `SIGPIPE` by default, so a BarOS restart mid-recording safely produces `ErrorKind::BrokenPipe` and triggers fallback rather than terminating Handy.

---

## Verification

1. Confirm BarOS daemon is listening:
   ```bash
   barctl ping
   # {"ok":true,"version":"0.1.0","layer":"base","animating":false}
   ```
2. Verify the OLED aurora shader path without Handy running:
   ```bash
   barctl aurora demo
   ```
3. Rebuild Handy on `macbook-pro` and trigger a voice recording:
   - With **BarOS running**: BarOS renders the live 16-bin Metal aurora without Handy presenting its modal bar; releasing the hotkey transitions `recording → transcribing → processing → hidden`.
   - With **BarOS quit**: Handy detects the missing socket and immediately falls back to its native ObjC modal Touch Bar (`touchbar.m`).
