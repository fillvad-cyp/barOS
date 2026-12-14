#!/usr/bin/env bash
# BarOS Shell Runner — wraps any long-running shell or build command with live
# Touch Bar progress updates and a completion/failure OLED toast.
#
# Usage:
#   baros-run.sh [--label "<label>"] [--source "<source>"] [--color "<#hex>"]
#                [--ssh <host>] [--socket <path>] [--] <command> [args...]
#
# Examples:
#   baros-run.sh cargo build --release
#   baros-run.sh --label "iOS Tests" xcodebuild test
#   BAROS_SSH_HOST=macbook-pro baros-run.sh npm run build
#
# Shell alias tip:
#   alias br='/path/to/barOS/integrations/shell/baros-run.sh'

set -u

LABEL=""
SOURCE="shell"
ACCENT_COLOR="#38BDF8"
SSH_HOST="${BAROS_SSH_HOST:-}"
SOCKET_PATH="${BAROS_SOCK:-/tmp/touchbar-os.sock}"
EXPLICIT_SOCKET=""
TICK_SECONDS="${BAROS_RUN_TICK:-1.2}"

print_help() {
  cat <<'EOF'
Usage:
  baros-run.sh [options] [--] <command> [args...]

Options:
  -l, --label <text>   Custom Touch Bar progress label (default: derived from command)
  --source <name>      Progress source identifier (default: shell)
  --color <#hex>       Accent color while running (default: #38BDF8)
  --ssh <host>         Forward Touch Bar updates to MacBook over SSH (or BAROS_SSH_HOST)
  -s, --socket <path>  Override BarOS Unix socket path (or BAROS_SOCK)
  -h, --help           Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      print_help
      exit 0
      ;;
    -l|--label)
      LABEL="${2:-}"
      shift 2
      ;;
    --source)
      SOURCE="${2:-shell}"
      shift 2
      ;;
    --color)
      ACCENT_COLOR="${2:-#38BDF8}"
      shift 2
      ;;
    --ssh)
      SSH_HOST="${2:-}"
      shift 2
      ;;
    -s|--socket)
      SOCKET_PATH="${2:-/tmp/touchbar-os.sock}"
      EXPLICIT_SOCKET="$SOCKET_PATH"
      shift 2
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "baros-run: unknown option '$1' (use '--' before command flags)" >&2
      exit 2
      ;;
    *)
      break
      ;;
  esac
done

if [[ $# -eq 0 ]]; then
  print_help >&2
  exit 2
fi

if [[ -z "$LABEL" ]]; then
  CMD_BASE="$(basename "$1")"
  if [[ $# -ge 2 && "$2" != -* ]]; then
    LABEL="${CMD_BASE} $2"
  else
    LABEL="$CMD_BASE"
  fi
  if [[ ${#LABEL} -gt 28 ]]; then
    LABEL="${LABEL:0:27}…"
  fi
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

LOCAL_BARCTL=""
if [[ -z "$SSH_HOST" ]]; then
  LOCAL_BARCTL="$(find_local_barctl || true)"
fi

send_barctl() {
  local args=()
  if [[ -n "$EXPLICIT_SOCKET" ]]; then
    args+=(--socket "$EXPLICIT_SOCKET")
  fi
  args+=("$@")

  if [[ -n "$SSH_HOST" ]]; then
    local quoted=()
    local a
    for a in "${args[@]}"; do
      quoted+=("$(shell_quote "$a")")
    done
    local remote_cmd="BAROS_SSH_HOST= PATH=\"\$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/Applications/BarOS.app/Contents/MacOS:\$PATH\" barctl ${quoted[*]}"
    local ssh_opts=(-T -o BatchMode=yes -o ConnectTimeout=2)
    if [[ "${BAROS_SSH_CONTROL:-1}" != "0" ]]; then
      ssh_opts+=(-o ControlMaster=auto -o "ControlPath=${TMPDIR:-/tmp}/baros-ssh-%C" -o ControlPersist=60)
    fi
    ssh "${ssh_opts[@]}" -- "$SSH_HOST" "$remote_cmd" >/dev/null 2>&1 || true
    return 0
  fi

  if [[ -n "$LOCAL_BARCTL" ]]; then
    BAROS_SSH_HOST="" "$LOCAL_BARCTL" "${args[@]}" >/dev/null 2>&1 || true
    return 0
  fi

  # Fallback: direct Unix socket write (e.g. over SSH RemoteForward socket).
  if [[ -S "$SOCKET_PATH" ]] && command -v python3 >/dev/null 2>&1; then
    BAROS_RUN_SOCK="$SOCKET_PATH" python3 - "$@" <<'PY' >/dev/null 2>&1 || true
import json, os, socket, sys

sock_path = os.environ["BAROS_RUN_SOCK"]
args = sys.argv[1:]
if not args:
    sys.exit(0)
if args[0] == "--socket":
    args = args[2:]
if not args:
    sys.exit(0)

cmd = args[0]
payload = None
if cmd == "progress" and len(args) >= 3:
    payload = {
        "type": "progress",
        "value": float(args[1]),
        "label": args[2],
        "source": args[3] if len(args) >= 4 else "shell",
        "color": args[4] if len(args) >= 5 else "#38BDF8",
    }
elif cmd == "toast" and len(args) >= 2:
    payload = {
        "type": "toast",
        "text": args[1],
        "color": args[2] if len(args) >= 3 else "#22C55E",
        "duration": float(args[3]) if len(args) >= 4 else 2.5,
    }
elif cmd == "clear":
    payload = {"type": "clear", "target": args[1] if len(args) >= 2 else "progress"}

if payload is None:
    sys.exit(0)

s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(1.5)
try:
    s.connect(sock_path)
    s.sendall((json.dumps(payload) + "\n").encode("utf-8"))
finally:
    s.close()
PY
  fi
}

format_elapsed() {
  local secs="$1"
  if [[ "$secs" -lt 60 ]]; then
    printf '%ds' "$secs"
  elif [[ "$secs" -lt 3600 ]]; then
    printf '%dm%02ds' "$((secs / 60))" "$((secs % 60))"
  else
    printf '%dh%02dm' "$((secs / 3600))" "$(((secs % 3600) / 60))"
  fi
}

compute_progress() {
  # Smooth asymptotic curve 0.08 -> 0.94: (0.08 + 0.86 * t / (t + 25))
  local elapsed="$1"
  awk -v t="$elapsed" 'BEGIN {
    p = 0.08 + 0.86 * (t / (t + 25.0));
    if (p > 0.94) p = 0.94;
    printf "%.3f", p;
  }'
}

START_TS="$(date +%s)"
HEARTBEAT_PID=""
INTERRUPTED=0

stop_heartbeat() {
  if [[ -n "$HEARTBEAT_PID" ]]; then
    kill "$HEARTBEAT_PID" 2>/dev/null || true
    wait "$HEARTBEAT_PID" 2>/dev/null || true
    HEARTBEAT_PID=""
  fi
}

handle_interrupt() {
  INTERRUPTED=1
  stop_heartbeat
  send_barctl clear progress
  exit 130
}

trap handle_interrupt INT TERM

# Show immediate initial progress and start low-overhead elapsed heartbeat.
send_barctl progress 0.06 "${LABEL} · 0s" "$SOURCE" "$ACCENT_COLOR"

(
  while true; do
    sleep "$TICK_SECONDS" || break
    now_ts="$(date +%s)"
    elapsed=$((now_ts - START_TS))
    pct="$(compute_progress "$elapsed")"
    elapsed_str="$(format_elapsed "$elapsed")"
    send_barctl progress "$pct" "${LABEL} · ${elapsed_str}" "$SOURCE" "$ACCENT_COLOR"
  done
) </dev/null >/dev/null 2>&1 &
HEARTBEAT_PID=$!

# Execute the wrapped command with unmodified stdin/stdout/stderr.
"$@"
CMD_STATUS=$?

stop_heartbeat

if [[ "$INTERRUPTED" -eq 0 ]]; then
  END_TS="$(date +%s)"
  TOTAL_ELAPSED=$((END_TS - START_TS))
  ELAPSED_FMT="$(format_elapsed "$TOTAL_ELAPSED")"

  if [[ "$CMD_STATUS" -eq 0 ]]; then
    # BarOS automatically flashes an emerald completion toast and clears the bar after 1.2s.
    send_barctl progress 1.0 "${LABEL} (${ELAPSED_FMT})" "$SOURCE" "#22C55E"
  else
    send_barctl clear progress
    send_barctl toast "✗ ${LABEL} (exit ${CMD_STATUS} · ${ELAPSED_FMT})" "#EF4444" 3.0
  fi
fi

exit "$CMD_STATUS"
