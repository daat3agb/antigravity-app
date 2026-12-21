#!/bin/zsh
set -euo pipefail

# Builds a lightweight (~1.5 MB) shell-only Antigravity.app zip for fast in-app GitHub Release self-updates.
# Existing installations keep their managed `agy` CLI in ~/Library/Application Support/Antigravity/bin/agy,
# so self-updates do not need to re-download the 300MB CLI seed.

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
DEFAULT_VERSION="$(cat "$PROJECT_DIR/VERSION" 2>/dev/null | tr -d '[:space:]' || echo "1.5.0")"
VERSION="${APP_VERSION:-$DEFAULT_VERSION}"
ARCH="$(uname -m)"
DIST_DIR="$PROJECT_DIR/dist"
APP_BUNDLE="$DIST_DIR/Antigravity.app"
STAGE_DIR="$PROJECT_DIR/.build/update-zip-stage"
STAGED_APP="$STAGE_DIR/Antigravity.app"
ZIP_OUT="$DIST_DIR/Antigravity-${VERSION}-update-macOS12-${ARCH}.zip"

if [[ ! -d "$APP_BUNDLE" ]]; then
    echo "==> App bundle not found, building first..."
    APP_VERSION="$VERSION" "$PROJECT_DIR/build_app.sh"
fi

echo "==> Packaging lightweight shell update zip ($ZIP_OUT)..."
rm -rf "$STAGE_DIR" "$ZIP_OUT"
mkdir -p "$STAGE_DIR"

/usr/bin/ditto "$APP_BUNDLE" "$STAGED_APP"
# Strip the 300MB read-only CLI seed for fast shell-only self-updates
rm -rf "$STAGED_APP/Contents/Resources/seed"

# Re-sign the stripped app bundle so `codesign --verify --deep --strict` passes in AppSelfUpdater
codesign --force --sign - "$STAGED_APP/Contents/MacOS/AntigravityApp"
codesign --force --sign - "$STAGED_APP/Contents/MacOS/Antigravity"
codesign --force --deep --sign - "$STAGED_APP"
codesign --verify --deep --strict "$STAGED_APP"

/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$STAGED_APP" "$ZIP_OUT"
rm -rf "$STAGE_DIR"

echo "==> Done! Update zip created at: $ZIP_OUT"
ls -lh "$ZIP_OUT"
