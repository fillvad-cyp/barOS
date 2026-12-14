#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="${ROOT_DIR}/build"
APP_DIR="${BUILD_DIR}/BarOS.app"
INSTALL_APP="/Applications/BarOS.app"
BARCTL_OUT="${HOME}/.local/bin/barctl"

rm -rf "${BUILD_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources" "${HOME}/.local/bin"

echo "[1/5] Compiling Objective-C DFRBridge.m..."
clang -c -O2 -fobjc-arc -fmodules -arch x86_64 -mmacosx-version-min=14.0 \
  -Wall -Wextra -Werror \
  "${ROOT_DIR}/Sources/Core/DFRBridge.m" \
  -o "${BUILD_DIR}/DFRBridge.o"

echo "[2/5] Compiling BarOS Swift modules (swiftc -O -whole-module-optimization)..."
swiftc -O -whole-module-optimization -parse-as-library \
  -target x86_64-apple-macosx14.0 \
  -import-objc-header "${ROOT_DIR}/Sources/Core/DFRBridge.h" \
  "${BUILD_DIR}/DFRBridge.o" \
  "${ROOT_DIR}/Sources/Core/TouchBarState.swift" \
  "${ROOT_DIR}/Sources/Core/GestureEngine.swift" \
  "${ROOT_DIR}/Sources/Core/BarCanvasView.swift" \
  "${ROOT_DIR}/Sources/Renderer/MetalShaders.swift" \
  "${ROOT_DIR}/Sources/Renderer/BarOLEDViewRenderer.swift" \
  "${ROOT_DIR}/Sources/System/HardwareControls.swift" \
  "${ROOT_DIR}/Sources/System/HardwareTelemetry.swift" \
  "${ROOT_DIR}/Sources/System/LayerController.swift" \
  "${ROOT_DIR}/Sources/IPC/IPCServer.swift" \
  "${ROOT_DIR}/Sources/AppMain.swift" \
  -framework Cocoa \
  -framework Metal \
  -framework QuartzCore \
  -framework CoreAudio \
  -framework AudioToolbox \
  -framework IOKit \
  -framework CoreGraphics \
  -o "${APP_DIR}/Contents/MacOS/BarOS"

strip -x "${APP_DIR}/Contents/MacOS/BarOS"

echo "[3/5] Compiling barctl CLI -> ${BARCTL_OUT}..."
swiftc -O -target x86_64-apple-macosx14.0 \
  "${ROOT_DIR}/CLI/barctl.swift" \
  -o "${BARCTL_OUT}"
strip -x "${BARCTL_OUT}"

echo "[4/5] Generating sleek OLED AppIcon.icns & Info.plist..."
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

echo "[5/5] Ad-hoc signing & installing to ${INSTALL_APP}..."
codesign --force --deep --sign - "${APP_DIR}"
codesign --verify --deep --strict "${APP_DIR}"

rm -rf "${INSTALL_APP}"
cp -R "${APP_DIR}" "${INSTALL_APP}"
codesign --verify --deep --strict "${INSTALL_APP}"

echo "=== BUILD COMPLETE ==="
ls -lh "${INSTALL_APP}/Contents/MacOS/BarOS" "${BARCTL_OUT}"
du -sh "${INSTALL_APP}"
otool -L "${INSTALL_APP}/Contents/MacOS/BarOS" | head -n 20
