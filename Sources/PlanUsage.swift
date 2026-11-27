import SwiftUI

struct QuotaWindow: Decodable, Equatable {
    let name: String
    let used: Double
    let reset: Double?
    var period: String? = nil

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

    func summaryWindow(for app: NewChatApp, at date: Date) -> QuotaWindow? {
        windows.filter { window in
            guard (window.reset ?? .infinity) > date.timeIntervalSince1970 else { return false }
            return app != .antigravity || window.period == "weekly" || window.period == "7d"
        }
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

struct WeeklyTokens: Decodable, Equatable {
    let observed: Double
    let totals: [String: Int64]
    let cached: Int64
    let partial: [String]
    var total: Int64 { totals.values.reduce(0, +) }
    var badge: String {
        if total == 0 && !partial.isEmpty { return "—" }
        let count = total.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
        return partial.isEmpty ? count : "≥" + count
    }
}

struct PlanUsageBar: View {
    let readings: [String: PlanReading]
    var weekly: WeeklyTokens? = nil
    var compact = false
    @State private var showingWeekly = false
    @State private var expanded: NewChatApp?
    @Environment(\.colorScheme) private var scheme

    private func tint(_ app: NewChatApp) -> Color {
        switch app {
        case .opencode: return ShelfPalette.rgb(scheme == .dark ? 0xBED3C6 : 0x446555)
        case .codex: return ShelfPalette.rgb(scheme == .dark ? 0x8CB4EE : 0x4168A7)
        case .claude: return ShelfPalette.rgb(scheme == .dark ? 0xDC9D82 : 0xA25C42)
        case .antigravity: return ShelfPalette.rgb(scheme == .dark ? 0xB8A1DB : 0x795B9D)
        }
    }

    private func summary(_ app: NewChatApp, now: Date, tight: Bool, stacked: Bool) -> some View {
        let reading = readings[app.rawValue]
        let quota = reading?.summaryWindow(for: app, at: now)
        let age = reading?.ageLabel(at: now)
        let value = quota.map { "\(Int($0.remaining.rounded()))%" } ?? "—"
        let countdown = quota?.resetCountdown(at: now)
        let detail = [app.rawValue, quota?.name, quota.map { _ in value + " left" },
                      countdown.map { "Resets in " + $0 }, age.map { "Updated " + $0 + " ago" }]
            .compactMap { $0 }.joined(separator: " · ")
        return Button { expanded = app } label: {
            let layout = stacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: tight ? 1 : 2))
            layout {
                if let icon = SourceIcons.icons[app.bundle] {
                    Image(nsImage: icon).resizable().frame(width: tight ? 10 : 12, height: tight ? 10 : 12)
                } else {
                    Text(String(app.rawValue.prefix(1))).font(.system(size: 10, weight: .bold))
                        .foregroundStyle(tint(app))
                }
                Text(verbatim: value).font(.system(size: tight ? 9.5 : 10, weight: .medium)).monospacedDigit()
            }.fixedSize().padding(.horizontal, tight ? 0 : 1).frame(height: 22)
             .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(app.rawValue + " plan remaining")
        .accessibilityValue(quota == nil ? "Unavailable" : detail)
        .help(quota == nil ? app.rawValue + " · No current quota reading" : detail)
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

    private var tokenButton: some View {
        Button { showingWeekly = true } label: {
            let period = Text("7d").font(.system(size: compact ? 8 : 10)).foregroundStyle(.secondary)
            let amount = Text(verbatim: weekly?.badge ?? "…").font(.system(size: 10, weight: .semibold)).monospacedDigit()
            Group {
                if compact { VStack(spacing: 0) { period; amount } }
                else { HStack(spacing: 3) { period; amount } }
            }.fixedSize().frame(height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Tokens used in the last 7 days")
        .accessibilityLabel("Tokens used in the last seven days")
        .accessibilityValue(weekly?.badge ?? "Calculating")
        .popover(isPresented: $showingWeekly) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Tokens · Last 7 days").font(.headline)
                if let weekly {
                    Text(weekly.total.formatted()).font(.title2.weight(.semibold)).monospacedDigit()
                    ForEach(NewChatApp.allCases) { app in
                        HStack {
                            Text(app.rawValue)
                            Spacer()
                            Text((weekly.totals[app.rawValue] ?? 0).formatted()).monospacedDigit()
                        }
                    }
                    Divider()
                    if weekly.total > 0 {
                        let fraction = Double(weekly.cached) / Double(weekly.total)
                        Text(fraction.formatted(.percent.precision(.fractionLength(1))) + " cached input")
                    }
                    if !weekly.partial.isEmpty {
                        Text("Incomplete history · " + weekly.partial.joined(separator: ", "))
                    }
                    Text("Updated " + Date(timeIntervalSince1970: weekly.observed).formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                } else { Text("Counting recorded usage…").foregroundStyle(.secondary) }
            }.font(.callout).padding(16).frame(width: 252)
        }
    }

    private func toolbar(at now: Date, tight: Bool, stacked: Bool = false) -> some View {
        HStack(spacing: tight ? 1 : (compact ? 2 : 5)) {
            ForEach(NewChatApp.allCases.filter { $0 != .opencode || readings[$0.rawValue] != nil }) { app in
                summary(app, now: now, tight: tight, stacked: stacked)
            }
            Rectangle().fill(.secondary.opacity(0.3)).frame(width: 1, height: 12)
            tokenButton
        }.fixedSize()
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            ViewThatFits(in: .horizontal) {
                toolbar(at: context.date, tight: false)
                toolbar(at: context.date, tight: true)
                toolbar(at: context.date, tight: true, stacked: true)
            }
        }
    }
}
