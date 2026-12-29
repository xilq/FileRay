#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PACKAGING_DIR="$PROJECT_DIR/Packaging"
APP_NAME="Anything"
BUILD_DIR="$PROJECT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

CONFIG="release"
LAUNCH_AFTER_BUILD=false
SIGN_ONLY=false
FORCE_ADHOC=false
LIST_IDENTITIES=false
BUILD_DMG=false
BUILD_ZIP=false

for arg in "$@"; do
    case "$arg" in
        debug|release)
            CONFIG="$arg"
            ;;
        --launch|-l)
            LAUNCH_AFTER_BUILD=true
            ;;
        --sign-only)
            SIGN_ONLY=true
            ;;
        --adhoc)
            FORCE_ADHOC=true
            ;;
        --list-identities)
            LIST_IDENTITIES=true
            ;;
        --dmg)
            BUILD_DMG=true
            ;;
        --zip)
            BUILD_ZIP=true
            ;;
    esac
done

list_valid_identities() {
    security find-identity -v -p codesigning 2>/dev/null | awk '
        /^[[:space:]]*[0-9]+\)[[:space:]]+[0-9A-Fa-f]{40}[[:space:]]+"/ {
            hash = $2
            name = $0
            sub(/^[^"]*"/, "", name)
            sub(/"[^"]*$/, "", name)
            print hash "\t" name
        }
    ' || true
}

RESOLVED_SIGN_TARGET=""
RESOLVED_SIGN_LABEL=""
RESOLVED_SIGN_REASON=""

resolve_signing_identity() {
    local identities
    identities="$(list_valid_identities)"

    if [ "$FORCE_ADHOC" = true ] || [ "${SIGN_IDENTITY:-}" = "-" ]; then
        RESOLVED_SIGN_TARGET="-"
        RESOLVED_SIGN_LABEL="ad-hoc (-)"
        RESOLVED_SIGN_REASON="explicitly requested"
        return 0
    fi

    if [ -n "${SIGN_IDENTITY:-}" ]; then
        local matched
        matched="$(printf '%s\n' "$identities" | awk -F'\t' -v req="$SIGN_IDENTITY" '
            $1 == req || $2 == req { print $1 "\t" $2; exit }
        ')"
        if [ -n "$matched" ]; then
            RESOLVED_SIGN_TARGET="$(printf '%s' "$matched" | cut -f1)"
            RESOLVED_SIGN_LABEL="$(printf '%s' "$matched" | cut -f2)"
            RESOLVED_SIGN_REASON="SIGN_IDENTITY env"
        else
            RESOLVED_SIGN_TARGET="$SIGN_IDENTITY"
            RESOLVED_SIGN_LABEL="$SIGN_IDENTITY"
            RESOLVED_SIGN_REASON="SIGN_IDENTITY env (passthrough)"
        fi
        return 0
    fi

    if [ -z "$identities" ]; then
        RESOLVED_SIGN_TARGET="-"
        RESOLVED_SIGN_LABEL="ad-hoc (-)"
        RESOLVED_SIGN_REASON="no accessible keychain identity in current environment"
        return 0
    fi

    local picked=""
    local pattern=""
    for pattern in "Anything" "Developer ID Application" "Apple Development"; do
        picked="$(printf '%s\n' "$identities" | awk -F'\t' -v pat="$pattern" '
            index($2, pat) > 0 { print $1 "\t" $2; exit }
        ')"
        if [ -n "$picked" ]; then
            RESOLVED_SIGN_REASON="auto-detected ($pattern)"
            break
        fi
    done

    if [ -z "$picked" ]; then
        picked="$(printf '%s\n' "$identities" | head -n 1)"
        RESOLVED_SIGN_REASON="auto-detected (first valid keychain identity)"
    fi

    RESOLVED_SIGN_TARGET="$(printf '%s' "$picked" | cut -f1)"
    RESOLVED_SIGN_LABEL="$(printf '%s' "$picked" | cut -f2)"
}

if [ "$LIST_IDENTITIES" = true ]; then
    echo "Available code signing identities:"
    IDENTITIES_FOUND="$(list_valid_identities)"
    if [ -z "$IDENTITIES_FOUND" ]; then
        echo "  (none accessible in current environment)"
    else
        printf '%s\n' "$IDENTITIES_FOUND" | awk -F'\t' '{ printf "  - %s  \"%s\"\n", $1, $2 }'
    fi
    resolve_signing_identity
    echo "Selected identity: $RESOLVED_SIGN_LABEL [$RESOLVED_SIGN_TARGET] ($RESOLVED_SIGN_REASON)"
    exit 0
fi

if [ "$SIGN_ONLY" = false ]; then
    export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/anything-clang-cache}"
    export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-/tmp/anything-swift-module-cache}"
    SWIFTPM_FLAGS=(
        -c "$CONFIG"
        --package-path "$PROJECT_DIR"
        --disable-sandbox
        --cache-path /tmp/anything-swiftpm-cache
        --config-path /tmp/anything-swiftpm-config
        --security-path /tmp/anything-swiftpm-sec
    )

    echo "Building $APP_NAME ($CONFIG)..."
    swift build "${SWIFTPM_FLAGS[@]}"

    BIN_DIR="$(swift build "${SWIFTPM_FLAGS[@]}" --show-bin-path)"
    BIN_PATH="$BIN_DIR/$APP_NAME"
    RESOURCE_BUNDLE="$BIN_DIR/${APP_NAME}_${APP_NAME}.bundle"

    rm -rf "$APP_BUNDLE"
    mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

    cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
    chmod +x "$MACOS_DIR/$APP_NAME"

    if [ -d "$RESOURCE_BUNDLE" ]; then
        cp -R "$RESOURCE_BUNDLE" "$RESOURCES_DIR/"
    fi

    if [ -f "$PACKAGING_DIR/AppIcon.icns" ]; then
        cp "$PACKAGING_DIR/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
    fi

    cp "$PACKAGING_DIR/Info.plist" "$CONTENTS_DIR/Info.plist"
else
    if [ ! -d "$APP_BUNDLE" ]; then
        echo "Error: $APP_BUNDLE does not exist. Run without --sign-only first." >&2
        exit 1
    fi
fi

resolve_signing_identity
echo "Signing $APP_BUNDLE with $RESOLVED_SIGN_LABEL [$RESOLVED_SIGN_TARGET] ($RESOLVED_SIGN_REASON)..."
codesign --force --deep --sign "$RESOLVED_SIGN_TARGET" "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "Signature summary:"
codesign -dvv "$APP_BUNDLE" 2>&1 | awk '/^(Identifier|Authority|Signature|TeamIdentifier|CDHash)=/' || true

echo "Packaged: $APP_BUNDLE"

APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$CONTENTS_DIR/Info.plist" 2>/dev/null || echo "0.0.1")"
ARCH="$(uname -m)"

if [ "$BUILD_DMG" = true ]; then
    DMG_PATH="$BUILD_DIR/${APP_NAME}-${APP_VERSION}-macOS-${ARCH}.dmg"
    DMG_STAGING="$(mktemp -d /tmp/anything-dmg-staging.XXXXXX)"
    trap 'rm -rf "$DMG_STAGING"' EXIT
    cp -R "$APP_BUNDLE" "$DMG_STAGING/"
    ln -s /Applications "$DMG_STAGING/Applications"
    rm -f "$DMG_PATH"
    echo "Creating DMG: $DMG_PATH"
    hdiutil create -volname "$APP_NAME" -srcfolder "$DMG_STAGING" -ov -format UDZO "$DMG_PATH" >/dev/null
    rm -rf "$DMG_STAGING"
    trap - EXIT
    echo "DMG created: $DMG_PATH"
    shasum -a 256 "$DMG_PATH"
fi

if [ "$BUILD_ZIP" = true ]; then
    ZIP_PATH="$BUILD_DIR/${APP_NAME}-${APP_VERSION}-macOS-${ARCH}.zip"
    rm -f "$ZIP_PATH"
    echo "Creating ZIP: $ZIP_PATH"
    ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"
    echo "ZIP created: $ZIP_PATH"
    shasum -a 256 "$ZIP_PATH"
fi

if [ "$LAUNCH_AFTER_BUILD" = true ]; then
    pkill -x "$APP_NAME" 2>/dev/null || true
    sleep 0.3
    open "$APP_BUNDLE"
fi
