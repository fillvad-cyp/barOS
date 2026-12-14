#!/usr/bin/env bash
# BarOS Agent Radar Hook for V3 Code, T3 Code, Claude Code, and Codex.
#
# Supports BOTH:
#   1. JSON payloads on stdin (Claude Code hooks) or as a JSON argument (Codex `notify`)
#   2. Direct CLI arguments:
#        baros-v3-hook.sh <thinking|coding|waiting|done|error|clear> [source] [detail]
#                         [--name <project>] [--count <N>] [--progress <0..1>]
#                         [--color <#hex>] [--ssh <host>] [--socket <path>]
#
# Transport auto-detection:
#   - If `--ssh <host>` or `BAROS_SSH_HOST` is set: forwards over SSH (with ControlMaster)
#     to `barctl` on your MacBook.
#   - Otherwise: invokes local `barctl`, falling back to direct Unix socket write
#     (`$BAROS_SOCK` or `/tmp/touchbar-os.sock`) if a forwarded socket is present.
#
# Environment variables:
#   BAROS_SSH_HOST     Remote MacBook SSH host (e.g. `macbook-pro`)
#   BAROS_SSH_CONTROL  Set to `0` to disable SSH ControlMaster multiplexing (default: `1`)
#   BAROS_SOCK         Override BarOS Unix socket path (default: `/tmp/touchbar-os.sock`)
#   BAROS_AGENT_SOURCE Default agent source override (e.g. `v3code`, `claude`, `codex`)
#   BAROS_AGENT_NAME   Default project/session name override
#   BAROS_HOOK_ASYNC   Set to `1` to send asynchronously without blocking the caller
#   BAROS_HOOK_TOAST   Set to `1` to also flash a short toast on `waiting` / `done` / `error`
#   BAROS_HOOK_STRICT  Set to `1` to propagate transport errors instead of exiting 0

set -u

SSH_HOST="${BAROS_SSH_HOST:-}"
SOCKET_PATH="${BAROS_SOCK:-/tmp/touchbar-os.sock}"
EXPLICIT_SOCKET=""
CLI_STATE=""
CLI_SOURCE=""
CLI_NAME=""
CLI_DETAIL=""
CLI_COUNT=""
CLI_PROGRESS=""
CLI_COLOR=""
FLASH_TOAST="${BAROS_HOOK_TOAST:-0}"
JSON_PAYLOAD=""

print_help() {
  cat <<'EOF'
Usage:
  baros-v3-hook.sh <thinking|coding|waiting|done|error|clear> [source] [detail] [options]
  echo '<claude-hook-json>' | baros-v3-hook.sh [options]

Options:
  --source <name>      Agent source (v3code, t3code, claude, codex)
  --name <label>       Project or session name shown on Touch Bar
  --detail <text>      Short activity detail
  --count <N>          Active agent count (integer >= 1)
  --progress <0..1>    Optional progress ratio
  --color <#hex>       Override semantic accent color
  --ssh <host>         Forward to remote MacBook over SSH (overrides BAROS_SSH_HOST)
  --socket <path>      Override BarOS Unix socket path
  --toast              Also flash a subtle Touch Bar toast on waiting/done/error
  -h, --help           Show this help
EOF
}

POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      print_help
      exit 0
      ;;
    --ssh)
      SSH_HOST="${2:-}"
      shift 2
      ;;
    --socket|-s)
      SOCKET_PATH="${2:-/tmp/touchbar-os.sock}"
      EXPLICIT_SOCKET="$SOCKET_PATH"
      shift 2
      ;;
    --source)
      CLI_SOURCE="${2:-}"
      shift 2
      ;;
    --name|-n)
      CLI_NAME="${2:-}"
      shift 2
      ;;
    --detail|-d)
      CLI_DETAIL="${2:-}"
      shift 2
      ;;
    --count|-c)
      CLI_COUNT="${2:-}"
      shift 2
      ;;
    --progress|-p)
      CLI_PROGRESS="${2:-}"
      shift 2
      ;;
    --color)
      CLI_COLOR="${2:-}"
      shift 2
      ;;
    --toast)
      FLASH_TOAST="1"
      shift
      ;;
    \{*)
      # Support Codex CLI `notify` hook which passes a JSON object as a CLI argument.
      JSON_PAYLOAD="$1"
      shift
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done

if [[ ${#POSITIONAL[@]} -ge 1 ]]; then
  CLI_STATE="${POSITIONAL[0]}"
fi
if [[ ${#POSITIONAL[@]} -ge 2 && -z "$CLI_SOURCE" ]]; then
  CLI_SOURCE="${POSITIONAL[1]}"
fi
if [[ ${#POSITIONAL[@]} -ge 3 && -z "$CLI_DETAIL" ]]; then
  CLI_DETAIL="${POSITIONAL[*]:2}"
fi

# Read stdin JSON only when stdin is piped/redirected (never block interactive TTYs).
if [[ -z "$JSON_PAYLOAD" && ! -t 0 ]]; then
  JSON_PAYLOAD="$(cat 2>/dev/null || true)"
fi

STATE="$CLI_STATE"
SOURCE="${CLI_SOURCE:-${BAROS_AGENT_SOURCE:-}}"
NAME="${CLI_NAME:-${BAROS_AGENT_NAME:-}}"
DETAIL="$CLI_DETAIL"
COUNT="$CLI_COUNT"
PROGRESS="$CLI_PROGRESS"
COLOR="$CLI_COLOR"

# Parse JSON payload (Claude Code / V3 Code / T3 Code / Codex) if present.
if [[ -n "$JSON_PAYLOAD" ]]; then
  if command -v python3 >/dev/null 2>&1; then
    PARSED_FIELDS=()
    while IFS= read -r -d '' field; do
      PARSED_FIELDS+=("$field")
    done < <(
      JSON_INPUT="$JSON_PAYLOAD" python3 - <<'PY' 2>/dev/null
import json, os, sys

raw = os.environ.get("JSON_INPUT", "").strip()
if not raw:
    sys.exit(0)
try:
    data = json.loads(raw)
except Exception:
    sys.exit(0)
if not isinstance(data, dict):
    sys.exit(0)

def s(val):
    return str(val).strip() if isinstance(val, (str, int, float)) and not isinstance(val, bool) else ""

def trunc(text, limit=42):
    text = " ".join(text.split())
    return (text[: limit - 1] + "…") if len(text) > limit else text

state = s(data.get("state")).lower()
source = s(data.get("source"))
name = s(data.get("name"))
detail = s(data.get("detail"))
count = s(data.get("count") or data.get("activeCount"))
progress = s(data.get("progress"))
color = s(data.get("color") or data.get("accentHex"))

cwd = s(data.get("cwd"))
if not name and cwd:
    base = os.path.basename(cwd.rstrip("/"))
    if base:
        name = base

hook_event = s(data.get("hook_event_name"))
tool_name = s(data.get("tool_name") or data.get("tool"))
msg = s(data.get("message"))
notif_type = s(data.get("notification_type")).lower()
ev_type = s(data.get("type") or data.get("event")).lower()

def tool_detail(tool):
    t = tool.lower()
    if t in ("bash", "shell", "run_command", "exec"):
        return "Running command"
    if t in ("edit", "multiedit", "write", "write_file", "edit_file", "notebookedit", "apply_patch"):
        return "Editing files"
    if t in ("read", "read_file", "grep", "glob", "ls", "find"):
        return "Reading code"
    if t in ("websearch", "webfetch", "search_web"):
        return "Searching web"
    if t in ("agent", "task", "subagent", "delegate_task"):
        return "Running subagent"
    return f"Using {tool}" if tool else "Working"

if hook_event:
    if not source:
        source = "claude"
    if not state:
        he = hook_event.lower()
        if he == "userpromptsubmit":
            state, detail = "thinking", detail or "Thinking"
        elif he == "pretooluse":
            state, detail = "coding", detail or tool_detail(tool_name)
        elif he == "posttooluse":
            state, detail = "thinking", detail or "Reviewing output"
        elif he == "posttoolusefailure":
            state, detail = "error", detail or (f"Failed: {tool_name}" if tool_name else "Tool failed")
        elif he == "permissionrequest":
            state, detail = "waiting", detail or (f"Approve: {tool_name}" if tool_name else "Needs approval")
        elif he == "notification":
            state = "waiting"
            if not detail:
                if notif_type in ("permission_prompt", "elicitation_dialog"):
                    detail = trunc(msg) if msg else "Needs approval"
                elif notif_type == "idle_prompt":
                    detail = "Waiting for input"
                else:
                    detail = trunc(msg) if msg else "Needs attention"
        elif he in ("stop", "subagentstop"):
            state, detail = "done", detail or "Ready"
        elif he in ("sessionend", "sessionstart"):
            state, detail = "clear", ""
elif ev_type:
    if not source and ev_type == "agent-turn-complete":
        source = "codex"
    if not state:
        if ev_type in ("agent-turn-complete", "turn.completed", "task.completed", "completed", "done"):
            state, detail = "done", detail or "Turn complete"
        elif ev_type in ("turn.started", "thinking", "planning"):
            state, detail = "thinking", detail or "Thinking"
        elif ev_type in ("tool.started", "coding", "editing", "working"):
            state, detail = "coding", detail or tool_detail(tool_name)
        elif ev_type in ("approval.requested", "permission.requested", "waiting"):
            state, detail = "waiting", detail or (trunc(msg) if msg else "Needs approval")
        elif ev_type in ("error", "turn.failed", "task.failed", "failed"):
            state, detail = "error", detail or (trunc(msg) if msg else "Failed")
        elif ev_type in ("session.ended", "idle", "clear"):
            state, detail = "clear", ""

detail = trunc(detail) if detail else ""
for item in (state, source, name, detail, count, progress, color):
    sys.stdout.write(item + "\0")
PY
    )
    if [[ ${#PARSED_FIELDS[@]} -eq 7 ]]; then
      [[ -z "$STATE" ]] && STATE="${PARSED_FIELDS[0]}"
      [[ -z "$SOURCE" ]] && SOURCE="${PARSED_FIELDS[1]}"
      [[ -z "$NAME" ]] && NAME="${PARSED_FIELDS[2]}"
      [[ -z "$DETAIL" ]] && DETAIL="${PARSED_FIELDS[3]}"
      [[ -z "$COUNT" ]] && COUNT="${PARSED_FIELDS[4]}"
      [[ -z "$PROGRESS" ]] && PROGRESS="${PARSED_FIELDS[5]}"
      [[ -z "$COLOR" ]] && COLOR="${PARSED_FIELDS[6]}"
    fi
  elif command -v jq >/dev/null 2>&1; then
    [[ -z "$STATE" ]] && STATE="$(printf '%s' "$JSON_PAYLOAD" | jq -r '.state // empty' 2>/dev/null || true)"
    [[ -z "$SOURCE" ]] && SOURCE="$(printf '%s' "$JSON_PAYLOAD" | jq -r '.source // empty' 2>/dev/null || true)"
    [[ -z "$NAME" ]] && NAME="$(printf '%s' "$JSON_PAYLOAD" | jq -r '.name // empty' 2>/dev/null || true)"
    [[ -z "$DETAIL" ]] && DETAIL="$(printf '%s' "$JSON_PAYLOAD" | jq -r '.detail // .message // empty' 2>/dev/null || true)"
    if [[ -z "$STATE" ]]; then
      HOOK_EV="$(printf '%s' "$JSON_PAYLOAD" | jq -r '.hook_event_name // .type // .event // empty' 2>/dev/null || true)"
      case "$HOOK_EV" in
        UserPromptSubmit|turn.started) STATE="thinking" ;;
        PreToolUse|tool.started) STATE="coding" ;;
        PostToolUse) STATE="thinking" ;;
        PostToolUseFailure|turn.failed|error) STATE="error" ;;
        Notification|PermissionRequest|approval.requested) STATE="waiting" ;;
        Stop|SubagentStop|agent-turn-complete|turn.completed) STATE="done" ;;
        SessionEnd|SessionStart|session.ended) STATE="clear" ;;
      esac
    fi
  fi
fi

# Normalize state and defaults.
STATE="$(printf '%s' "$STATE" | tr '[:upper:]' '[:lower:]')"
case "$STATE" in
  thinking|coding|waiting|done|error|idle|clear) ;;
  "")
    # Unrecognized/ignored hook event: exit cleanly without disrupting the caller.
    exit 0
    ;;
  *)
    exit 0
    ;;
esac

if [[ -z "$SOURCE" ]]; then
  SOURCE="v3code"
fi
if [[ -z "$NAME" ]]; then
  NAME="$(basename "$PWD")"
fi

shell_quote() {
  local s="$1"
  printf "'%s'" "${s//\'/\'\\\'\'}"
}

find_local_barctl() {
  if command -v barctl >/dev/null 2>&1; then
    command -v barctl
    return 0
  fi
  local candidate
  for candidate in \
    "$HOME/.local/bin/barctl" \
    "/opt/homebrew/bin/barctl" \
    "/usr/local/bin/barctl" \
    "/Applications/BarOS.app/Contents/MacOS/barctl"
  do
    if [[ -x "$candidate" ]]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

build_barctl_args() {
  BARCTL_ARGS=()
  if [[ -n "$EXPLICIT_SOCKET" ]]; then
    BARCTL_ARGS+=(--socket "$EXPLICIT_SOCKET")
  fi
  BARCTL_ARGS+=(agent "$STATE")
  if [[ "$STATE" != "clear" && "$STATE" != "idle" ]]; then
    BARCTL_ARGS+=("$SOURCE")
    if [[ -n "$DETAIL" ]]; then
      BARCTL_ARGS+=("$DETAIL")
    fi
    if [[ -n "$NAME" ]]; then
      BARCTL_ARGS+=(--name "$NAME")
    fi
    if [[ -n "$COUNT" ]]; then
      BARCTL_ARGS+=(--count "$COUNT")
    fi
    if [[ -n "$PROGRESS" ]]; then
      BARCTL_ARGS+=(--progress "$PROGRESS")
    fi
    if [[ -n "$COLOR" ]]; then
      BARCTL_ARGS+=(--color "$COLOR")
    fi
  fi
}

send_via_ssh() {
  local remote_parts=()
  local arg
  for arg in "${BARCTL_ARGS[@]}"; do
    remote_parts+=("$(shell_quote "$arg")")
  done
  local remote_cmd="BAROS_SSH_HOST= PATH=\"\$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/Applications/BarOS.app/Contents/MacOS:\$PATH\" barctl ${remote_parts[*]}"

  if [[ "$FLASH_TOAST" == "1" && ( "$STATE" == "waiting" || "$STATE" == "done" || "$STATE" == "error" ) ]]; then
    local toast_color="#22C55E"
    [[ "$STATE" == "waiting" ]] && toast_color="#F59E0B"
    [[ "$STATE" == "error" ]] && toast_color="#EF4444"
    local toast_text="${NAME}: ${DETAIL:-$STATE}"
    remote_cmd="${remote_cmd}; BAROS_SSH_HOST= PATH=\"\$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/Applications/BarOS.app/Contents/MacOS:\$PATH\" barctl toast $(shell_quote "$toast_text") $(shell_quote "$toast_color") 1.8"
  fi

  local ssh_opts=(-T -o BatchMode=yes -o ConnectTimeout=2)
  if [[ "${BAROS_SSH_CONTROL:-1}" != "0" ]]; then
    ssh_opts+=(-o ControlMaster=auto -o "ControlPath=${TMPDIR:-/tmp}/baros-ssh-%C" -o ControlPersist=60)
  fi
  ssh "${ssh_opts[@]}" -- "$SSH_HOST" "$remote_cmd" >/dev/null 2>&1
}

send_via_local_socket() {
  [[ -S "$SOCKET_PATH" ]] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  BAROS_HOOK_SOCK="$SOCKET_PATH" \
  BAROS_HOOK_STATE="$STATE" \
  BAROS_HOOK_SOURCE="$SOURCE" \
  BAROS_HOOK_NAME="$NAME" \
  BAROS_HOOK_DETAIL="$DETAIL" \
  BAROS_HOOK_COUNT="$COUNT" \
  BAROS_HOOK_PROGRESS="$PROGRESS" \
  BAROS_HOOK_COLOR="$COLOR" \
  BAROS_HOOK_FLASH_TOAST="$FLASH_TOAST" \
  python3 - <<'PY' >/dev/null 2>&1
import json, os, socket

sock_path = os.environ["BAROS_HOOK_SOCK"]
state = os.environ["BAROS_HOOK_STATE"]
payload = {"type": "agent", "state": "idle" if state in ("clear", "idle") else state}
if state not in ("clear", "idle"):
    if os.environ.get("BAROS_HOOK_SOURCE"):
        payload["source"] = os.environ["BAROS_HOOK_SOURCE"]
    if os.environ.get("BAROS_HOOK_NAME"):
        payload["name"] = os.environ["BAROS_HOOK_NAME"]
    if os.environ.get("BAROS_HOOK_DETAIL"):
        payload["detail"] = os.environ["BAROS_HOOK_DETAIL"]
    if os.environ.get("BAROS_HOOK_COUNT"):
        try:
            payload["count"] = max(1, int(os.environ["BAROS_HOOK_COUNT"]))
        except ValueError:
            pass
    if os.environ.get("BAROS_HOOK_PROGRESS"):
        try:
            payload["progress"] = max(0.0, min(1.0, float(os.environ["BAROS_HOOK_PROGRESS"])))
        except ValueError:
            pass
    if os.environ.get("BAROS_HOOK_COLOR"):
        payload["color"] = os.environ["BAROS_HOOK_COLOR"]

lines = [json.dumps(payload)]
if os.environ.get("BAROS_HOOK_FLASH_TOAST") == "1" and state in ("waiting", "done", "error"):
    colors = {"waiting": "#F59E0B", "done": "#22C55E", "error": "#EF4444"}
    name = os.environ.get("BAROS_HOOK_NAME") or "Agent"
    detail = os.environ.get("BAROS_HOOK_DETAIL") or state
    lines.append(json.dumps({"type": "toast", "text": f"{name}: {detail}", "color": colors[state], "duration": 1.8}))

s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(1.5)
try:
    s.connect(sock_path)
    s.sendall(("\n".join(lines) + "\n").encode("utf-8"))
finally:
    s.close()
PY
}

dispatch_update() {
  build_barctl_args

  if [[ -n "$SSH_HOST" ]]; then
    send_via_ssh
    return $?
  fi

  local barctl_bin=""
  if barctl_bin="$(find_local_barctl)"; then
    BAROS_SSH_HOST="" "$barctl_bin" "${BARCTL_ARGS[@]}" >/dev/null 2>&1
    local rc=$?
    if [[ $rc -eq 0 && "$FLASH_TOAST" == "1" && ( "$STATE" == "waiting" || "$STATE" == "done" || "$STATE" == "error" ) ]]; then
      local toast_color="#22C55E"
      [[ "$STATE" == "waiting" ]] && toast_color="#F59E0B"
      [[ "$STATE" == "error" ]] && toast_color="#EF4444"
      local toast_text="${NAME}: ${DETAIL:-$STATE}"
      if [[ -n "$EXPLICIT_SOCKET" ]]; then
        BAROS_SSH_HOST="" "$barctl_bin" --socket "$EXPLICIT_SOCKET" toast "$toast_text" "$toast_color" 1.8 >/dev/null 2>&1 || true
      else
        BAROS_SSH_HOST="" "$barctl_bin" toast "$toast_text" "$toast_color" 1.8 >/dev/null 2>&1 || true
      fi
    fi
    return $rc
  fi

  send_via_local_socket
}

if [[ "${BAROS_HOOK_ASYNC:-0}" == "1" ]]; then
  (dispatch_update) </dev/null >/dev/null 2>&1 &
  exit 0
fi

if dispatch_update; then
  exit 0
fi

if [[ "${BAROS_HOOK_STRICT:-0}" == "1" ]]; then
  exit 1
fi
exit 0
