# BarOS Agent Radar — V3 Code, Claude Code & Codex Integration

Surface live AI agent status directly on your MacBook Pro Touch Bar with **zero idle CPU** and semantic OLED state pulses:

| Agent State | Touch Bar Accent | Meaning |
| --- | --- | --- |
| `thinking` / `coding` | `#38BDF8` Cyan | Agent is planning, reading, editing, or running tools |
| `waiting` | `#F59E0B` Amber pulse | Needs human approval or input — tap the Touch Bar pill to focus the app |
| `done` | `#22C55E` Emerald pulse | Turn or task finished |
| `error` | `#EF4444` Crimson pulse | Tool failure or build error |
| `clear` / `idle` | *(hidden)* | Clears the Agent Radar pill |

---

## Prerequisites

1. **BarOS.app** running on your MacBook Pro (`barctl ping` returns `{"ok":true,"version":"0.2.0",...}`).
2. Make the hook script executable:
   ```bash
   chmod +x /path/to/barOS/integrations/v3code/baros-v3-hook.sh
   chmod +x /path/to/barOS/integrations/shell/baros-run.sh
   ```

---

## 1. V3 Code / T3 Code Setup

### Local macOS Workspace

`baros-v3-hook.sh` auto-detects `barctl` in `PATH`, `~/.local/bin/barctl`, `/opt/homebrew/bin/barctl`, `/usr/local/bin/barctl`, or `/Applications/BarOS.app/Contents/MacOS/barctl`.

Send agent updates directly from V3 Code tasks, scripts, or lifecycle hooks:

```bash
# Mark agent active with optional project name, agent count, and progress
./baros-v3-hook.sh coding v3code "Updating Metal shaders" --name barOS --progress 0.5

# Request human review/approval (triggers amber edge pulse on Touch Bar)
./baros-v3-hook.sh waiting v3code "Approve deployment" --name barOS

# Completion & cleanup
./baros-v3-hook.sh done v3code "All checks green" --name barOS
./baros-v3-hook.sh clear
```

### Remote SSH Workspace (Linux Dev Server → MacBook Pro)

If V3 Code / T3 Code runs on a remote Linux host (e.g. over Tailscale or LAN), export `BAROS_SSH_HOST` pointing at your MacBook's SSH alias (`~/.ssh/config` with key-based auth):

```bash
export BAROS_SSH_HOST="macbook-pro"
```

- `baros-v3-hook.sh` automatically forwards updates via `ssh -T -o BatchMode=yes` with OpenSSH `ControlMaster` multiplexing (~10 ms latency after the first call; set `BAROS_SSH_CONTROL=0` to disable).
- You can also pass `--ssh macbook-pro` directly to either `barctl` or `baros-v3-hook.sh`.
- **Alternative (SSH Unix socket forwarding):** If you prefer zero SSH subprocesses per hook, forward the socket from your MacBook into the remote host:
  ```bash
  ssh -R /tmp/touchbar-os.sock:/tmp/touchbar-os.sock dev-server
  ```
  `baros-v3-hook.sh` and `baros-run.sh` automatically fall back to writing NDJSON directly to `/tmp/touchbar-os.sock` (or `$BAROS_SOCK`) when no local `barctl` binary is present.

---

## 2. Claude Code (`~/.claude/settings.json` Hooks)

`baros-v3-hook.sh` natively parses Claude Code's JSON stdin hook payloads (`hook_event_name`, `tool_name`, `notification_type`, `cwd`) and never writes to stdout or fails your session if BarOS is unreachable.

Add the following to `~/.claude/settings.json` (replace `/path/to/barOS` with your checkout path; prefix with `BAROS_SSH_HOST=macbook-pro` on remote Linux machines):

```json
{
  "hooks": {
    "UserPromptSubmit": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "BAROS_HOOK_ASYNC=1 /path/to/barOS/integrations/v3code/baros-v3-hook.sh --source claude"
          }
        ]
      }
    ],
    "PreToolUse": [
      {
        "matcher": "*",
        "hooks": [
          {
            "type": "command",
            "command": "BAROS_HOOK_ASYNC=1 /path/to/barOS/integrations/v3code/baros-v3-hook.sh --source claude"
          }
        ]
      }
    ],
    "PostToolUseFailure": [
      {
        "matcher": "*",
        "hooks": [
          {
            "type": "command",
            "command": "BAROS_HOOK_ASYNC=1 /path/to/barOS/integrations/v3code/baros-v3-hook.sh --source claude"
          }
        ]
      }
    ],
    "PermissionRequest": [
      {
        "matcher": "*",
        "hooks": [
          {
            "type": "command",
            "command": "BAROS_HOOK_ASYNC=1 BAROS_HOOK_TOAST=1 /path/to/barOS/integrations/v3code/baros-v3-hook.sh --source claude"
          }
        ]
      }
    ],
    "Notification": [
      {
        "matcher": "*",
        "hooks": [
          {
            "type": "command",
            "command": "BAROS_HOOK_ASYNC=1 /path/to/barOS/integrations/v3code/baros-v3-hook.sh --source claude"
          }
        ]
      }
    ],
    "Stop": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "BAROS_HOOK_ASYNC=1 /path/to/barOS/integrations/v3code/baros-v3-hook.sh --source claude"
          }
        ]
      }
    ],
    "SessionEnd": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "BAROS_HOOK_ASYNC=1 /path/to/barOS/integrations/v3code/baros-v3-hook.sh --source claude"
          }
        ]
      }
    ]
  }
}
```

### Hook Environment Options

| Variable | Default | Purpose |
| --- | --- | --- |
| `BAROS_SSH_HOST` | *(unset)* | Forward updates over SSH to your MacBook |
| `BAROS_SOCK` | `/tmp/touchbar-os.sock` | Custom Unix socket path |
| `BAROS_AGENT_NAME` | `basename "$PWD"` | Override project label shown on Touch Bar |
| `BAROS_HOOK_ASYNC` | `0` | Set to `1` to return immediately without waiting for transport |
| `BAROS_HOOK_TOAST` | `0` | Set to `1` to also flash a short toast on `waiting`, `done`, or `error` |
| `BAROS_HOOK_STRICT` | `0` | Set to `1` to return non-zero on transport errors |

---

## 3. Codex CLI Setup

Codex CLI supports a `notify` hook in `~/.codex/config.toml` that passes a JSON event object as the final CLI argument (`{"type":"agent-turn-complete","cwd":"..."}`). `baros-v3-hook.sh` automatically detects JSON CLI arguments:

```toml
# ~/.codex/config.toml
notify = ["/path/to/barOS/integrations/v3code/baros-v3-hook.sh", "--source", "codex", "--toast"]
```

For remote Linux machines running Codex, set `BAROS_SSH_HOST=macbook-pro` in your shell profile (or add `"--ssh", "macbook-pro"` directly inside the `notify` array):

```toml
notify = ["/path/to/barOS/integrations/v3code/baros-v3-hook.sh", "--ssh", "macbook-pro", "--source", "codex", "--toast"]
```

You can also wrap long builds or test commands run by Codex/shell with `baros-run.sh` for a live progress bar + completion toast:

```bash
/path/to/barOS/integrations/shell/baros-run.sh --label "Cargo Test" cargo test
```

---

## Quick Verification

```bash
# Local MacBook
barctl doctor
./baros-v3-hook.sh thinking v3code "Testing Touch Bar radar" --name barOS
./baros-v3-hook.sh waiting v3code "Approve action" --name barOS
./baros-v3-hook.sh done v3code "Verified" --name barOS
./baros-v3-hook.sh clear

# From remote Linux dev server
BAROS_SSH_HOST=macbook-pro ./baros-v3-hook.sh coding v3code "Remote SSH works!" --name barOS
```
