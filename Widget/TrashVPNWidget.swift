import AppIntents
import SwiftUI
import WidgetKit

struct VPNWidgetEntry: TimelineEntry {
    let date: Date
    let status: VPNWidgetState.ConnectionStatus
    let language: AppLanguage
}

struct VPNWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> VPNWidgetEntry {
        VPNWidgetEntry(date: Date(), status: .disconnected, language: .current)
    }

    private func currentEntry(in context: Context) -> VPNWidgetEntry {
        if context.isPreview { return placeholder(in: context) }
        let now = Date()
        let status: VPNWidgetState.ConnectionStatus
        if #available(iOSApplicationExtension 17.0, *) {
            status = VPNWidgetState.connectionStatus(now: now)
        } else {
            status = VPNWidgetState.isConnected() ? .connected : .disconnected
        }
        return VPNWidgetEntry(date: now, status: status, language: .current)
    }

    func getSnapshot(in context: Context, completion: @escaping (VPNWidgetEntry) -> Void) {
        completion(currentEntry(in: context))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<VPNWidgetEntry>) -> Void) {
        let entry = currentEntry(in: context)
        var entries = [entry]
        if case .connecting(let deadline) = entry.status {
            entries.append(VPNWidgetEntry(date: deadline, status: .disconnected, language: entry.language))
        }
        completion(Timeline(entries: entries, policy: .never))
    }
}

struct VPNWidgetView: View {
    let entry: VPNWidgetEntry
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var connected: Bool { entry.status == .connected }
    private var connecting: Bool {
        if case .connecting = entry.status { return true }
        return false
    }

    var body: some View {
        if #available(iOSApplicationExtension 17.0, *) {
            layout {
                Button(intent: ToggleVPNIntent(connect: !connected)) { powerButton }
                    .buttonStyle(.plain)
                    .disabled(connecting)
                    .accessibilityLabel(action.localized(in: entry.language))
            }
            .containerBackground(for: .widget) { Color(.secondarySystemGroupedBackground) }
        } else {
            layout { powerButton.accessibilityHidden(true) }
                .background(Color(.secondarySystemGroupedBackground))
                .widgetURL((connected ? VPNWidgetAction.disconnect : .connect).url)
        }
    }

    private var action: LocalizedText { connected ? "断开连接" : connecting ? "正在连接" : "连接 WARP" }

    private var powerButton: some View {
        ConnectionPowerButton(status: connected ? .connected : .disconnected, diameter: 74,
                              powerIconWeight: .medium, showsPowerIcon: !connecting)
            .overlay {
                Circle().trim(from: 0, to: 0.72)
                    .stroke(ConnectionPowerButton.orange, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .frame(width: 28, height: 28)
                    .rotationEffect(.degrees(connecting ? 270 : -90))
                    .opacity(connecting ? 1 : 0)
                    .animation(connecting && !reduceMotion ? .linear(duration: 1.5) : nil, value: connecting)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
    }

    private func layout<Power: View>(@ViewBuilder power: () -> Power) -> some View {
        let status: LocalizedText = connected ? "已连接" : connecting ? "正在连接" : "未连接"
        return VStack(spacing: 5) {
            power()
            Text(status.localized(in: entry.language))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(connected || connecting ? ConnectionPowerButton.orange : Color.primary)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@main
struct TrashVPNWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: VPNWidgetState.kind, provider: VPNWidgetProvider()) { entry in
            VPNWidgetView(entry: entry)
        }
        .configurationDisplayName("TrashVPN")
        .description(String(localized: "查看和切换 VPN 连接状态"))
        .supportedFamilies([.systemSmall])
    }
}
