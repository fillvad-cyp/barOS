#!/usr/bin/env bash
set -euo pipefail

REPO="fillvad-cyp/barOS"
INSTALL_APP="/Applications/BarOS.app"
FROM_SOURCE=0
REQUESTED_VERSION=""
NO_LAUNCH=0

usage() {
  cat <<'EOF'
BarOS Installer (macOS 13.0+ Universal arm64 + x86_64)

Usage:
  curl -fsSL https://raw.githubusercontent.com/fillvad-cyp/barOS/main/packaging/install.sh | bash
  curl -fsSL https://raw.githubusercontent.com/fillvad-cyp/barOS/main/packaging/install.sh | bash -s -- [options]

Options:
  --from-source         Clone and compile locally with Xcode Command Line Tools (no Xcode.app needed)
  --version <vX.Y.Z>    Install a specific GitHub Release tag (default: latest release)
  --no-launch           Install without launching BarOS.app afterward
  -h, --help            Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --from-source)
      FROM_SOURCE=1
      shift
      ;;
    --version)
      if [[ $# -lt 2 ]]; then
        echo "Error: --version requires a tag (e.g. v0.2.0)" >&2
        exit 2
      fi
      REQUESTED_VERSION="$2"
      shift 2
      ;;
    --version=*)
      REQUESTED_VERSION="${1#--version=}"
      shift
      ;;
    --no-launch)
      NO_LAUNCH=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown option '$1'" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Error: BarOS runs on macOS 13.0+ only." >&2
  exit 1
fi

link_barctl() {
  local bundled="${INSTALL_APP}/Contents/MacOS/barctl"
  if [[ ! -x "${bundled}" ]]; then
    return 0
  fi

  local target_dir=""
  if [[ -d "/opt/homebrew/bin" && -w "/opt/homebrew/bin" ]]; then
    target_dir="/opt/homebrew/bin"
  elif [[ -d "/usr/local/bin" && -w "/usr/local/bin" ]]; then
    target_dir="/usr/local/bin"
  else
    target_dir="${HOME}/.local/bin"
    mkdir -p "${target_dir}"
  fi

  ln -sf "${bundled}" "${target_dir}/barctl"
  echo "Linked barctl -> ${target_dir}/barctl"
  if [[ "${target_dir}" == "${HOME}/.local/bin" ]] && [[ ":${PATH}:" != *":${HOME}/.local/bin:"* ]]; then
    echo "Note: add ~/.local/bin to your PATH:"
    echo '  export PATH="$HOME/.local/bin:$PATH"'
  fi
}

stop_existing() {
  if pgrep -x BarOS >/dev/null 2>&1; then
    echo "Stopping running BarOS instance..."
    pkill -TERM -x BarOS 2>/dev/null || true
    sleep 0.4
  fi
}

install_from_source() {
  if ! command -v swiftc >/dev/null 2>&1 || ! command -v clang >/dev/null 2>&1; then
    echo "Error: Xcode Command Line Tools are required for --from-source." >&2
    echo "Install them with: xcode-select --install" >&2
    exit 1
  fi

  local tmpdir
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "${tmpdir}"' EXIT

  if [[ -f "./build-mac.sh" && -f "./Sources/AppMain.swift" ]]; then
    echo "Building BarOS from current repository..."
    bash ./build-mac.sh --universal
  else
    echo "Cloning https://github.com/${REPO}.git ..."
    git clone --depth 1 "https://github.com/${REPO}.git" "${tmpdir}/barOS"
    bash "${tmpdir}/barOS/build-mac.sh" --universal
  fi

  xattr -cr "${INSTALL_APP}" 2>/dev/null || true
  link_barctl
}

install_from_release() {
  local tag="${REQUESTED_VERSION}"
  if [[ -z "${tag}" ]]; then
    echo "Fetching latest BarOS release metadata..."
    tag="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases/latest" \
      | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
      | head -n 1 || true)"
  fi

  if [[ -z "${tag}" ]]; then
    echo "No published GitHub Release found yet — falling back to --from-source."
    install_from_source
    return
  fi

  local ver="${tag#v}"
  local zip_name="BarOS-${ver}-universal.zip"
  local base_url="https://github.com/${REPO}/releases/download/${tag}"
  local zip_url="${base_url}/${zip_name}"
  local sums_url="${base_url}/SHA256SUMS.txt"

  local tmpdir
  tmpdir="$(mktemp -d)"
  trap 'rm -rf "${tmpdir}"' EXIT

  echo "Downloading ${zip_name} (${tag})..."
  if ! curl -fsSL "${zip_url}" -o "${tmpdir}/${zip_name}"; then
    echo "Error: failed to download ${zip_url}" >&2
    echo "Tip: retry with --from-source to compile locally with Xcode Command Line Tools." >&2
    exit 1
  fi

  if curl -fsSL "${sums_url}" -o "${tmpdir}/SHA256SUMS.txt" 2>/dev/null; then
    local expected
    expected="$(awk -v f="${zip_name}" '$2 == f || $2 == ("*" f) { print $1 }' "${tmpdir}/SHA256SUMS.txt" | head -n 1 || true)"
    if [[ -n "${expected}" ]]; then
      local actual
      actual="$(shasum -a 256 "${tmpdir}/${zip_name}" | awk '{print $1}')"
      if [[ "${actual}" != "${expected}" ]]; then
        echo "Error: SHA-256 checksum mismatch for ${zip_name}!" >&2
        echo "  Expected: ${expected}" >&2
        echo "  Actual:   ${actual}" >&2
        exit 1
      fi
      echo "Verified SHA-256 checksum."
    fi
  fi

  echo "Extracting BarOS.app..."
  ditto -x -k "${tmpdir}/${zip_name}" "${tmpdir}/extract"
  if [[ ! -d "${tmpdir}/extract/BarOS.app" ]]; then
    echo "Error: BarOS.app not found inside archive." >&2
    exit 1
  fi

  stop_existing

  echo "Installing to ${INSTALL_APP}..."
  rm -rf "${INSTALL_APP}"
  cp -R "${tmpdir}/extract/BarOS.app" "${INSTALL_APP}"

  echo "Clearing macOS quarantine attribute (ad-hoc signed open-source build)..."
  xattr -cr "${INSTALL_APP}" 2>/dev/null || true
  codesign --verify --deep --strict "${INSTALL_APP}" 2>/dev/null || true

  link_barctl
}

if [[ "${FROM_SOURCE}" -eq 1 ]]; then
  stop_existing
  install_from_source
else
  install_from_release
fi

if [[ "${NO_LAUNCH}" -eq 0 ]]; then
  echo "Launching BarOS..."
  open -g -a "${INSTALL_APP}"
fi

echo ""
echo "BarOS installed successfully!"
echo "  App:     ${INSTALL_APP}"
echo "  Hotkey:  Ctrl+Opt+Cmd+B to hide/show"
echo "  Doctor:  barctl doctor"
