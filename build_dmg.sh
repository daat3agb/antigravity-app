#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="Antigravity"
DEFAULT_VERSION="$(cat "$PROJECT_DIR/VERSION" 2>/dev/null | tr -d '[:space:]' || echo "1.5.0")"
VERSION="${APP_VERSION:-$DEFAULT_VERSION}"
EMBED_AGY="${EMBED_AGY:-1}"
ARCH="$(uname -m)"
DIST_DIR="$PROJECT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
VARIANT_SUFFIX=""
if [[ "$EMBED_AGY" == "0" ]]; then
    VARIANT_SUFFIX="-slim"
fi
DMG_FINAL="$DIST_DIR/Antigravity-${VERSION}${VARIANT_SUFFIX}-macOS12-${ARCH}.dmg"
DMG_RW="$PROJECT_DIR/.build/Antigravity-rw.dmg"
STAGING_DIR="$PROJECT_DIR/.build/dmg-staging"
BG_DIR="$STAGING_DIR/.background"
BG_PNG="$BG_DIR/background.png"
VOLUME_NAME="Antigravity"
MODULE_CACHE="/tmp/swift-module-cache-antigravity"

SKIP_PREP=false
PREP_ONLY=false
if [[ "${1:-}" == "--skip-prep" ]]; then
    SKIP_PREP=true
elif [[ "${1:-}" == "--prep-only" ]]; then
    PREP_ONLY=true
fi

if [[ "$SKIP_PREP" == false ]]; then
    if [[ ! -d "$APP_BUNDLE" ]]; then
        echo "==> App bundle not found, building first..."
        EMBED_AGY="$EMBED_AGY" APP_VERSION="$VERSION" "$PROJECT_DIR/build_app.sh"
    fi

    echo "==> 1. Generating DMG installer background..."
    rm -rf "$STAGING_DIR" "$DMG_RW" "$DMG_FINAL"
    mkdir -p "$BG_DIR" "$MODULE_CACHE"

    SDK_PATH="/Library/Developer/CommandLineTools/SDKs/MacOSX12.3.sdk"
    if [[ ! -d "$SDK_PATH" ]]; then
        SDK_PATH="$(xcrun --show-sdk-path)"
    fi

    BG_GEN_SRC="$PROJECT_DIR/.build/gen_dmg_bg.swift"
    BG_GEN_BIN="$PROJECT_DIR/.build/gen_dmg_bg"

    cat > "$BG_GEN_SRC" <<'SWIFT'
import AppKit
import CoreGraphics

let outPath = CommandLine.arguments[1]
let width = 660
let height = 400

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
) else { exit(1) }

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
guard let ctx = NSGraphicsContext.current?.cgContext else { exit(1) }

let colorSpace = CGColorSpaceCreateDeviceRGB()
let colors = [
    NSColor(calibratedRed: 0.96, green: 0.97, blue: 0.99, alpha: 1.0).cgColor,
    NSColor(calibratedRed: 0.90, green: 0.94, blue: 0.98, alpha: 1.0).cgColor
] as CFArray
if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) {
    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: CGFloat(height)), end: CGPoint(x: CGFloat(width), y: 0), options: [])
}

let arrowY: CGFloat = 205
ctx.setStrokeColor(NSColor(calibratedRed: 0.20, green: 0.42, blue: 0.80, alpha: 0.78).cgColor)
ctx.setLineWidth(4.0)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
ctx.move(to: CGPoint(x: 275, y: arrowY))
ctx.addLine(to: CGPoint(x: 385, y: arrowY))
ctx.strokePath()
ctx.move(to: CGPoint(x: 368, y: arrowY + 14))
ctx.addLine(to: CGPoint(x: 387, y: arrowY))
ctx.addLine(to: CGPoint(x: 368, y: arrowY - 14))
ctx.strokePath()

ctx.setStrokeColor(NSColor(calibratedRed: 0.20, green: 0.42, blue: 0.80, alpha: 0.18).cgColor)
ctx.setLineWidth(1.5)
ctx.setLineDash(phase: 0, lengths: [6, 5])
let leftBox = CGPath(roundedRect: CGRect(x: 110, y: 125, width: 150, height: 165), cornerWidth: 18, cornerHeight: 18, transform: nil)
let rightBox = CGPath(roundedRect: CGRect(x: 400, y: 125, width: 150, height: 165), cornerWidth: 18, cornerHeight: 18, transform: nil)
ctx.addPath(leftBox)
ctx.addPath(rightBox)
ctx.strokePath()

let titleAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 21, weight: .bold),
    .foregroundColor: NSColor(calibratedRed: 0.12, green: 0.16, blue: 0.28, alpha: 1.0)
]
let titleStr = NSAttributedString(string: "Antigravity for macOS 12", attributes: titleAttrs)
let titleSize = titleStr.size()
titleStr.draw(at: NSPoint(x: (CGFloat(width) - titleSize.width) / 2.0, y: CGFloat(height) - 58))

let subAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 13, weight: .medium),
    .foregroundColor: NSColor(calibratedRed: 0.32, green: 0.38, blue: 0.50, alpha: 1.0)
]
let subStr = NSAttributedString(string: "将左侧 Antigravity 拖动到右侧 Applications 文件夹即可安装", attributes: subAttrs)
let subSize = subStr.size()
subStr.draw(at: NSPoint(x: (CGFloat(width) - subSize.width) / 2.0, y: 42))

NSGraphicsContext.restoreGraphicsState()
guard let data = rep.representation(using: .png, properties: [:]) else { exit(1) }
try data.write(to: URL(fileURLWithPath: outPath))
SWIFT

    TMPDIR=/tmp CLANG_MODULE_CACHE_PATH="$MODULE_CACHE" swiftc \
        -target "${ARCH}-apple-macos12.0" \
        -sdk "$SDK_PATH" \
        -module-cache-path "$MODULE_CACHE" \
        -framework AppKit \
        -o "$BG_GEN_BIN" \
        "$BG_GEN_SRC"
    "$BG_GEN_BIN" "$BG_PNG"

    echo "==> 2. Preparing DMG staging contents..."
    cp -R "$APP_BUNDLE" "$STAGING_DIR/$APP_NAME.app"
    ln -s /Applications "$STAGING_DIR/Applications"
    if [[ -f "$APP_BUNDLE/Contents/Resources/AppIcon.icns" ]]; then
        cp "$APP_BUNDLE/Contents/Resources/AppIcon.icns" "$STAGING_DIR/.VolumeIcon.icns"
    fi
else
    rm -f "$DMG_RW" "$DMG_FINAL"
fi

if [[ "$PREP_ONLY" == true ]]; then
    echo "==> Prep only complete: $STAGING_DIR"
    exit 0
fi

echo "==> 3. Creating writable DMG image..."
STAGING_MB="$(du -sm "$STAGING_DIR" | awk '{print $1}')"
DMG_SIZE_MB="$((STAGING_MB + 80))"
echo "    Staging size: ${STAGING_MB}MB -> Allocating ${DMG_SIZE_MB}MB RW image"
hdiutil create \
    -volname "$VOLUME_NAME" \
    -srcfolder "$STAGING_DIR" \
    -size "${DMG_SIZE_MB}m" \
    -ov \
    -format UDRW \
    -fs HFS+ \
    "$DMG_RW"

echo "==> 4. Mounting DMG to apply Finder layout..."
ATTACH_OUT="$(hdiutil attach -readwrite -noverify -noautoopen "$DMG_RW")"
DEVICE="$(echo "$ATTACH_OUT" | awk '/^\/dev\// {print $1; exit}')"
MOUNT_POINT="$(echo "$ATTACH_OUT" | awk -F'\t' '/\/Volumes\// {print $NF; exit}')"

if [[ -n "$MOUNT_POINT" && -d "$MOUNT_POINT" ]]; then
    if command -v SetFile >/dev/null 2>&1; then
        SetFile -a C "$MOUNT_POINT" || true
        SetFile -a V "$MOUNT_POINT/.background" || true
    fi

    osascript <<APPLESCRIPT || echo "Warning: Finder AppleScript layout skipped (non-interactive session)"
tell application "Finder"
    tell disk "$VOLUME_NAME"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {260, 180, 920, 580}
        set viewOptions to the icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 108
        set background picture of viewOptions to file ".background:background.png"
        set position of item "$APP_NAME.app" of container window to {185, 195}
        set position of item "Applications" of container window to {475, 195}
        close
        open
        update without registering applications
        delay 2
        close
    end tell
end tell
APPLESCRIPT

    sync
    hdiutil detach "$DEVICE" -quiet || hdiutil detach "$DEVICE" -force
fi

echo "==> 5. Converting to compressed UDZO release DMG..."
hdiutil convert "$DMG_RW" -format UDZO -imagekey zlib-level=9 -o "$DMG_FINAL"
rm -f "$DMG_RW"
rm -rf "$STAGING_DIR"

echo "==> Done! DMG created at: $DMG_FINAL"
ls -lh "$DMG_FINAL"
