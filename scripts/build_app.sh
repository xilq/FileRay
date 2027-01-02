#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PACKAGING_DIR="$PROJECT_DIR/Packaging"
APP_NAME="FileRay"
BUILD_DIR="$PROJECT_DIR/build"
DIST_DIR="$BUILD_DIR/dist"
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
        --release)
            BUILD_DMG=true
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
    for pattern in "FileRay" "Developer ID Application" "Apple Development"; do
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

sign_artifact() {
    local target="$1"
    local is_bundle="$2"
    local sign_flags=(--force --sign "$RESOLVED_SIGN_TARGET")

    if [ "$is_bundle" = true ]; then
        sign_flags+=(--deep)
        if [ "$RESOLVED_SIGN_TARGET" != "-" ]; then
            sign_flags+=(--options runtime)
        fi
    fi

    if [[ "$RESOLVED_SIGN_LABEL" == *"Developer ID Application"* ]]; then
        sign_flags+=(--timestamp)
    fi

    codesign "${sign_flags[@]}" "$target"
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
    export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/fileray-clang-cache}"
    export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-/tmp/fileray-swift-module-cache}"
    SWIFTPM_FLAGS=(
        -c "$CONFIG"
        --package-path "$PROJECT_DIR"
        --disable-sandbox
        --cache-path /tmp/fileray-swiftpm-cache
        --config-path /tmp/fileray-swiftpm-config
        --security-path /tmp/fileray-swiftpm-sec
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
sign_artifact "$APP_BUNDLE" true
codesign --verify --deep --strict "$APP_BUNDLE"

echo "Signature summary:"
codesign -dvv "$APP_BUNDLE" 2>&1 | awk '/^(Identifier|Authority|Signature|TeamIdentifier|Flags|CDHash)=/' || true

echo "Packaged: $APP_BUNDLE"

APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$CONTENTS_DIR/Info.plist" 2>/dev/null || echo "0.0.1")"
ARCH="$(uname -m)"
DIST_ARTIFACTS=()

if [ "$BUILD_DMG" = true ] || [ "$BUILD_ZIP" = true ]; then
    mkdir -p "$DIST_DIR"
fi

create_styled_dmg() {
    local dmg_path="$1"
    local dmg_staging
    local rw_dmg
    local mount_point=""
    local attach_dev=""
    local bg_image="$PACKAGING_DIR/dmg_background.tiff"
    local vol_icon="$PACKAGING_DIR/AppIcon.icns"

    dmg_staging="$(mktemp -d /tmp/fileray-dmg-staging.XXXXXX)"
    rw_dmg="$(mktemp -u /tmp/fileray-dmg-rw.XXXXXX).dmg"

    cleanup_dmg() {
        if [ -n "$attach_dev" ]; then
            hdiutil detach "$attach_dev" -force >/dev/null 2>&1 || true
        elif [ -n "$mount_point" ] && [ -d "$mount_point" ]; then
            hdiutil detach "$mount_point" -force >/dev/null 2>&1 || true
        fi
        rm -rf "$dmg_staging" "$rw_dmg"
    }
    trap cleanup_dmg RETURN

    cp -R "$APP_BUNDLE" "$dmg_staging/"
    ln -s /Applications "$dmg_staging/Applications"

    if [ -f "$bg_image" ]; then
        mkdir -p "$dmg_staging/.background"
        cp "$bg_image" "$dmg_staging/.background/dmg_background.tiff"
    fi

    if [ -f "$vol_icon" ]; then
        cp "$vol_icon" "$dmg_staging/.VolumeIcon.icns"
    fi

    rm -f "$dmg_path" "$rw_dmg"
    echo "Creating styled DMG: $dmg_path"

    # Build temporary read-write HFS+ DMG with headroom for Finder metadata
    hdiutil create -volname "$APP_NAME" -srcfolder "$dmg_staging" -ov -format UDRW -fs HFS+ -size 40m "$rw_dmg" >/dev/null

    local attach_out
    attach_out="$(hdiutil attach -readwrite -noverify -noautoopen "$rw_dmg")"
    attach_dev="$(printf '%s\n' "$attach_out" | awk '/^\/dev\// { print $1; exit }')"
    mount_point="$(printf '%s\n' "$attach_out" | awk -F'\t' '/\/Volumes\// { print $NF; exit }')"

    if [ -n "$mount_point" ] && [ -d "$mount_point" ]; then
        # Hide .background directory & enable custom volume icon bit
        if [ -d "$mount_point/.background" ]; then
            chflags hidden "$mount_point/.background" 2>/dev/null || true
        fi
        if [ -f "$mount_point/.VolumeIcon.icns" ]; then
            chflags hidden "$mount_point/.VolumeIcon.icns" 2>/dev/null || true
            if command -v SetFile >/dev/null 2>&1; then
                SetFile -a C "$mount_point" || true
                SetFile -a V "$mount_point/.VolumeIcon.icns" || true
            fi
        fi

        # Generate native .DS_Store directly (zero Finder/Automation permission dependency)
        CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/fileray-clang-cache}" \
        swift -module-cache-path "${SWIFTPM_MODULECACHE_OVERRIDE:-/tmp/fileray-swift-module-cache}" \
            "$PROJECT_DIR/scripts/generate_dmg_dsstore.swift" \
            "$mount_point" \
            "$APP_NAME" \
            "${APP_NAME}.app" \
            ".background/dmg_background.tiff"

        # Ensure filesystem metadata flushes cleanly before detaching
        chmod -Rf go-w "$mount_point" >/dev/null 2>&1 || true
        sync
        hdiutil detach "$attach_dev" >/dev/null
        attach_dev=""
    fi

    # Convert to maximum-compression read-only UDZO image
    hdiutil convert "$rw_dmg" -format UDZO -imagekey zlib-level=9 -o "$dmg_path" >/dev/null

    if [ "$RESOLVED_SIGN_TARGET" != "-" ]; then
        sign_artifact "$dmg_path" false
    fi

    echo "DMG created: $dmg_path"
}

if [ "$BUILD_DMG" = true ]; then
    DMG_PATH="$DIST_DIR/${APP_NAME}-${APP_VERSION}-macOS-${ARCH}.dmg"
    create_styled_dmg "$DMG_PATH"
    DIST_ARTIFACTS+=("$(basename "$DMG_PATH")")
fi

if [ "$BUILD_ZIP" = true ]; then
    ZIP_PATH="$DIST_DIR/${APP_NAME}-${APP_VERSION}-macOS-${ARCH}.zip"
    rm -f "$ZIP_PATH"
    echo "Creating ZIP: $ZIP_PATH"
    ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"
    echo "ZIP created: $ZIP_PATH"
    DIST_ARTIFACTS+=("$(basename "$ZIP_PATH")")
fi

if [ "${#DIST_ARTIFACTS[@]}" -gt 0 ]; then
    CHECKSUM_PATH="$DIST_DIR/SHA256SUMS.txt"
    (
        cd "$DIST_DIR"
        shasum -a 256 "${DIST_ARTIFACTS[@]}" > "$(basename "$CHECKSUM_PATH")"
    )
    echo "Checksums written: $CHECKSUM_PATH"
    cat "$CHECKSUM_PATH"
fi

if [ "$LAUNCH_AFTER_BUILD" = true ]; then
    pkill -x "$APP_NAME" 2>/dev/null || true
    sleep 0.3
    open "$APP_BUNDLE"
fi
