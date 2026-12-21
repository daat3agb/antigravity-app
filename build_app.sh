#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="Antigravity"
EXECUTABLE_NAME="Antigravity"
DEFAULT_VERSION="$(cat "$PROJECT_DIR/VERSION" 2>/dev/null | tr -d '[:space:]' || echo "1.5.0")"
DEFAULT_BUILD="$(cat "$PROJECT_DIR/BUILD_NUMBER" 2>/dev/null | tr -d '[:space:]' || echo "12")"
VERSION="${APP_VERSION:-$DEFAULT_VERSION}"
BUILD_NUM="${APP_BUILD:-$DEFAULT_BUILD}"
EMBED_AGY="${EMBED_AGY:-1}"
DIST_DIR="$PROJECT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
BUILD_DIR="$PROJECT_DIR/.build/release"
MODULE_CACHE="/tmp/swift-module-cache-antigravity"

mkdir -p "$BUILD_DIR" "$MODULE_CACHE" "$DIST_DIR"

ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macos12.0"

SDK_PATH="/Library/Developer/CommandLineTools/SDKs/MacOSX12.3.sdk"
if [[ ! -d "$SDK_PATH" ]]; then
    SDK_PATH="$(xcrun --show-sdk-path)"
fi

echo "==> 1. Compiling release binary ($TARGET) with SDK $SDK_PATH..."
BIN_PATH="$BUILD_DIR/${EXECUTABLE_NAME}App"
LAUNCHER_SRC="$BUILD_DIR/launcher.c"
LAUNCHER_BIN="$BUILD_DIR/$EXECUTABLE_NAME"

SWIFT_FILES=(
    "$PROJECT_DIR/Sources/Antigravity/Services/ShellEnvLoader.swift"
    "$PROJECT_DIR/Sources/Antigravity/Services/AgyRuntimeManager.swift"
    "$PROJECT_DIR/Sources/Antigravity/Services/HubProcessManager.swift"
    "$PROJECT_DIR/Sources/Antigravity/Services/UpdateManager.swift"
    "$PROJECT_DIR/Sources/Antigravity/Services/AppSelfUpdater.swift"
    "$PROJECT_DIR/Sources/Antigravity/Services/QuotaUsageService.swift"
    "$PROJECT_DIR/Sources/Antigravity/Services/SystemIntegration.swift"
    "$PROJECT_DIR/Sources/Antigravity/Services/MenuBarController.swift"
    "$PROJECT_DIR/Sources/Antigravity/State/HubAppController.swift"
    "$PROJECT_DIR/Sources/Antigravity/Views/HubWebView.swift"
    "$PROJECT_DIR/Sources/Antigravity/Views/MainWindowView.swift"
    "$PROJECT_DIR/Sources/Antigravity/AntigravityApp.swift"
)

TMPDIR=/tmp CLANG_MODULE_CACHE_PATH="$MODULE_CACHE" swiftc \
    -O \
    -parse-as-library \
    -target "$TARGET" \
    -sdk "$SDK_PATH" \
    -module-cache-path "$MODULE_CACHE" \
    -framework AppKit \
    -framework SwiftUI \
    -framework WebKit \
    -framework Combine \
    -framework CoreServices \
    -framework Carbon \
    -framework IOKit \
    -framework UserNotifications \
    -framework UniformTypeIdentifiers \
    -o "$BIN_PATH" \
    "${SWIFT_FILES[@]}"

echo "==> 1b. Compiling native Mach-O launcher (enables Safari 17+ Staged WebKit on macOS 12)..."
cat > "$LAUNCHER_SRC" <<'CCODE'
#include <limits.h>
#include <libgen.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int dir_exists(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 && S_ISDIR(st.st_mode);
}

int main(int argc, char *argv[]) {
    // On macOS 12 Monterey, system WebKit (17613 / Safari 15.6) lacks modern JS features
    // like RegExp lookbehind required by `agy --hub`. Apple's Safari 16/17 update installs
    // modern WebKit (17618+) under /Library/Apple/System/Library/StagedFrameworks/Safari.
    const char *staged = "/Library/Apple/System/Library/StagedFrameworks/Safari";
    const char *stagedWebKit = "/Library/Apple/System/Library/StagedFrameworks/Safari/WebKit.framework";
    if (dir_exists(stagedWebKit)) {
        const char *existing = getenv("DYLD_FRAMEWORK_PATH");
        if (!existing || strstr(existing, staged) == NULL) {
            if (existing && existing[0] != '\0') {
                size_t len = strlen(staged) + 1 + strlen(existing) + 1;
                char *buf = (char *)malloc(len);
                if (buf) {
                    snprintf(buf, len, "%s:%s", staged, existing);
                    setenv("DYLD_FRAMEWORK_PATH", buf, 1);
                    free(buf);
                }
            } else {
                setenv("DYLD_FRAMEWORK_PATH", staged, 1);
            }
        }
    }

    char execPath[PATH_MAX];
    uint32_t size = sizeof(execPath);
    if (_NSGetExecutablePath(execPath, &size) != 0) {
        fprintf(stderr, "Antigravity launcher: failed to resolve executable path\n");
        return 1;
    }

    char realExec[PATH_MAX];
    const char *basePath = realpath(execPath, realExec) ? realExec : execPath;
    char dirCopy[PATH_MAX];
    strncpy(dirCopy, basePath, sizeof(dirCopy) - 1);
    dirCopy[sizeof(dirCopy) - 1] = '\0';
    char *dir = dirname(dirCopy);

    char targetPath[PATH_MAX];
    snprintf(targetPath, sizeof(targetPath), "%s/AntigravityApp", dir);

    argv[0] = targetPath;
    execv(targetPath, argv);
    perror("Antigravity launcher execv failed");
    return 127;
}
CCODE

clang -O2 -target "$TARGET" -isysroot "$SDK_PATH" -o "$LAUNCHER_BIN" "$LAUNCHER_SRC"

echo "==> 2. Preparing AppIcon.icns..."
CUSTOM_ICON="$PROJECT_DIR/Resources/AppIcon.icns"
ICON_OUT="$PROJECT_DIR/.build/AppIcon.icns"

if [[ -f "$CUSTOM_ICON" ]]; then
    echo "    Using custom icon at $CUSTOM_ICON"
    cp "$CUSTOM_ICON" "$ICON_OUT"
else
    echo "    Generating vector AppIcon.icns..."
    ICON_GEN_SRC="$PROJECT_DIR/.build/gen_icon.swift"
    ICON_GEN_BIN="$PROJECT_DIR/.build/gen_icon"

    cat > "$ICON_GEN_SRC" <<'SWIFT'
import AppKit
import CoreGraphics

let outPath = CommandLine.arguments[1]
let chunks: [(String, Int)] = [
    ("icp4", 16), ("icp5", 32), ("ic11", 32),
    ("icp6", 64), ("ic12", 64), ("ic07", 128),
    ("ic13", 256), ("ic08", 256), ("ic14", 512),
    ("ic09", 512), ("ic10", 1024)
]

func renderIcon(size: Int) -> Data? {
    let s = CGFloat(size)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    guard let ctx = NSGraphicsContext.current?.cgContext else { return nil }

    let inset = s * 0.08
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let colors = [
        NSColor(calibratedRed: 0.08, green: 0.11, blue: 0.22, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.14, green: 0.28, blue: 0.58, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.15, green: 0.62, blue: 0.85, alpha: 1.0).cgColor
    ] as CFArray
    if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: rect.minX, y: rect.maxY), end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
    }

    let cx = s * 0.5, cy = s * 0.5
    let outerR = s * 0.28, innerR = s * 0.085
    let star = CGMutablePath()
    for i in 0..<8 {
        let angle = CGFloat(i) * (.pi / 4.0) + (.pi / 2.0)
        let r = (i % 2 == 0) ? outerR : innerR
        let pt = CGPoint(x: cx + cos(angle) * r, y: cy + sin(angle) * r)
        if i == 0 { star.move(to: pt) } else { star.addLine(to: pt) }
    }
    star.closeSubpath()
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.addPath(star)
    ctx.fillPath()

    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

var bodyData = Data()
var cache: [Int: Data] = [:]
for (fourCC, size) in chunks {
    guard let pngData = cache[size] ?? renderIcon(size: size) else { continue }
    cache[size] = pngData
    bodyData.append(contentsOf: fourCC.utf8)
    var chunkLen = UInt32(pngData.count + 8).bigEndian
    bodyData.append(Data(bytes: &chunkLen, count: 4))
    bodyData.append(pngData)
}

var icns = Data("icns".utf8)
var totalLen = UInt32(bodyData.count + 8).bigEndian
icns.append(Data(bytes: &totalLen, count: 4))
icns.append(bodyData)
try icns.write(to: URL(fileURLWithPath: outPath))
SWIFT

    TMPDIR=/tmp CLANG_MODULE_CACHE_PATH="$MODULE_CACHE" swiftc \
        -target "$TARGET" \
        -sdk "$SDK_PATH" \
        -module-cache-path "$MODULE_CACHE" \
        -framework AppKit \
        -o "$ICON_GEN_BIN" \
        "$ICON_GEN_SRC"
    "$ICON_GEN_BIN" "$ICON_OUT"
fi

echo "==> 3. Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$LAUNCHER_BIN" "$MACOS_DIR/$EXECUTABLE_NAME"
cp "$BIN_PATH" "$MACOS_DIR/${EXECUTABLE_NAME}App"
chmod +x "$MACOS_DIR/$EXECUTABLE_NAME" "$MACOS_DIR/${EXECUTABLE_NAME}App"
cp "$ICON_OUT" "$RESOURCES_DIR/AppIcon.icns"
printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

if [[ "$EMBED_AGY" == "1" ]]; then
    AGY_SRC="${AGY_SOURCE_BIN:-$HOME/.local/bin/agy}"
    if [[ ! -x "$AGY_SRC" ]]; then
        AGY_SRC="$(command -v agy || true)"
    fi
    if [[ -n "$AGY_SRC" && -x "$AGY_SRC" ]]; then
        echo "==> 3b. Embedding read-only agy CLI seed from $AGY_SRC..."
        mkdir -p "$RESOURCES_DIR/seed"
        cp -L "$AGY_SRC" "$RESOURCES_DIR/seed/agy"
        chmod +x "$RESOURCES_DIR/seed/agy"
    else
        echo "Warning: agy binary not found to embed; app will download on first launch."
    fi
else
    echo "==> 3b. Slim build (EMBED_AGY=0): skipping embedded agy seed."
fi

cat > "$CONTENTS_DIR/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>${EXECUTABLE_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.antigravity-app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUM}</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Folder</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.folder</string>
            </array>
        </dict>
    </array>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>Antigravity URL</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>antigravity</string>
                <string>agy</string>
            </array>
        </dict>
    </array>
    <key>LSMinimumSystemVersion</key>
    <string>12.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Antigravity 需要访问麦克风以支持网页端语音功能。</string>
    <key>NSCameraUsageDescription</key>
    <string>Antigravity 需要访问摄像头以支持多媒体交互功能。</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
</dict>
</plist>
PLIST

echo "==> 4. Ad-hoc signing app bundle..."
if [[ -x "$RESOURCES_DIR/seed/agy" ]]; then
    codesign --force --sign - "$RESOURCES_DIR/seed/agy" || true
fi
codesign --force --sign - "$MACOS_DIR/${EXECUTABLE_NAME}App" || true
codesign --force --sign - "$MACOS_DIR/$EXECUTABLE_NAME" || true
codesign --force --deep --sign - "$APP_BUNDLE" || true

echo "==> Done! App bundle created at: $APP_BUNDLE"
du -sh "$APP_BUNDLE"
