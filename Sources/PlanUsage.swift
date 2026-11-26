import SwiftUI

struct QuotaWindow: Decodable, Equatable {
    let name: String
    let used: Double
    let reset: Double?

    var remaining: Double { min(100, max(0, 100 - used)) }

    func resetCountdown(at date: Date) -> String? {
        guard let reset else { return nil }
        let seconds = reset - date.timeIntervalSince1970
        guard seconds > 0 else { return nil }
        if seconds < 60 { return "<1m" }
        let minutes = Int(seconds / 60)
        let hours = minutes / 60
        if hours >= 24 { return hours % 24 == 0 ? "\(hours / 24)d" : "\(hours / 24)d \(hours % 24)h" }
        if hours > 0 { return minutes % 60 == 0 ? "\(hours)h" : "\(hours)h \(minutes % 60)m" }
        return "\(minutes)m"
    }
}

struct PlanReading: Decodable, Equatable {
    let observed: Double
    let windows: [QuotaWindow]

    func highest(at date: Date) -> QuotaWindow? {
        windows.filter { ($0.reset ?? .infinity) > date.timeIntervalSince1970 }
            .max { $0.used < $1.used }
    }

    func ageLabel(at date: Date) -> String? {
        let hours = (date.timeIntervalSince1970 - observed) / 3600
        guard hours >= 1 else { return nil }
        return hours < 24 ? "\(Int(hours))h" : "\(Int(hours / 24))d"
    }
}

private struct QuotaTrack: View {
    let remaining: Double?
    let color: Color

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.19))
                if let remaining, remaining > 0 {
                    Capsule().fill(color)
                        .frame(width: max(1, geometry.size.width * remaining / 100))
                }
            }
        }.frame(height: 3)
    }
}

struct PlanUsageBar: View {
    let readings: [String: PlanReading]
    @State private var expanded: NewChatApp?
    @Environment(\.colorScheme) private var scheme

    private func tint(_ app: NewChatApp) -> Color {
        switch app {
        case .codex: return ShelfPalette.rgb(scheme == .dark ? 0x8CB4EE : 0x4168A7)
        case .claude: return ShelfPalette.rgb(scheme == .dark ? 0xDC9D82 : 0xA25C42)
        case .antigravity: return ShelfPalette.rgb(scheme == .dark ? 0xB8A1DB : 0x795B9D)
        }
    }

    private func summary(_ app: NewChatApp, now: Date) -> some View {
        let reading = readings[app.rawValue]
        let quota = reading?.highest(at: now)
        let label = app == .claude ? "Claude" : app.rawValue
        let age = reading?.ageLabel(at: now)
        let value = quota.map { "\(Int($0.remaining.rounded()))%" } ?? "—"
        let countdown = quota?.resetCountdown(at: now)
        return Button { expanded = app } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                HStack(spacing: 3) {
                    Text(verbatim: value).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                    if let age, quota != nil {
                        Text(verbatim: age).font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                }
                QuotaTrack(remaining: quota?.remaining, color: age != nil ? .secondary : tint(app))
                HStack(spacing: 3) {
                    Image(systemName: "arrow.clockwise").accessibilityHidden(true)
                    Text(verbatim: countdown ?? "—").monospacedDigit()
                }.font(.system(size: 9)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(app.rawValue + " plan usage")
        .accessibilityValue(quota == nil ? "Unavailable" : value + " remaining" + (countdown.map { ", resets in " + $0 } ?? ", reset time unavailable") + (age.map { ", sample age " + $0 } ?? ""))
        .help("View " + app.rawValue + " limits and last update")
        .popover(isPresented: Binding(get: { expanded == app }, set: { if !$0 { expanded = nil } })) {
            VStack(alignment: .leading, spacing: 12) {
                Text(app.rawValue + " plan usage").font(.headline)
                if let reading {
                    ForEach(Array(reading.windows.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(item.name)
                                Spacer()
                                Text("\(Int(item.remaining.rounded()))% left").monospacedDigit()
                            }
                            QuotaTrack(remaining: item.remaining, color: tint(app))
                            if let reset = item.reset {
                                let date = Date(timeIntervalSince1970: reset)
                                Text((date > now ? "Resets " : "Reset ") + date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Divider()
                    Text("Last reported " + Date(timeIntervalSince1970: reading.observed).formatted(date: .abbreviated, time: .shortened))
                        .foregroundStyle(.secondary)
                } else {
                    Text("No usage reading available from " + app.rawValue + ".").foregroundStyle(.secondary)
                }
            }
            .font(.callout).padding(16).frame(width: 280)
        }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            VStack(alignment: .leading, spacing: 7) {
                Text("Plan remaining").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    ForEach(NewChatApp.allCases) { app in summary(app, now: context.date) }
                }
            }
            .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 10)
            .overlay(alignment: .bottom) { Divider() }
        }
    }
}
