#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_BUNDLE="$SCRIPT_DIR/LidKeepAwake.app"
WIDGET_BUNDLE="$APP_BUNDLE/Contents/PlugIns/LidKeepAwakeWidget.appex"

BUILD_CACHE_DIR="$SCRIPT_DIR/.build"
MODULE_CACHE="$BUILD_CACHE_DIR/modulecache"
VFS_OVERLAY="$BUILD_CACHE_DIR/vfs-overlay.yaml"
EMPTY_MMAP="$BUILD_CACHE_DIR/empty.modulemap"

TMP_DIR="$(mktemp -d /tmp/LidKeepAwake.build.XXXXXX)"
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

ARCH="$(uname -m)"
TARGET_TRIPLE="${ARCH}-apple-macos14.0"
SDK_PATH="$(xcrun --show-sdk-path)"
mkdir -p "$MODULE_CACHE"

SWIFT_COMMON_FLAGS=(
    -O
    -target "$TARGET_TRIPLE"
    -sdk "$SDK_PATH"
    -module-cache-path "$MODULE_CACHE"
)

# Work around duplicate SwiftBridging modulemap in certain macOS CommandLineTools upgrades
# without modifying any system files.
CLT_SWIFT_INC="/Library/Developer/CommandLineTools/usr/include/swift"
if [[ -f "$CLT_SWIFT_INC/module.modulemap" && -f "$CLT_SWIFT_INC/bridging.modulemap" ]]; then
    touch "$EMPTY_MMAP"
    cat > "$VFS_OVERLAY" <<EOF
{
  "version": 0,
  "roots": [
    {
      "name": "$CLT_SWIFT_INC",
      "type": "directory",
      "contents": [
        {
          "name": "module.modulemap",
          "type": "file",
          "external-contents": "$EMPTY_MMAP"
        }
      ]
    }
  ]
}
EOF
    SWIFT_COMMON_FLAGS+=(
        -vfsoverlay "$VFS_OVERLAY"
        -Xcc -ivfsoverlay -Xcc "$VFS_OVERLAY"
    )
fi

echo "[1/5] Building background daemon ac-clamshell-keepawake (${ARCH})..."
/usr/bin/clang -O2 -Wall -Wextra -Werror \
    -framework CoreFoundation -framework IOKit \
    "$SCRIPT_DIR/ac-clamshell-keepawake.c" \
    -o "$SCRIPT_DIR/ac-clamshell-keepawake"

echo "[2/5] Generating AppIcon.icns..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" \
         "$APP_BUNDLE/Contents/Resources" \
         "$WIDGET_BUNDLE/Contents/MacOS" \
         "$WIDGET_BUNDLE/Contents/Resources"
cp "$SCRIPT_DIR/ui/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
cp "$SCRIPT_DIR/widget/Info.plist" "$WIDGET_BUNDLE/Contents/Info.plist"

/usr/bin/clang -O2 -fobjc-arc -Wall -Wextra -Werror \
    -framework Cocoa \
    "$SCRIPT_DIR/ui/gen_icon.m" \
    -o "$TMP_DIR/gen_icon"
ICONSET_PATH="$TMP_DIR/AppIcon.iconset"
"$TMP_DIR/gen_icon" "$ICONSET_PATH"
/usr/bin/iconutil -c icns "$ICONSET_PATH" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
cp "$APP_BUNDLE/Contents/Resources/AppIcon.icns" "$WIDGET_BUNDLE/Contents/Resources/AppIcon.icns"

echo "[3/5] Building menu bar host app LidKeepAwake..."
/usr/bin/swiftc "${SWIFT_COMMON_FLAGS[@]}" \
    -parse-as-library -emit-object \
    "$SCRIPT_DIR/ui/WidgetBridge.swift" \
    -o "$TMP_DIR/WidgetBridge.o"

/usr/bin/clang -O2 -fobjc-arc -Wall -Wextra -Werror \
    -target "$TARGET_TRIPLE" \
    -isysroot "$SDK_PATH" \
    -framework Cocoa -framework IOKit -framework QuartzCore -framework WidgetKit \
    -L/usr/lib/swift \
    -Xlinker -rpath -Xlinker /usr/lib/swift \
    "$SCRIPT_DIR/ui/LidKeepAwake.m" "$TMP_DIR/WidgetBridge.o" \
    -o "$APP_BUNDLE/Contents/MacOS/LidKeepAwake"

echo "[4/5] Building official WidgetKit extension LidKeepAwakeWidget.appex..."
/usr/bin/swiftc "${SWIFT_COMMON_FLAGS[@]}" \
    -parse-as-library \
    -application-extension \
    -Xlinker -e -Xlinker _NSExtensionMain \
    -framework WidgetKit -framework SwiftUI -framework Foundation -framework IOKit \
    "$SCRIPT_DIR/widget/LidKeepAwakeWidget.swift" \
    -o "$WIDGET_BUNDLE/Contents/MacOS/LidKeepAwakeWidget"

echo "[5/5] Signing bundles (inside-out with App Sandbox for WidgetKit)..."
/usr/bin/codesign --force --sign - \
    --entitlements "$SCRIPT_DIR/widget/Widget.entitlements" \
    "$WIDGET_BUNDLE/Contents/MacOS/LidKeepAwakeWidget"
/usr/bin/codesign --force --sign - \
    --entitlements "$SCRIPT_DIR/widget/Widget.entitlements" \
    "$WIDGET_BUNDLE"
/usr/bin/codesign --force --sign - \
    "$APP_BUNDLE/Contents/MacOS/LidKeepAwake"
/usr/bin/codesign --force --sign - \
    "$APP_BUNDLE"

/usr/bin/codesign --verify --deep --strict "$APP_BUNDLE"

echo "Build complete:"
ls -lh "$SCRIPT_DIR/ac-clamshell-keepawake" \
       "$APP_BUNDLE/Contents/MacOS/LidKeepAwake" \
       "$WIDGET_BUNDLE/Contents/MacOS/LidKeepAwakeWidget"
