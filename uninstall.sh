#!/usr/bin/env bash
set -euo pipefail

LABEL="local.ac-clamshell-keepawake"
UI_LABEL="local.ac-clamshell-keepawake.ui"

BIN_DST="/usr/local/libexec/ac-clamshell-keepawake"
BIN_LINK="/usr/local/bin/ac-clamshell-keepawake"
APP_DST="/Applications/LidKeepAwake.app"
PLIST_DST="/Library/LaunchDaemons/${LABEL}.plist"
CONFIG_DIR="/Library/Application Support/ac-clamshell-keepawake"
LOG_FILE="/var/log/ac-clamshell-keepawake.log"

if [[ $EUID -ne 0 ]]; then
    echo "请使用 sudo 运行卸载脚本："
    echo "  sudo \"$0\""
    exit 1
fi

TARGET_USER="${SUDO_USER:-$(stat -f '%Su' /dev/console 2>/dev/null || true)}"
TARGET_HOME=""
if [[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]]; then
    TARGET_HOME="$(dscl . -read "/Users/${TARGET_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}' || true)"
fi

# Stop UI app, unregister official WidgetKit extension & remove login agent
pkill -x LidKeepAwake 2>/dev/null || true
pkill -x LidKeepAwakeWidget 2>/dev/null || true
if [[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]]; then
    sudo -u "$TARGET_USER" /usr/bin/pluginkit -r "${APP_DST}/Contents/PlugIns/LidKeepAwakeWidget.appex" 2>/dev/null || true
fi
if [[ -n "$TARGET_HOME" ]]; then
    rm -f "${TARGET_HOME}/Library/LaunchAgents/${UI_LABEL}.plist"
fi
rm -rf "$APP_DST"
if [[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]]; then
    sudo -u "$TARGET_USER" /usr/bin/killall chronod 2>/dev/null || true
fi

# Stop daemon & remove files
launchctl bootout "system/${LABEL}" 2>/dev/null || true
rm -f "$PLIST_DST" "$BIN_DST" "$BIN_LINK" "$LOG_FILE"
rm -rf "$CONFIG_DIR"

# Restore default macOS sleep behavior
/usr/bin/pmset -a disablesleep 0

echo "已完全卸载后台服务与前端小组件，并恢复默认休眠设置 (disablesleep=0)。"
/usr/bin/pmset -g | grep -E "SleepDisabled|sleep" | head -n 5
