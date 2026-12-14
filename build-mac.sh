#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="${ROOT_DIR}/build"
APP_DIR="${BUILD_DIR}/BarOS.app"
INSTALL_APP="/Applications/BarOS.app"
BARCTL_INSTALL_DIR="${HOME}/.local/bin"
BARCTL_INSTALL_PATH="${BARCTL_INSTALL_DIR}/barctl"

MIN_MACOS="13.0"
UNIVERSAL=0
TARGET_ARCH="$(uname -m)"
MAKE_DMG=0
MAKE_ZIP=0
NO_INSTALL=0

usage() {
  cat <<'EOF'
Usage: ./build-mac.sh [options]

Options:
  --universal           Build Universal Binary (arm64 + x86_64) via lipo
  --arch <arm64|x86_64> Build for a single architecture (default: host arch)
  --dmg                 Create distributable build/BarOS-<ver>-<arch>.dmg
  --zip                 Create distributable build/BarOS-<ver>-<arch>.zip
  --no-install          Skip installing /Applications/BarOS.app and ~/.local/bin/barctl
  -h, --help            Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --universal)
      UNIVERSAL=1
      shift
      ;;
    --arch)
      if [[ $# -lt 2 ]]; then
        echo "Error: --arch requires an argument (arm64 or x86_64)" >&2
        exit 2
      fi
      UNIVERSAL=0
      TARGET_ARCH="$2"
      shift 2
      ;;
    --arch=*)
      UNIVERSAL=0
      TARGET_ARCH="${1#--arch=}"
      shift
      ;;
    --dmg)
      MAKE_DMG=1
      shift
      ;;
    --zip)
      MAKE_ZIP=1
      shift
      ;;
    --no-install)
      NO_INSTALL=1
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

if [[ "${UNIVERSAL}" -eq 0 ]]; then
  case "${TARGET_ARCH}" in
    arm64|x86_64) ;;
    *)
      echo "Error: unsupported architecture '${TARGET_ARCH}' (expected arm64 or x86_64)" >&2
      exit 2
      ;;
  esac
fi

SDK_PATH="$(xcrun --show-sdk-path)"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${ROOT_DIR}/Resources/Info.plist" 2>/dev/null || echo '0.4.2')"
ARCH_TAG="$( [[ "${UNIVERSAL}" -eq 1 ]] && echo "universal" || echo "${TARGET_ARCH}" )"

SWIFT_FILES=(
  "${ROOT_DIR}/Sources/Core/BarConfig.swift"
  "${ROOT_DIR}/Sources/Core/TouchBarState.swift"
  "${ROOT_DIR}/Sources/Core/GestureEngine.swift"
  "${ROOT_DIR}/Sources/Core/BarCanvasView.swift"
  "${ROOT_DIR}/Sources/Renderer/MetalShaders.swift"
  "${ROOT_DIR}/Sources/Renderer/BarOLEDViewRenderer.swift"
  "${ROOT_DIR}/Sources/System/LiveJamEngine.swift"
  "${ROOT_DIR}/Sources/System/PianoSynth.swift"
  "${ROOT_DIR}/Sources/System/HardwareControls.swift"
  "${ROOT_DIR}/Sources/System/HardwareTelemetry.swift"
  "${ROOT_DIR}/Sources/System/LayerController.swift"
  "${ROOT_DIR}/Sources/IPC/IPCServer.swift"
  "${ROOT_DIR}/Sources/UI/PreviewWindowController.swift"
  "${ROOT_DIR}/Sources/UI/SettingsWindowController.swift"
  "${ROOT_DIR}/Sources/AppMain.swift"
)

FRAMEWORK_FLAGS=(
  -framework Cocoa
  -framework Metal
  -framework QuartzCore
  -framework AVFoundation
  -framework CoreAudio
  -framework AudioToolbox
  -framework IOKit
  -framework CoreGraphics
  -framework Carbon
  -framework ServiceManagement
  -framework ApplicationServices
  -framework UniformTypeIdentifiers
)

compile_slice() {
  local arch="$1"
  local target="${arch}-apple-macosx${MIN_MACOS}"

  echo "  -> Compiling Objective-C DFRBridge.m (${arch})..."
  clang -c -O2 -fobjc-arc -fmodules \
    -arch "${arch}" \
    -mmacosx-version-min="${MIN_MACOS}" \
    -isysroot "${SDK_PATH}" \
    -Wall -Wextra -Werror \
    "${ROOT_DIR}/Sources/Core/DFRBridge.m" \
    -o "${BUILD_DIR}/DFRBridge-${arch}.o"

  echo "  -> Compiling BarOS Swift module (${target})..."
  swiftc -O -whole-module-optimization -parse-as-library \
    -target "${target}" \
    -sdk "${SDK_PATH}" \
    -import-objc-header "${ROOT_DIR}/Sources/Core/DFRBridge.h" \
    "${BUILD_DIR}/DFRBridge-${arch}.o" \
    "${SWIFT_FILES[@]}" \
    "${FRAMEWORK_FLAGS[@]}" \
    -o "${BUILD_DIR}/BarOS-${arch}"
  strip -x "${BUILD_DIR}/BarOS-${arch}"

  echo "  -> Compiling barctl CLI (${target})..."
  swiftc -O \
    -target "${target}" \
    -sdk "${SDK_PATH}" \
    "${ROOT_DIR}/CLI/barctl.swift" \
    -o "${BUILD_DIR}/barctl-${arch}"
  strip -x "${BUILD_DIR}/barctl-${arch}"
}

echo "=== Building BarOS v${VERSION} (${ARCH_TAG}, macOS ${MIN_MACOS}+) ==="
rm -rf "${BUILD_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources"

echo "[1/5] Compiling native binaries..."
if [[ "${UNIVERSAL}" -eq 1 ]]; then
  compile_slice "arm64"
  compile_slice "x86_64"

  echo "[2/5] Creating Universal Mach-O binaries with lipo..."
  lipo -create \
    "${BUILD_DIR}/BarOS-arm64" \
    "${BUILD_DIR}/BarOS-x86_64" \
    -output "${APP_DIR}/Contents/MacOS/BarOS"

  lipo -create \
    "${BUILD_DIR}/barctl-arm64" \
    "${BUILD_DIR}/barctl-x86_64" \
    -output "${APP_DIR}/Contents/MacOS/barctl"
else
  compile_slice "${TARGET_ARCH}"

  echo "[2/5] Staging ${TARGET_ARCH} binaries into BarOS.app..."
  cp "${BUILD_DIR}/BarOS-${TARGET_ARCH}" "${APP_DIR}/Contents/MacOS/BarOS"
  cp "${BUILD_DIR}/barctl-${TARGET_ARCH}" "${APP_DIR}/Contents/MacOS/barctl"
fi

chmod +x "${APP_DIR}/Contents/MacOS/BarOS" "${APP_DIR}/Contents/MacOS/barctl"

echo "[3/5] Generating OLED AppIcon.icns & Info.plist..."
cp "${ROOT_DIR}/Resources/Info.plist" "${APP_DIR}/Contents/Info.plist"

ICONSET="${BUILD_DIR}/AppIcon.iconset"
mkdir -p "${ICONSET}"
swift - "${ICONSET}" <<'SWIFT'
import Cocoa
let outDir = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png"),
]
for (px, name) in sizes {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.setAllowsAntialiasing(true)

    // Rounded dark obsidian tile
    let pad = s * 0.08
    let tile = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let bgPath = CGPath(roundedRect: tile, cornerWidth: s * 0.22, cornerHeight: s * 0.22, transform: nil)
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()
    let bgGrad = CGGradient(
        colorsSpace: CGColorSpaceCreateDeviceRGB(),
        colors: [
            CGColor(red: 0.09, green: 0.10, blue: 0.13, alpha: 1.0),
            CGColor(red: 0.02, green: 0.02, blue: 0.03, alpha: 1.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(bgGrad, start: CGPoint(x: s/2, y: s), end: CGPoint(x: s/2, y: 0), options: [])
    ctx.restoreGState()

    // Subtle metallic rim
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.14))
    ctx.setLineWidth(max(1.0, s * 0.015))
    ctx.strokePath()

    // True-black OLED Touch Bar capsule across center
    let barW = s * 0.72
    let barH = s * 0.17
    let barRect = CGRect(x: (s - barW)/2, y: (s - barH)/2, width: barW, height: barH)
    let barPath = CGPath(roundedRect: barRect, cornerWidth: barH * 0.45, cornerHeight: barH * 0.45, transform: nil)
    ctx.addPath(barPath)
    ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
    ctx.fillPath()
    ctx.addPath(barPath)
    ctx.setStrokeColor(CGColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 0.45))
    ctx.setLineWidth(max(1.0, s * 0.012))
    ctx.strokePath()

    // Luminous aurora wave inside OLED strip
    let wave = CGMutablePath()
    let steps = 48
    for i in 0...steps {
        let u = CGFloat(i) / CGFloat(steps)
        let x = barRect.minX + barW * 0.08 + u * barW * 0.84
        let env = sin(.pi * u)
        let y = barRect.midY + sin(u * .pi * 3.0) * env * barH * 0.34
        if i == 0 { wave.move(to: CGPoint(x: x, y: y)) } else { wave.addLine(to: CGPoint(x: x, y: y)) }
    }
    ctx.setLineCap(.round)
    ctx.addPath(wave)
    ctx.setStrokeColor(CGColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 0.40))
    ctx.setLineWidth(max(2.0, s * 0.048))
    ctx.strokePath()

    ctx.addPath(wave)
    ctx.setStrokeColor(CGColor(red: 0.66, green: 0.92, blue: 1.0, alpha: 0.98))
    ctx.setLineWidth(max(1.0, s * 0.018))
    ctx.strokePath()

    NSGraphicsContext.restoreGraphicsState()
    if let png = rep.representation(using: .png, properties: [:]) {
        try png.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
    }
}
SWIFT
iconutil -c icns "${ICONSET}" -o "${APP_DIR}/Contents/Resources/AppIcon.icns"
rm -rf "${ICONSET}"

SIGN_IDENTITY="${BAROS_SIGN_IDENTITY:-}"
if [[ -z "${SIGN_IDENTITY}" ]]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -q '"BarOS Local Dev"'; then
    SIGN_IDENTITY="BarOS Local Dev"
  else
    SIGN_IDENTITY="-"
  fi
fi

if [[ "${SIGN_IDENTITY}" == "-" ]]; then
  echo "[4/5] Ad-hoc signing BarOS.app (including bundled barctl)..."
else
  echo "[4/5] Signing BarOS.app with persistent identity '${SIGN_IDENTITY}' (preserves Accessibility TCC across rebuilds)..."
fi
codesign --force --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/MacOS/barctl"
codesign --force --deep --sign "${SIGN_IDENTITY}" "${APP_DIR}"
codesign --verify --deep --strict "${APP_DIR}"

if [[ "${NO_INSTALL}" -eq 0 ]]; then
  echo "[5/5] Installing ${INSTALL_APP} & ${BARCTL_INSTALL_PATH}..."
  rm -rf "${INSTALL_APP}"
  cp -R "${APP_DIR}" "${INSTALL_APP}"
  codesign --verify --deep --strict "${INSTALL_APP}"

  mkdir -p "${BARCTL_INSTALL_DIR}"
  cp "${APP_DIR}/Contents/MacOS/barctl" "${BARCTL_INSTALL_PATH}"
  chmod +x "${BARCTL_INSTALL_PATH}"
else
  echo "[5/5] Skipping local install (--no-install)."
fi

if [[ "${MAKE_ZIP}" -eq 1 ]]; then
  ZIP_PATH="${BUILD_DIR}/BarOS-${VERSION}-${ARCH_TAG}.zip"
  echo "  -> Packaging ZIP: ${ZIP_PATH}"
  rm -f "${ZIP_PATH}"
  ditto -c -k --sequesterRsrc --keepParent "${APP_DIR}" "${ZIP_PATH}"
fi

if [[ "${MAKE_DMG}" -eq 1 ]]; then
  DMG_PATH="${BUILD_DIR}/BarOS-${VERSION}-${ARCH_TAG}.dmg"
  DMG_STAGE="${BUILD_DIR}/dmg-stage"
  echo "  -> Packaging DMG: ${DMG_PATH}"
  rm -rf "${DMG_STAGE}" "${DMG_PATH}"
  mkdir -p "${DMG_STAGE}"
  cp -R "${APP_DIR}" "${DMG_STAGE}/"
  ln -s /Applications "${DMG_STAGE}/Applications"
  hdiutil create \
    -volname "BarOS ${VERSION}" \
    -srcfolder "${DMG_STAGE}" \
    -ov \
    -format UDZO \
    "${DMG_PATH}" >/dev/null
  rm -rf "${DMG_STAGE}"
fi

echo "=== BUILD COMPLETE ==="
VERIFY_APP="${APP_DIR}"
if [[ "${NO_INSTALL}" -eq 0 ]]; then
  # Remove the duplicate staged bundle inside build/ so macOS TCC Accessibility
  # always resolves a single canonical /Applications/BarOS.app copy.
  rm -rf "${APP_DIR}"
  VERIFY_APP="${INSTALL_APP}"
fi
lipo -info "${VERIFY_APP}/Contents/MacOS/BarOS" "${VERIFY_APP}/Contents/MacOS/barctl"
ls -lh "${VERIFY_APP}/Contents/MacOS/BarOS" "${VERIFY_APP}/Contents/MacOS/barctl"
du -sh "${VERIFY_APP}"
if [[ "${MAKE_ZIP}" -eq 1 ]]; then
  ls -lh "${BUILD_DIR}/BarOS-${VERSION}-${ARCH_TAG}.zip"
fi
if [[ "${MAKE_DMG}" -eq 1 ]]; then
  ls -lh "${BUILD_DIR}/BarOS-${VERSION}-${ARCH_TAG}.dmg"
fi
otool -L "${VERIFY_APP}/Contents/MacOS/BarOS" | head -n 20
