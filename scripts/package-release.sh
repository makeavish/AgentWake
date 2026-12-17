#!/usr/bin/env bash
set -euo pipefail

APP_NAME="AgentWake"
BUNDLE_ID="com.makeavish.AgentWake"
MIN_SYSTEM_VERSION="13.0"
HOOK_ADAPTER_NAME="AgentWakeHookAdapter"
HELPER_NAME="AgentWakeHelper"
HELPER_LABEL="com.makeavish.AgentWake.LidHelper"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUTPUT_DIR="$ROOT_DIR/.build/release-artifacts"
VERSION=""
SIGN_MODE="ad-hoc"
ALLOW_DIRTY=false
REUSE_HELPER=""
REUSE_HELPER_SHA256=""

usage() {
    cat <<'EOF'
Usage: scripts/package-release.sh --version VERSION [--output-dir DIR] [--no-sign] [--allow-dirty]
                                  [--reuse-helper FILE SHA256]

Builds a release AgentWake.app bundle and ZIP artifact.

VERSION may be v0.1.0 or 0.1.0. The app bundle version uses the numeric form.
The release artifact bundles the privileged helper, but does not register or
activate it during packaging.

For app-only releases, --reuse-helper takes the signed helper from a verified
earlier release and its expected SHA-256. Use only when the helper and its
dependencies are unchanged. The default is to build a new helper.
EOF
}

require_clean_dir_target() {
    local path="$1"
    if [[ -L "$path" ]]; then
        echo "Output directory must not be a symlink: $path" >&2
        exit 2
    fi
    if [[ -e "$path" && ! -d "$path" ]]; then
        echo "Output path exists and is not a directory: $path" >&2
        exit 2
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            VERSION="${2:-}"
            shift 2
            ;;
        --output-dir)
            OUTPUT_DIR="${2:-}"
            shift 2
            ;;
        --no-sign)
            SIGN_MODE="none"
            shift
            ;;
        --allow-dirty)
            ALLOW_DIRTY=true
            shift
            ;;
        --reuse-helper)
            if [[ ! -f "${2:-}" || ! "${3:-}" =~ ^[a-f0-9]{64}$ ]]; then
                echo "--reuse-helper requires a helper file and its SHA-256" >&2
                exit 2
            fi
            REUSE_HELPER="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
            REUSE_HELPER_SHA256="$3"
            shift 3
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [[ -z "$VERSION" ]]; then
    echo "--version is required" >&2
    usage >&2
    exit 2
fi

if [[ ! "$VERSION" =~ ^v?[0-9]+[.][0-9]+[.][0-9]+$ ]]; then
    echo "Version must look like v0.1.0 or 0.1.0: $VERSION" >&2
    exit 2
fi

SHORT_VERSION="${VERSION#v}"
TAG_VERSION="v$SHORT_VERSION"
if [[ "$ALLOW_DIRTY" != true && -n "$(git -C "$ROOT_DIR" status --porcelain)" ]]; then
    echo "Refusing to package from a dirty working tree. Commit changes first, or pass --allow-dirty for local smoke artifacts only." >&2
    exit 2
fi
BUILD_VERSION="$(git -C "$ROOT_DIR" rev-list --count HEAD 2>/dev/null || date -u +%Y%m%d%H%M)"
GIT_COMMIT="$(git -C "$ROOT_DIR" rev-parse HEAD 2>/dev/null || echo unknown)"
GIT_SHORT_COMMIT="$(git -C "$ROOT_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"

require_clean_dir_target "$OUTPUT_DIR"
mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"

ARTIFACT_ROOT="$OUTPUT_DIR/$APP_NAME-$TAG_VERSION"
APP_BUNDLE="$ARTIFACT_ROOT/$APP_NAME.app"
APP_CONTENTS="$APP_BUNDLE/Contents"
APP_MACOS="$APP_CONTENTS/MacOS"
APP_RESOURCES="$APP_CONTENTS/Resources"
APP_PRIVILEGED_HELPER_TOOLS="$APP_CONTENTS/Library/PrivilegedHelperTools"
APP_BINARY="$APP_MACOS/$APP_NAME"
HOOK_ADAPTER_BINARY="$APP_MACOS/$HOOK_ADAPTER_NAME"
HELPER_BINARY="$APP_PRIVILEGED_HELPER_TOOLS/$HELPER_NAME"
INFO_PLIST="$APP_CONTENTS/Info.plist"
APP_ICON_SOURCE="$ROOT_DIR/Resources/AgentWake.icns"
APP_ICON_NAME="AgentWake"
ZIP_PATH="$OUTPUT_DIR/$APP_NAME-$TAG_VERSION-macos.zip"
SHA_PATH="$ZIP_PATH.sha256"
MANIFEST_PATH="$OUTPUT_DIR/$APP_NAME-$TAG_VERSION-manifest.txt"

if [[ -e "$ARTIFACT_ROOT" || -e "$ZIP_PATH" || -e "$SHA_PATH" || -e "$MANIFEST_PATH" ]]; then
    echo "Release artifact already exists for $TAG_VERSION in $OUTPUT_DIR" >&2
    exit 2
fi

cd "$ROOT_DIR"

swift build -c release --product "$APP_NAME"
swift build -c release --product "$HOOK_ADAPTER_NAME"
if [[ -z "$REUSE_HELPER" ]]; then
    swift build -c release --product "$HELPER_NAME"
fi
BUILD_DIR="$(swift build -c release --show-bin-path)"

mkdir -p "$APP_MACOS" "$APP_RESOURCES" "$APP_PRIVILEGED_HELPER_TOOLS"
cp "$BUILD_DIR/$APP_NAME" "$APP_BINARY"
cp "$BUILD_DIR/$HOOK_ADAPTER_NAME" "$HOOK_ADAPTER_BINARY"
cp "${REUSE_HELPER:-$BUILD_DIR/$HELPER_NAME}" "$HELPER_BINARY"
chmod +x "$APP_BINARY" "$HOOK_ADAPTER_BINARY" "$HELPER_BINARY"
if [[ -n "$REUSE_HELPER" ]]; then
    if [[ "$(/usr/bin/shasum -a 256 "$HELPER_BINARY" | awk '{print $1}')" != "$REUSE_HELPER_SHA256" ]]; then
        echo "Reused helper SHA-256 mismatch" >&2
        exit 2
    fi
    /usr/bin/codesign --verify --strict "$HELPER_BINARY"
fi
cp "$APP_ICON_SOURCE" "$APP_RESOURCES/$APP_ICON_NAME.icns"
# Keep relative links and screenshots in the bundled documentation usable.
mkdir -p "$APP_RESOURCES/docs/assets"
cp "$ROOT_DIR"/{LICENSE,README.md,CHANGELOG.md} "$APP_RESOURCES/"
cp "$ROOT_DIR/docs"/{user-guide,architecture,development,testing,codex-native-hooks,power-validation}.md "$APP_RESOURCES/docs/"
cp "$ROOT_DIR/docs/assets"/{icon,welcome-dark,welcome-light,desk-session}.png "$APP_RESOURCES/docs/assets/"

cat >"$INFO_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>$APP_NAME</string>
  <key>CFBundleIdentifier</key>
  <string>$BUNDLE_ID</string>
  <key>CFBundleIconFile</key>
  <string>$APP_ICON_NAME</string>
  <key>CFBundleName</key>
  <string>$APP_NAME</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$SHORT_VERSION</string>
  <key>CFBundleVersion</key>
  <string>$BUILD_VERSION</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.developer-tools</string>
  <key>LSMinimumSystemVersion</key>
  <string>$MIN_SYSTEM_VERSION</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHumanReadableCopyright</key>
  <string>Copyright © 2026 Vishal Sharma. All rights reserved.</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
PLIST

/usr/bin/plutil -lint "$INFO_PLIST" >/dev/null

if [[ "$SIGN_MODE" == "ad-hoc" ]]; then
    /usr/bin/codesign --force --sign - --timestamp=none "$APP_BINARY" >/dev/null
    /usr/bin/codesign --force --sign - --timestamp=none "$HOOK_ADAPTER_BINARY" >/dev/null
    if [[ -z "$REUSE_HELPER" ]]; then
        /usr/bin/codesign --force --sign - --timestamp=none "$HELPER_BINARY" >/dev/null
    fi
    /usr/bin/codesign --force --sign - --timestamp=none "$APP_BUNDLE" >/dev/null
    /usr/bin/codesign --verify --strict "$APP_BUNDLE" >/dev/null
fi

(
    cd "$ARTIFACT_ROOT"
    /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP_NAME.app" "$ZIP_PATH"
)

(
    cd "$OUTPUT_DIR"
    /usr/bin/shasum -a 256 "${ZIP_PATH##*/}" >"$SHA_PATH"
)

cat >"$MANIFEST_PATH" <<EOF
artifactFormat=agentwake-release-artifact-v1
appName=$APP_NAME
bundleIdentifier=$BUNDLE_ID
version=$TAG_VERSION
shortVersion=$SHORT_VERSION
buildVersion=$BUILD_VERSION
gitCommit=$GIT_COMMIT
gitShortCommit=$GIT_SHORT_COMMIT
signing=$SIGN_MODE
dirtyTree=$ALLOW_DIRTY
bagMode=helper-backed
helperBundled=true
helperSHA256=$(/usr/bin/shasum -a 256 "$HELPER_BINARY" | awk '{print $1}')
helperInstalled=false
helperLabel=$HELPER_LABEL
helperBinary=$HELPER_BINARY
zipPath=$ZIP_PATH
sha256Path=$SHA_PATH
appBundle=$APP_BUNDLE
EOF

printf 'Release artifact written:\n'
printf '  app: %s\n' "$APP_BUNDLE"
printf '  zip: %s\n' "$ZIP_PATH"
printf '  sha256: %s\n' "$SHA_PATH"
printf '  manifest: %s\n' "$MANIFEST_PATH"
