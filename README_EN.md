# LidKeepAwake

English | [简体中文](README.md)

A minimal, zero-dependency native macOS utility that **keeps your MacBook awake and connected to the network with the lid closed on AC power (no external display required), while automatically restoring normal lid-close sleep on battery power**.

Includes a **Menu Bar Control Center** and an **official macOS WidgetKit Desktop Widget** (Small & Medium sizes, natively placeable anywhere on your desktop or Notification Center).

<p align="center">
  <img src="assets/desktop-widget.jpg" alt="LidKeepAwake Official macOS Desktop Widget" width="680" />
</p>

---

## Why LidKeepAwake?

On macOS, `sudo pmset -a disablesleep 1` is a global setting — it cannot be configured separately for AC and Battery power. Leaving it enabled lets your MacBook stay online with the lid closed without an external monitor, but unplugging it and putting it in a backpack will keep it running and overheating.

**LidKeepAwake** solves this cleanly using native macOS event notifications:

- **AC Power → Stay Awake**: Instantly sets `pmset -a disablesleep 1` so closing the lid only turns off the display while background tasks and Wi-Fi stay alive.
- **Battery Power → Sleep Normally**: After a configurable debounce delay (default 3s, preventing false triggers during USB-C PD charger renegotiation), restores `pmset -a disablesleep 0`.
- **Safe Bag Protection**: If you unplug power while the lid is already closed, it automatically triggers `pmset sleepnow` after confirmation so your Mac won't overheat in your bag.
- **Wake Re-Sync**: Automatically reconciles power state upon waking from sleep in case power changed while asleep.
- **Event-Driven & Ultra-Light**: Pure C + IOKit daemon (~55 KB, zero polling) + native Cocoa/SwiftUI companion app & WidgetKit extension. Builds with just Apple Command Line Tools — full Xcode is not required.

---

## Controls

### 1. Official macOS Desktop Widget (WidgetKit)
After installation, right-click your desktop → **Edit Widgets…** and search for **合盖防休眠** (or **LidKeepAwake**):
- **Medium Widget**: Shows live lid-sleep status, power source, and battery percentage, with 3 one-click mode buttons (**Auto / Always On / Sleep**) that switch modes without password prompts.
- **Small Widget**: Compact status card; clicking opens the menu bar control panel.

### 2. Menu Bar Control Center
- Live status icon in the menu bar: **Coffee Cup** = lid-closed keep-awake active, **Moon** = normal sleep enabled.
- Left-click to open the full control popover:
  - Switch between **Auto**, **Always On**, and **Sleep**
  - Toggle "Sleep immediately when unplugged with lid closed"
  - Configure unplug debounce delay (`0s / 3s / 5s / 10s`)
  - Toggle Launch at Login & inspect recent status transition logs
- Quitting the menu bar UI leaves the background `LaunchDaemon` running uninterrupted.

---

## Requirements

- **macOS 14.0+** (Sonoma or newer, Apple Silicon & Intel)
- **Xcode Command Line Tools** (`xcode-select --install`)

---

## Quick Install

```bash
git clone https://github.com/huixionghexiyi/LidKeepAwake.git
cd LidKeepAwake
sudo ./install.sh
```

The installer builds the daemon, host app, and sandboxed WidgetKit extension, installs `/Applications/LidKeepAwake.app` and the `LaunchDaemon`, registers the widget with macOS `chronod`, and verifies widget descriptor ingestion.

---

## Useful Commands

```bash
# Inspect current mode, power source, lid state, SleepDisabled, and daemon status
ac-clamshell-keepawake --status

# Watch live transition logs
tail -f /var/log/ac-clamshell-keepawake.log

# Build only (without installing)
./build.sh

# Completely uninstall and restore default macOS sleep behavior (disablesleep=0)
sudo ./uninstall.sh
```

---

## License

[MIT License](LICENSE)
