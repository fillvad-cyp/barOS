# Handy 2.0 ↔ BarOS Bidirectional Touch Bar Bridge Guide

This guide explains how to connect `handy-fork` to **BarOS (IPC v0.2.0)** over `/tmp/touchbar-os.sock` (or `$BAROS_SOCK`) for a full **bidirectional** Touch Bar experience:

- **Handy → BarOS:** Streams live 16-bin FFT audio spectrum, display style (`split` / `edge` / `full`), active & available presets, live partial transcription text, recording timestamp, and post-dictation preview strip to BarOS's Metal OLED shader.
- **BarOS → Handy:** Pushes non-blocking reverse `handy_action` events back over the same Unix socket whenever you tap Touch Bar controls (`stop`, `cancel`, `preset`, `style`, `undo`, `copy`, `rewrite`).
- **Automatic fallback:** When BarOS is not running, Handy falls back seamlessly to its standalone ObjC modal Touch Bar (`src-tauri/objc/touchbar.m`).

## Design Properties

- **Zero Touch Bar conflicts:** When BarOS is reachable, Handy never presents `presentSystemModalTouchBar:`. If BarOS starts mid-session, Handy explicitly dismisses its standalone modal bar (`HANDY_TB_HIDDEN`).
- **Zero idle overhead:** Uses a 2-second negative-probe backoff when `/tmp/touchbar-os.sock` is absent, keeps a single persistent non-blocking `UnixStream` while BarOS is running, and uses kernel `poll(..., -1)` on the background reverse-action reader thread (**0.0% idle CPU**).
- **Audio-thread safe:** `update_levels()` uses `try_lock()`, keeps `O_NONBLOCK` enabled on the socket at all times (never cleared by the reader thread), and writes from a pre-allocated reusable line buffer — it never blocks the microphone callback.
- **Crash-safe failsafe:** BarOS automatically resets `handy` to `.hidden` if no `recording` updates arrive for 10 seconds, and auto-expires the post-dictation action strip after 5.5 seconds at 0 FPS idle.
- **Zero ObjC changes required:** `handy-fork/src-tauri/objc/touchbar.m` stays untouched as the standalone fallback.

---

## Handy 2.0 Bidirectional Wire Protocol (NDJSON · v0.2.0)

Each message is a single UTF-8 JSON object terminated by `\n` over `/tmp/touchbar-os.sock` (mode `0600`).

### 1. Forward Stream (Handy → BarOS)

```json
{"type":"handy","state":"recording","style":"split","preset":"Clean","presets":["Raw","Clean","EN"],"started_at":1734179400.250,"levels":[0.120,0.450,0.780,0.640,0.510,0.420,0.360,0.290,0.240,0.190,0.150,0.120,0.090,0.070,0.050,0.030]}
{"type":"handy","state":"recording","partial":"Ship the new Metal shader"}
{"type":"handy","state":"transcribing"}
{"type":"handy","state":"processing"}
{"type":"handy","state":"hidden","post_preview":"Ship the new Metal shader."}
```

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `type` | `"handy"` | Yes | Auto-subscribes the client connection to reverse `"handy"` events |
| `state` | string or `0..3` | Optional | `"recording"` (`1`), `"transcribing"` (`2`), `"processing"` (`3`), `"hidden"` (`0`) |
| `levels` | `[f32; <=16]` | Optional | 16-bin FFT magnitudes in `0.0...1.0` (clamped and zero-padded by BarOS) |
| `style` | string | Optional | `"split"` (Dynamic Island), `"edge"` (Ambient Edge Wave), or `"full"` (Full Cinema Aurora) |
| `preset` | string | Optional | Active preset badge (e.g. `"Raw"`, `"Clean"`, `"EN"`) |
| `presets` | `[string]` | Optional | Available preset names cycled when tapping the Touch Bar preset control |
| `partial` | string | Optional | Live partial transcription text rendered while recording/transcribing |
| `started_at` | number | Optional | Unix epoch seconds for elapsed timer; auto-populated by BarOS on entering `recording` if omitted |
| `post_preview` | string | Optional | Final transcript snippet sent on transition to `"hidden"`, displaying the 5.5s post-dictation action strip (`Undo` / `Copy` / `Rewrite`) |

### 2. Reverse Event Stream (BarOS → Handy)

Any client that sends a `"type":"handy"` message is **auto-subscribed** to `"handy"` events. External observers (such as `barctl listen handy`) can also subscribe explicitly:

```json
{"type":"subscribe","events":["handy","all"]}
```

When you interact with Handy controls on the Touch Bar, `BarIPCServer.broadcastHandyAction(action:value:)` pushes an NDJSON event line non-blockingly to every subscribed connection:

```json
{"event":"handy_action","action":"stop"}
{"event":"handy_action","action":"cancel"}
{"event":"handy_action","action":"preset","value":"EN"}
{"event":"handy_action","action":"style","value":"edge"}
{"event":"handy_action","action":"undo"}
{"event":"handy_action","action":"copy"}
{"event":"handy_action","action":"rewrite"}
```

| `action` | `value` | Triggered By |
| --- | --- | --- |
| `"stop"` | *(omitted)* | Tapping Stop / Finish on the recording island |
| `"cancel"` | *(omitted)* | Tapping Cancel / Discard on the recording island |
| `"preset"` | Preset name (e.g. `"EN"`) | Tapping the preset pill to switch dictation/rewrite preset |
| `"style"` | `"split" \| "edge" \| "full"` | Cycling the Handy visual mode from the Touch Bar |
| `"undo"` | *(omitted)* | Tapping Undo on the post-dictation action strip |
| `"copy"` | *(omitted)* | Tapping Copy on the post-dictation action strip |
| `"rewrite"` | *(omitted)* | Tapping Rewrite on the post-dictation action strip |

---

## Drop-In Rust Bridge (`handy-fork/src-tauri/src/touchbar.rs`)

Replace `handy-fork/src-tauri/src/touchbar.rs` with the following **stdlib-only** implementation (zero new `Cargo.toml` dependencies). It streams Handy 2.0 state and 60 FPS FFT levels non-blockingly while a dedicated kernel-`poll` background reader thread dispatches reverse `handy_action` events at **0.0% idle CPU**:

```rust
//! macOS Touch Bar bidirectional audio-reactive OLED bridge (BarOS IPC v0.2.0).
//! Streams 16-bin FFT levels, presets, style, partial text, and post-dictation previews
//! to BarOS (`/tmp/touchbar-os.sock`), receives reverse `handy_action` events on a
//! zero-CPU-idle background reader thread, and falls back cleanly to Handy's standalone
//! ObjC modal Touch Bar whenever BarOS is unavailable.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i32)]
pub enum TouchBarState {
    Hidden = 0,
    Recording = 1,
    Transcribing = 2,
    Processing = 3,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HandyDisplayStyle {
    Split,
    Edge,
    Full,
}

impl HandyDisplayStyle {
    pub fn as_str(self) -> &'static str {
        match self {
            HandyDisplayStyle::Split => "split",
            HandyDisplayStyle::Edge => "edge",
            HandyDisplayStyle::Full => "full",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum HandyAction {
    Stop,
    Cancel,
    Preset(String),
    Style(String),
    Undo,
    Copy,
    Rewrite,
    Other { action: String, value: Option<String> },
}

#[cfg(target_os = "macos")]
mod macos {
    use super::{HandyAction, HandyDisplayStyle, TouchBarState};
    use std::fmt::Write as _;
    use std::io::{ErrorKind, Read as _, Write as _};
    use std::net::Shutdown;
    use std::os::fd::{AsRawFd as _, RawFd};
    use std::os::unix::net::UnixStream;
    use std::path::Path;
    use std::sync::{Arc, Mutex, OnceLock, RwLock};
    use std::thread;
    use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

    const DEFAULT_BAROS_SOCK: &str = "/tmp/touchbar-os.sock";
    const PROBE_BACKOFF: Duration = Duration::from_secs(2);
    const MAX_RX_LINE_BYTES: usize = 16_384;

    const POLLIN: i16 = 0x0001;
    const POLLERR: i16 = 0x0008;
    const POLLHUP: i16 = 0x0010;
    const POLLNVAL: i16 = 0x0020;

    #[repr(C)]
    struct PollFd {
        fd: RawFd,
        events: i16,
        revents: i16,
    }

    unsafe extern "C" {
        fn handy_touchbar_set_state(state: i32);
        fn handy_touchbar_update_levels(levels: *const f32, len: usize);
        fn poll(fds: *mut PollFd, nfds: u32, timeout: i32) -> i32;
    }

    type ActionCallback = Arc<dyn Fn(HandyAction) + Send + Sync + 'static>;

    fn action_callback() -> &'static RwLock<Option<ActionCallback>> {
        static CALLBACK: OnceLock<RwLock<Option<ActionCallback>>> = OnceLock::new();
        CALLBACK.get_or_init(|| RwLock::new(None))
    }

    pub fn set_action_handler(handler: ActionCallback) {
        if let Ok(mut guard) = action_callback().write() {
            *guard = Some(handler);
        }
    }

    fn dispatch_action(action: HandyAction) {
        let cb = action_callback().read().ok().and_then(|g| g.clone());
        if let Some(handler) = cb {
            handler(action);
        }
    }

    fn socket_path() -> String {
        std::env::var("BAROS_SOCK")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| DEFAULT_BAROS_SOCK.to_string())
    }

    fn append_json_escaped(buf: &mut String, input: &str) {
        for ch in input.chars() {
            match ch {
                '"' => buf.push_str("\\\""),
                '\\' => buf.push_str("\\\\"),
                '\n' => buf.push_str("\\n"),
                '\r' => buf.push_str("\\r"),
                '\t' => buf.push_str("\\t"),
                c if (c as u32) < 0x20 => {
                    let _ = write!(buf, "\\u{:04x}", c as u32);
                }
                c => buf.push(c),
            }
        }
    }

    /// Minimal zero-dependency extractor for top-level JSON string fields.
    fn extract_json_string(line: &str, key: &str) -> Option<String> {
        let needle = format!("\"{}\"", key);
        let start = line.find(&needle)? + needle.len();
        let rest = line[start..].trim_start();
        let rest = rest.strip_prefix(':')?.trim_start();
        let mut chars = rest.strip_prefix('"')?.chars();
        let mut out = String::new();
        while let Some(ch) = chars.next() {
            match ch {
                '"' => return Some(out),
                '\\' => {
                    let esc = chars.next()?;
                    match esc {
                        '"' => out.push('"'),
                        '\\' => out.push('\\'),
                        '/' => out.push('/'),
                        'n' => out.push('\n'),
                        'r' => out.push('\r'),
                        't' => out.push('\t'),
                        other => out.push(other),
                    }
                }
                c => out.push(c),
            }
        }
        None
    }

    fn parse_handy_action_line(line: &str) -> Option<HandyAction> {
        if extract_json_string(line, "event").as_deref() != Some("handy_action") {
            return None;
        }
        let action = extract_json_string(line, "action")?;
        let value = extract_json_string(line, "value");
        match action.as_str() {
            "stop" => Some(HandyAction::Stop),
            "cancel" => Some(HandyAction::Cancel),
            "preset" => Some(HandyAction::Preset(value.unwrap_or_default())),
            "style" => Some(HandyAction::Style(value.unwrap_or_default())),
            "undo" => Some(HandyAction::Undo),
            "copy" => Some(HandyAction::Copy),
            "rewrite" => Some(HandyAction::Rewrite),
            _ => Some(HandyAction::Other { action, value }),
        }
    }

    /// Background reader thread using kernel `poll()` on the non-blocking cloned UnixStream.
    /// Keeps `O_NONBLOCK` untouched so the audio-thread writer can NEVER block, while
    /// sleeping in the kernel at 0.0% CPU until BarOS pushes a `handy_action` line.
    fn spawn_action_reader(mut reader: UnixStream) {
        let _ = thread::Builder::new()
            .name("baros-ipc-rx".into())
            .spawn(move || {
                let fd = reader.as_raw_fd();
                let mut rx_buf: Vec<u8> = Vec::with_capacity(512);
                let mut chunk = [0u8; 512];

                loop {
                    let mut pfd = PollFd {
                        fd,
                        events: POLLIN,
                        revents: 0,
                    };
                    let ready = unsafe { poll(&mut pfd, 1, -1) };
                    if ready < 0 {
                        if std::io::Error::last_os_error().kind() == ErrorKind::Interrupted {
                            continue;
                        }
                        break;
                    }
                    if (pfd.revents & (POLLERR | POLLNVAL)) != 0 {
                        break;
                    }

                    let mut eof = false;
                    loop {
                        match reader.read(&mut chunk) {
                            Ok(0) => {
                                eof = true;
                                break;
                            }
                            Ok(n) => {
                                rx_buf.extend_from_slice(&chunk[..n]);
                                while let Some(nl) = rx_buf.iter().position(|&b| b == b'\n') {
                                    let line_bytes: Vec<u8> = rx_buf.drain(..=nl).collect();
                                    if let Ok(text) = std::str::from_utf8(&line_bytes) {
                                        let trimmed = text.trim();
                                        if let Some(action) = parse_handy_action_line(trimmed) {
                                            dispatch_action(action);
                                        }
                                    }
                                }
                                if rx_buf.len() > MAX_RX_LINE_BYTES {
                                    rx_buf.clear();
                                }
                            }
                            Err(e) if e.kind() == ErrorKind::WouldBlock => break,
                            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
                            Err(_) => {
                                eof = true;
                                break;
                            }
                        }
                    }

                    if eof || (pfd.revents & POLLHUP) != 0 {
                        break;
                    }
                }
            });
    }

    struct BarOsBridge {
        stream: Option<UnixStream>,
        last_probe: Option<Instant>,
        state: TouchBarState,
        style: Option<HandyDisplayStyle>,
        active_preset: Option<String>,
        available_presets: Vec<String>,
        fallback_active: bool,
        line_buf: String,
    }

    impl BarOsBridge {
        fn new() -> Self {
            Self {
                stream: None,
                last_probe: None,
                state: TouchBarState::Hidden,
                style: None,
                active_preset: None,
                available_presets: Vec::new(),
                fallback_active: false,
                line_buf: String::with_capacity(512),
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

        fn disconnect(&mut self) {
            if let Some(stream) = self.stream.take() {
                // Wake the background `poll()` reader immediately so the thread exits cleanly.
                let _ = stream.shutdown(Shutdown::Both);
            }
            self.last_probe = Some(Instant::now());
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

            let path = socket_path();
            if !Path::new(&path).exists() {
                return false;
            }

            match UnixStream::connect(&path) {
                Ok(mut stream) => {
                    let _ = stream.set_nonblocking(true);
                    // Subscribe immediately so reverse actions arrive even before first FFT frame.
                    let _ = stream.write_all(b"{\"type\":\"subscribe\",\"events\":[\"handy\"]}\n");
                    if let Ok(reader) = stream.try_clone() {
                        spawn_action_reader(reader);
                    }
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
                    self.disconnect();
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

    pub fn set_state_with_preview(state: TouchBarState, post_preview: Option<&str>) {
        let Ok(mut guard) = bridge().lock() else { return };
        let b = &mut *guard;
        b.state = state;

        if b.ensure_connected() {
            b.line_buf.clear();
            b.line_buf.push_str(r#"{"type":"handy","state":""#);
            b.line_buf.push_str(BarOsBridge::state_name(state));
            b.line_buf.push('"');

            if state == TouchBarState::Recording {
                if let Ok(dur) = SystemTime::now().duration_since(UNIX_EPOCH) {
                    let _ = write!(b.line_buf, ",\"started_at\":{:.3}", dur.as_secs_f64());
                }
            }
            if let Some(style) = b.style {
                b.line_buf.push_str(r#","style":""#);
                b.line_buf.push_str(style.as_str());
                b.line_buf.push('"');
            }
            if let Some(ref preset) = b.active_preset {
                b.line_buf.push_str(r#","preset":""#);
                append_json_escaped(&mut b.line_buf, preset);
                b.line_buf.push('"');
            }
            if !b.available_presets.is_empty() {
                b.line_buf.push_str(r#","presets":["#);
                for (i, item) in b.available_presets.iter().enumerate() {
                    if i > 0 {
                        b.line_buf.push(',');
                    }
                    b.line_buf.push('"');
                    append_json_escaped(&mut b.line_buf, item);
                    b.line_buf.push('"');
                }
                b.line_buf.push(']');
            }
            if state == TouchBarState::Hidden {
                if let Some(preview) = post_preview.map(str::trim).filter(|s| !s.is_empty()) {
                    b.line_buf.push_str(r#","post_preview":""#);
                    append_json_escaped(&mut b.line_buf, preview);
                    b.line_buf.push('"');
                }
            }
            b.line_buf.push_str("}\n");

            if b.write_line_buf() {
                b.dismiss_fallback_if_needed();
                return;
            }
        }

        // BarOS unavailable: fall back to Handy's standalone ObjC Touch Bar.
        b.fallback_active = state != TouchBarState::Hidden;
        unsafe {
            handy_touchbar_set_state(state as i32);
        }
    }

    pub fn set_state(state: TouchBarState) {
        set_state_with_preview(state, None);
    }

    pub fn set_style(style: HandyDisplayStyle) {
        let Ok(mut guard) = bridge().lock() else { return };
        guard.style = Some(style);
        if guard.ensure_connected() {
            guard.line_buf.clear();
            let _ = writeln!(
                guard.line_buf,
                r#"{{"type":"handy","style":"{}"}}"#,
                style.as_str()
            );
            let _ = guard.write_line_buf();
        }
    }

    pub fn set_presets(active: &str, available: &[&str]) {
        let Ok(mut guard) = bridge().lock() else { return };
        guard.active_preset = Some(active.to_string());
        guard.available_presets = available.iter().map(|s| (*s).to_string()).collect();

        if guard.ensure_connected() {
            guard.line_buf.clear();
            guard.line_buf.push_str(r#"{"type":"handy","preset":""#);
            append_json_escaped(&mut guard.line_buf, active);
            guard.line_buf.push_str(r#"","presets":["#);
            for (i, item) in available.iter().enumerate() {
                if i > 0 {
                    guard.line_buf.push(',');
                }
                guard.line_buf.push('"');
                append_json_escaped(&mut guard.line_buf, item);
                guard.line_buf.push('"');
            }
            guard.line_buf.push_str("]}\n");
            let _ = guard.write_line_buf();
        }
    }

    pub fn set_partial_text(partial: &str) {
        let Ok(mut guard) = bridge().lock() else { return };
        if guard.state == TouchBarState::Hidden || !guard.ensure_connected() {
            return;
        }
        guard.line_buf.clear();
        guard.line_buf.push_str(r#"{"type":"handy","partial":""#);
        append_json_escaped(&mut guard.line_buf, partial);
        guard.line_buf.push_str("\"}\n");
        let _ = guard.write_line_buf();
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

pub fn set_action_handler<F>(handler: F)
where
    F: Fn(HandyAction) + Send + Sync + 'static,
{
    #[cfg(target_os = "macos")]
    macos::set_action_handler(std::sync::Arc::new(handler));
    #[cfg(not(target_os = "macos"))]
    {
        let _ = handler;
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

pub fn set_state_with_preview(state: TouchBarState, post_preview: Option<&str>) {
    #[cfg(target_os = "macos")]
    macos::set_state_with_preview(state, post_preview);
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (state, post_preview);
    }
}

pub fn set_style(style: HandyDisplayStyle) {
    #[cfg(target_os = "macos")]
    macos::set_style(style);
    #[cfg(not(target_os = "macos"))]
    {
        let _ = style;
    }
}

pub fn set_presets(active: &str, available: &[&str]) {
    #[cfg(target_os = "macos")]
    macos::set_presets(active, available);
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (active, available);
    }
}

pub fn set_partial_text(partial: &str) {
    #[cfg(target_os = "macos")]
    macos::set_partial_text(partial);
    #[cfg(not(target_os = "macos"))]
    {
        let _ = partial;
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

### Wiring Reverse Actions in Handy

Register your callback once during Handy app startup:

```rust
touchbar::set_action_handler(|action| match action {
    touchbar::HandyAction::Stop => recording_manager.stop_and_transcribe(),
    touchbar::HandyAction::Cancel => recording_manager.cancel(),
    touchbar::HandyAction::Preset(name) => settings.set_active_preset(&name),
    touchbar::HandyAction::Style(style) => log::info!("BarOS switched Handy style -> {style}"),
    touchbar::HandyAction::Undo => paste_manager.undo_last_paste(),
    touchbar::HandyAction::Copy => paste_manager.copy_last_transcript(),
    touchbar::HandyAction::Rewrite => post_processor.rewrite_last_transcript(),
    touchbar::HandyAction::Other { .. } => {}
});
```

> **Note on ObjC (`src-tauri/objc/touchbar.m`):** No modifications to `touchbar.m` are required because all routing happens in `touchbar.rs` before the C ABI boundary. Rust's Unix runtime ignores `SIGPIPE` by default, so a BarOS restart mid-recording safely produces `ErrorKind::BrokenPipe`, closes the socket, exits the reader thread, and falls back to `touchbar.m`.

---

## Verification

1. Confirm BarOS daemon is listening on protocol v0.2.0:
   ```bash
   barctl ping
   # {"ok":true,"version":"0.2.0","layer":"base","animating":false}
   barctl doctor
   ```
2. Test all three Handy 2.0 display styles and the full FFT + post-action demo:
   ```bash
   barctl handy style split   # Dynamic Island Split
   barctl handy demo 5
   barctl handy style edge    # Ambient Edge Wave
   barctl handy demo 5
   barctl handy style full    # Full Cinema Aurora
   barctl handy post "Dictation transcript ready"
   ```
3. Verify reverse Touch Bar action streaming in real time:
   ```bash
   barctl listen handy
   # Tap Stop / Cancel / Preset / Undo / Copy on the Touch Bar:
   # {"event":"handy_action","action":"stop"}
   # {"event":"handy_action","action":"preset","value":"EN"}
   ```
4. Rebuild Handy on your MacBook and trigger a voice recording:
   - With **BarOS running**: BarOS renders the live 16-bin Metal aurora in your selected style (`split` / `edge` / `full`), displays preset & elapsed time, streams reverse Touch Bar taps back to Handy, and shows the 5.5s post-dictation action strip on completion.
   - With **BarOS quit**: Handy detects the missing socket and immediately falls back to its native ObjC modal Touch Bar (`touchbar.m`).
