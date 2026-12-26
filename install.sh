#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LABEL="local.ac-clamshell-keepawake"
UI_LABEL="local.ac-clamshell-keepawake.ui"

BIN_SRC="$SCRIPT_DIR/ac-clamshell-keepawake"
BIN_DST="/usr/local/libexec/ac-clamshell-keepawake"
BIN_LINK="/usr/local/bin/ac-clamshell-keepawake"

APP_SRC="$SCRIPT_DIR/LidKeepAwake.app"
APP_DST="/Applications/LidKeepAwake.app"
WIDGET_DST="${APP_DST}/Contents/PlugIns/LidKeepAwakeWidget.appex"

PLIST_SRC="$SCRIPT_DIR/${LABEL}.plist"
PLIST_DST="/Library/LaunchDaemons/${LABEL}.plist"

CONFIG_DIR="/Library/Application Support/ac-clamshell-keepawake"
STATE_DIR="${CONFIG_DIR}/state"
CONFIG_FILE="${CONFIG_DIR}/config.conf"
LOG_FILE="/var/log/ac-clamshell-keepawake.log"

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

if [[ $EUID -ne 0 ]]; then
    echo "请使用 sudo 运行安装脚本："
    echo "  sudo \"$0\""
    exit 1
fi

TARGET_USER="${SUDO_USER:-$(stat -f '%Su' /dev/console 2>/dev/null || true)}"
TARGET_HOME=""
if [[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]]; then
    TARGET_HOME="$(dscl . -read "/Users/${TARGET_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}' || true)"
fi

# Rebuild if missing or sources are newer
NEED_BUILD=0
if [[ ! -x "$BIN_SRC" || "$SCRIPT_DIR/ac-clamshell-keepawake.c" -nt "$BIN_SRC" ]]; then
    NEED_BUILD=1
fi
if [[ ! -x "$APP_SRC/Contents/MacOS/LidKeepAwake" || "$SCRIPT_DIR/ui/LidKeepAwake.m" -nt "$APP_SRC/Contents/MacOS/LidKeepAwake" ]]; then
    NEED_BUILD=1
fi
if [[ ! -x "$APP_SRC/Contents/PlugIns/LidKeepAwakeWidget.appex/Contents/MacOS/LidKeepAwakeWidget" || "$SCRIPT_DIR/widget/LidKeepAwakeWidget.swift" -nt "$APP_SRC/Contents/PlugIns/LidKeepAwakeWidget.appex/Contents/MacOS/LidKeepAwakeWidget" ]]; then
    NEED_BUILD=1
fi
if [[ "$NEED_BUILD" -eq 1 ]]; then
    if [[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]]; then
        sudo -u "$TARGET_USER" "$SCRIPT_DIR/build.sh"
    else
        "$SCRIPT_DIR/build.sh"
    fi
fi

# 1. Prepare shared config & root-owned state directory
mkdir -p "$CONFIG_DIR" "$STATE_DIR"
if [[ ! -f "$CONFIG_FILE" ]]; then
    cat > "$CONFIG_FILE" <<'EOF'
# Managed by LidKeepAwake
mode=auto
sleep_on_unplug=1
debounce=3
EOF
fi
if [[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]]; then
    chown "${TARGET_USER}:staff" "$CONFIG_DIR" "$CONFIG_FILE"
else
    chown root:wheel "$CONFIG_DIR" "$CONFIG_FILE"
fi
chown -R root:wheel "$STATE_DIR"
chmod 755 "$CONFIG_DIR" "$STATE_DIR"
chmod 644 "$CONFIG_FILE"

# 2. Stop existing daemon cleanly
if launchctl print "system/${LABEL}" >/dev/null 2>&1; then
    launchctl bootout "system/${LABEL}" 2>/dev/null || true
    sleep 0.3
fi

# 3. Install daemon binary & LaunchDaemon
install -d -m 755 -o root -g wheel /usr/local/libexec /usr/local/bin
install -m 755 -o root -g wheel "$BIN_SRC" "$BIN_DST"
ln -sf "$BIN_DST" "$BIN_LINK"

install -m 644 -o root -g wheel "$PLIST_SRC" "$PLIST_DST"
touch "$LOG_FILE"
chmod 644 "$LOG_FILE"

launchctl bootstrap system "$PLIST_DST"

# 4. Install LidKeepAwake.app (with embedded official WidgetKit extension) to /Applications
if [[ -d "$APP_SRC" ]]; then
    pkill -x LidKeepAwake 2>/dev/null || true
    pkill -x LidKeepAwakeWidget 2>/dev/null || true
    sleep 0.2
    rm -rf "$APP_DST"
    cp -R "$APP_SRC" "$APP_DST"
    chown -R root:admin "$APP_DST"
    chmod -R go+rX "$APP_DST"

    # Re-verify signature after copy
    /usr/bin/codesign --verify --deep --strict "$APP_DST"

    if [[ -n "$TARGET_USER" && -n "$TARGET_HOME" && -d "$TARGET_HOME" ]]; then
        AGENT_DIR="${TARGET_HOME}/Library/LaunchAgents"
        AGENT_PLIST="${AGENT_DIR}/${UI_LABEL}.plist"
        mkdir -p "$AGENT_DIR"
        cat > "$AGENT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${UI_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${APP_DST}/Contents/MacOS/LidKeepAwake</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
EOF
        chown "${TARGET_USER}:staff" "$AGENT_DIR" "$AGENT_PLIST"
        chmod 644 "$AGENT_PLIST"

        # Register app & official WidgetKit extension with LaunchServices / pluginkit / chronod
        sudo -u "$TARGET_USER" "$LSREGISTER" -f "$APP_DST" 2>/dev/null || true
        sudo -u "$TARGET_USER" /usr/bin/pluginkit -a "$WIDGET_DST" 2>/dev/null || true
        sudo -u "$TARGET_USER" /usr/bin/pluginkit -e use -i "local.ac-clamshell-keepawake.ui.widget" 2>/dev/null || true

        # Launch menu bar app first, then restart chronod so it queries the new widget descriptor
        sudo -u "$TARGET_USER" open -g "$APP_DST" 2>/dev/null || true
        sleep 0.5
        sudo -u "$TARGET_USER" /usr/bin/killall chronod 2>/dev/null || true
    fi
fi

sleep 2.5
echo "=== 安装完成，当前状态 ==="
"$BIN_DST" --status
echo "=== 已注册的官方小组件扩展 ==="
if [[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]]; then
    sudo -u "$TARGET_USER" /usr/bin/pluginkit -m -v -p com.apple.widgetkit-extension 2>/dev/null | grep -i "ac-clamshell-keepawake" || echo "(未在 pluginkit 中找到)"
    CHRONO_DB="${TARGET_HOME}/Library/Group Containers/group.com.apple.chronod/chronod/chrono.sql"
    if [[ -f "$CHRONO_DB" ]]; then
        DESC_COUNT="$(sudo -u "$TARGET_USER" /usr/bin/sqlite3 -readonly "$CHRONO_DB" "SELECT COUNT(*) FROM Descriptors WHERE bundleIdentifier LIKE '%ac-clamshell-keepawake%';" 2>/dev/null || echo 0)"
        echo "chronod 已收录小组件描述符数量: ${DESC_COUNT}"
    fi
fi
echo ""
echo "添加官方桌面小组件：在桌面空白处右键 ->「编辑小组件…」-> 搜索「合盖防休眠」或「合盖防睡眠」即可拖放到桌面任意位置！"
