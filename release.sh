#!/bin/zsh
set -euo pipefail

# One-command build & release helper for Antigravity.app
# Usage:
#   ./release.sh                 # Rebuild current VERSION (app + update.zip + dmg)
#   ./release.sh 1.5.1           # Bump VERSION to 1.5.1, increment BUILD_NUMBER, and build all
#   ./release.sh 1.5.1 --publish # Also commit, tag, push, and publish GitHub Release

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
ARCH="$(uname -m)"
PUBLISH=false
NEW_VERSION=""

for arg in "$@"; do
    case "$arg" in
        --publish)
            PUBLISH=true
            ;;
        -h|--help)
            echo "Usage: ./release.sh [new_version] [--publish]"
            exit 0
            ;;
        *)
            if [[ -z "$NEW_VERSION" ]]; then
                NEW_VERSION="$arg"
            fi
            ;;
    esac
done

CURRENT_VER="$(cat "$PROJECT_DIR/VERSION" 2>/dev/null | tr -d '[:space:]' || echo "1.5.0")"
CURRENT_BUILD="$(cat "$PROJECT_DIR/BUILD_NUMBER" 2>/dev/null | tr -d '[:space:]' || echo "12")"

if [[ -n "$NEW_VERSION" ]]; then
    VERSION="$NEW_VERSION"
    BUILD_NUM="$((CURRENT_BUILD + 1))"
    echo "$VERSION" > "$PROJECT_DIR/VERSION"
    echo "$BUILD_NUM" > "$PROJECT_DIR/BUILD_NUMBER"
    echo "==> Bumped VERSION to $VERSION (Build $BUILD_NUM)"
else
    VERSION="$CURRENT_VER"
    BUILD_NUM="$CURRENT_BUILD"
    echo "==> Building VERSION $VERSION (Build $BUILD_NUM)"
fi

mkdir -p "$PROJECT_DIR/.build"
BUILD_LOCK="$PROJECT_DIR/.build/.building"
touch "$BUILD_LOCK"
trap 'rm -f "$BUILD_LOCK"' EXIT

APP_VERSION="$VERSION" APP_BUILD="$BUILD_NUM" "$PROJECT_DIR/build_app.sh"
APP_VERSION="$VERSION" "$PROJECT_DIR/build_update_zip.sh"
APP_VERSION="$VERSION" "$PROJECT_DIR/build_dmg.sh"

DMG_FILE="$PROJECT_DIR/dist/Antigravity-${VERSION}-macOS12-${ARCH}.dmg"
ZIP_FILE="$PROJECT_DIR/dist/Antigravity-${VERSION}-update-macOS12-${ARCH}.zip"

echo ""
echo "==> Artifacts ready:"
ls -lh "$DMG_FILE" "$ZIP_FILE"

if [[ "$PUBLISH" == true ]]; then
    echo ""
    echo "==> Publishing v$VERSION to GitHub..."
    cd "$PROJECT_DIR"
    git add -A
    if ! git diff --cached --quiet; then
        git commit -m "release: v${VERSION} (Build ${BUILD_NUM})"
    fi
    git tag -f -a "v${VERSION}" -m "Antigravity v${VERSION} for macOS 12+"
    git push origin main
    git push origin "v${VERSION}" --force
    gh release create "v${VERSION}" "$DMG_FILE" "$ZIP_FILE" \
        --title "Antigravity v${VERSION} (macOS 12+)" \
        --generate-notes
    echo "==> Published GitHub Release v${VERSION}!"
fi
