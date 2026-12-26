// SPDX-License-Identifier: LicenseRef-MITNC-1.0
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE

import Foundation
import IOKit.ps
import SwiftUI
import WidgetKit

// MARK: - Shared Data Models

enum WidgetControlMode: String, CaseIterable, Identifiable {
    case auto = "auto"
    case alwaysOn = "always_on"
    case alwaysOff = "always_off"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "自动"
        case .alwaysOn: return "常亮"
        case .alwaysOff: return "休眠"
        }
    }

    var subtitle: String {
        switch self {
        case .auto: return "插电醒·电池睡"
        case .alwaysOn: return "始终不休眠"
        case .alwaysOff: return "正常休眠"
        }
    }

    var modeLabel: String {
        switch self {
        case .auto: return "自动模式"
        case .alwaysOn: return "强制常亮"
        case .alwaysOff: return "休眠模式"
        }
    }

    var symbol: String {
        switch self {
        case .auto: return "bolt.badge.automatic"
        case .alwaysOn: return "cup.and.saucer.fill"
        case .alwaysOff: return "moon.zzz.fill"
        }
    }

    var url: URL {
        URL(string: "lidkeepawake://set-mode?mode=\(rawValue)")!
    }

    var accentColor: Color {
        switch self {
        case .auto: return .accentColor
        case .alwaysOn: return .green
        case .alwaysOff: return .indigo
        }
    }
}

enum WidgetPowerSource: String {
    case ac
    case battery
    case unknown

    var symbol: String {
        switch self {
        case .ac: return "bolt.fill"
        case .battery: return "battery.75"
        case .unknown: return "bolt.slash"
        }
    }

    var shortName: String {
        switch self {
        case .ac: return "插电"
        case .battery: return "电池"
        case .unknown: return "电源"
        }
    }
}

struct DaemonSnapshot: Decodable {
    let mode: String?
    let sleepDisabled: Bool?
    let powerSource: String?
    let sleepOnUnplug: Bool?
    let debounce: Double?
    let updatedAt: Double?
}

struct LidKeepAwakeEntry: TimelineEntry {
    let date: Date
    let mode: WidgetControlMode
    let sleepDisabled: Bool
    let powerSource: WidgetPowerSource
    let batteryPercent: Int?
    let daemonSynced: Bool

    var statusTitle: String {
        sleepDisabled ? "合盖不休眠" : "合盖将休眠"
    }

    var statusSubtitle: String {
        switch mode {
        case .auto:
            return powerSource == .ac ? "自动 · 插电保持在线" : "自动 · 电池正常休眠"
        case .alwaysOn:
            return "强制常亮 · 始终在线"
        case .alwaysOff:
            return "已暂停 · 默认合盖休眠"
        }
    }

    var powerBadge: String {
        if let pct = batteryPercent {
            return "\(powerSource.shortName) \(pct)%"
        }
        return powerSource == .ac ? "插电中" : (powerSource == .battery ? "电池供电" : "未知")
    }

    var statusColor: Color {
        sleepDisabled ? .green : .indigo
    }
}

// MARK: - Live State Reader (Sandbox-Safe)

enum WidgetStateReader {
    static let statePath = "/Library/Application Support/ac-clamshell-keepawake/state/state.json"
    static let configPath = "/Library/Application Support/ac-clamshell-keepawake/config.conf"

    static func readCurrentEntry() -> LidKeepAwakeEntry {
        let (livePower, batteryPct) = readLivePower()

        var mode: WidgetControlMode = .auto
        var sleepDisabled: Bool? = nil
        var daemonSynced = false

        // 1. Prefer authoritative config.conf for desired mode (instant after click)
        if let cfgText = try? String(contentsOfFile: configPath, encoding: .utf8) {
            for raw in cfgText.split(whereSeparator: \.isNewline) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("#") || line.isEmpty { continue }
                let parts = line.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    let key = parts[0].trimmingCharacters(in: .whitespaces)
                    let val = parts[1].trimmingCharacters(in: .whitespaces)
                    if key == "mode", let parsed = WidgetControlMode(rawValue: val) {
                        mode = parsed
                    }
                }
            }
        }

        // 2. Read daemon snapshot if available
        if let data = try? Data(contentsOf: URL(fileURLWithPath: statePath)),
           let snap = try? JSONDecoder().decode(DaemonSnapshot.self, from: data)
        {
            daemonSynced = true
            if let snapMode = snap.mode, let parsed = WidgetControlMode(rawValue: snapMode) {
                // Use snapshot mode if config was unreadable
                if !FileManager.default.fileExists(atPath: configPath) {
                    mode = parsed
                }
            }
            if let sd = snap.sleepDisabled {
                sleepDisabled = sd
            }
        }

        // 3. Derive effective sleepDisabled consistently with current mode & live power
        let effectiveSleepDisabled: Bool
        switch mode {
        case .alwaysOn:
            effectiveSleepDisabled = true
        case .alwaysOff:
            effectiveSleepDisabled = false
        case .auto:
            if livePower == .ac {
                effectiveSleepDisabled = true
            } else if livePower == .battery {
                effectiveSleepDisabled = false
            } else {
                effectiveSleepDisabled = sleepDisabled ?? false
            }
        }

        return LidKeepAwakeEntry(
            date: Date(),
            mode: mode,
            sleepDisabled: effectiveSleepDisabled,
            powerSource: livePower,
            batteryPercent: batteryPct,
            daemonSynced: daemonSynced
        )
    }

    private static func readLivePower() -> (WidgetPowerSource, Int?) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return (.unknown, nil)
        }

        var source: WidgetPowerSource = .unknown
        if let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? {
            if type == kIOPSACPowerValue {
                source = .ac
            } else if type == kIOPSBatteryPowerValue {
                source = .battery
            }
        }

        var pct: Int? = nil
        if let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                if let desc = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                   let cur = desc[kIOPSCurrentCapacityKey] as? Int,
                   let maxCap = desc[kIOPSMaxCapacityKey] as? Int,
                   maxCap > 0
                {
                    pct = Int((Double(cur) / Double(maxCap) * 100.0).rounded())
                    break
                }
            }
        }
        return (source, pct)
    }
}

// MARK: - Timeline Provider

struct LidKeepAwakeProvider: TimelineProvider {
    func placeholder(in context: Context) -> LidKeepAwakeEntry {
        LidKeepAwakeEntry(
            date: Date(),
            mode: .auto,
            sleepDisabled: true,
            powerSource: .ac,
            batteryPercent: 100,
            daemonSynced: true
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (LidKeepAwakeEntry) -> Void) {
        completion(WidgetStateReader.readCurrentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<LidKeepAwakeEntry>) -> Void) {
        let entry = WidgetStateReader.readCurrentEntry()
        let nextRefresh = Date().addingTimeInterval(300)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }
}

// MARK: - Widget Views

struct SmallWidgetView: View {
    let entry: LidKeepAwakeEntry
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                ZStack {
                    Circle()
                        .fill(entry.statusColor.opacity(renderingMode == .fullColor ? 0.18 : 0.12))
                        .frame(width: 36, height: 36)
                    Image(systemName: entry.sleepDisabled ? "cup.and.saucer.fill" : "moon.zzz.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(entry.statusColor)
                        .widgetAccentable()
                }

                Spacer()

                HStack(spacing: 3) {
                    Image(systemName: entry.powerSource.symbol)
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(entry.powerSource == .ac ? .green : .orange)
                    Text(entry.batteryPercent.map { "\($0)%" } ?? entry.powerSource.shortName)
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(.primary.opacity(0.07), in: Capsule())
            }

            Spacer(minLength: 8)

            HStack(spacing: 5) {
                Text(entry.statusTitle)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Circle()
                    .fill(entry.statusColor)
                    .frame(width: 7, height: 7)
                    .widgetAccentable()
            }

            Text(entry.mode.modeLabel)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.top, 2)

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                Text(entry.powerSource == .ac ? "插电状态" : "电池状态")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                Spacer()
                Text("点击控制")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .widgetURL(URL(string: "lidkeepawake://open-panel")!)
    }
}

struct MediumWidgetView: View {
    let entry: LidKeepAwakeEntry
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 11) {
                ZStack {
                    Circle()
                        .fill(entry.statusColor.opacity(renderingMode == .fullColor ? 0.18 : 0.12))
                        .frame(width: 42, height: 42)
                    Image(systemName: entry.sleepDisabled ? "cup.and.saucer.fill" : "moon.zzz.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(entry.statusColor)
                        .widgetAccentable()
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(entry.statusTitle)
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(.primary)
                        Circle()
                            .fill(entry.statusColor)
                            .frame(width: 7, height: 7)
                            .widgetAccentable()
                    }
                    Text(entry.statusSubtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 4) {
                    HStack(spacing: 4) {
                        Image(systemName: entry.powerSource.symbol)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(entry.powerSource == .ac ? .green : .orange)
                        Text(entry.powerBadge)
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(.primary)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(.primary.opacity(0.07), in: Capsule())

                    Text("合盖防休眠")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }

            HStack(spacing: 8) {
                ForEach(WidgetControlMode.allCases) { item in
                    let isSelected = (entry.mode == item)
                    Link(destination: item.url) {
                        VStack(spacing: 3) {
                            HStack(spacing: 4) {
                                Image(systemName: item.symbol)
                                    .font(.system(size: 12, weight: .semibold))
                                Text(item.title)
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            Text(item.subtitle)
                                .font(.system(size: 9.5))
                                .opacity(isSelected ? 0.88 : 0.65)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .foregroundStyle(
                            isSelected
                                ? (renderingMode == .fullColor ? Color.white : Color.primary)
                                : Color.primary
                        )
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(
                                    isSelected
                                        ? (renderingMode == .fullColor ? item.accentColor : Color.primary.opacity(0.22))
                                        : Color.primary.opacity(0.065)
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(
                                    isSelected
                                        ? Color.clear
                                        : Color.primary.opacity(0.08),
                                    lineWidth: 0.8
                                )
                        )
                    }
                    .widgetAccentable(isSelected)
                }
            }
        }
        .widgetURL(URL(string: "lidkeepawake://open-panel")!)
    }
}

struct LidKeepAwakeWidgetEntryView: View {
    let entry: LidKeepAwakeEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .systemSmall:
                SmallWidgetView(entry: entry)
            default:
                MediumWidgetView(entry: entry)
            }
        }
        .containerBackground(for: .widget) {
            ZStack {
                Color(nsColor: .windowBackgroundColor).opacity(0.35)
                LinearGradient(
                    colors: [
                        entry.statusColor.opacity(0.11),
                        Color.clear,
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
    }
}

// MARK: - Widget Entry Point

struct LidKeepAwakeWidget: Widget {
    let kind: String = "local.ac-clamshell-keepawake.widget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: LidKeepAwakeProvider()) { entry in
            LidKeepAwakeWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("合盖防休眠")
        .description("插电合盖不休眠 / 防睡眠，拔电自动休眠。中号小组件支持一键切换「自动 / 常亮 / 休眠」。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct LidKeepAwakeWidgetBundle: WidgetBundle {
    var body: some Widget {
        LidKeepAwakeWidget()
    }
}
