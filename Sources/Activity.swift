import SwiftUI
import Charts

enum ShelfInteraction {
    case shelf, launcherClick, launcherReturn, launcherNumber(Int), recentShortcut(Int), link

    var label: String {
        switch self {
        case .shelf: return "Shelf row"
        case .launcherClick: return "Launcher row"
        case .launcherReturn: return "Launcher Return"
        case .launcherNumber(let number): return "Launcher ⌃\(number)"
        case .recentShortcut(let number): return "Global ⌘⇧\(number)"
        case .link: return "Chat link"
        }
    }
}

enum ActivityAction: String, Codable { case selectChat, openLauncher, requestNewChat }

struct ActivityCount: Codable, Equatable {
    let day: String
    let action: ActivityAction
    let app: String?
    let source: String?
    var count: Int
}

@MainActor final class ShelfActivity: ObservableObject {
    static let shared = ShelfActivity()
    private let defaults: UserDefaults
    private let countsKey = "localActivityCounts.v1"
    @Published private(set) var counts: [ActivityCount]
    @Published private(set) var enabled: Bool

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: "recordShelfActivity")
        counts = defaults.data(forKey: countsKey).flatMap { try? JSONDecoder().decode([ActivityCount].self, from: $0) } ?? []
        prune()
    }

    static func day(_ date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    static func week(ending now: Date) -> [Date] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        return (-6...0).compactMap { calendar.date(byAdding: .day, value: $0, to: today) }
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        defaults.set(value, forKey: "recordShelfActivity")
    }

    func clear() {
        counts = []
        defaults.removeObject(forKey: countsKey)
    }

    func prune(now: Date = Date()) {
        let days = Set(Self.week(ending: now).map(Self.day))
        let kept = counts.filter { days.contains($0.day) }
        if kept != counts { counts = kept; save() }
    }

    func record(_ action: ActivityAction, app: NewChatApp? = nil, source: ShelfInteraction? = nil, now: Date = Date()) {
        guard enabled else { return }
        prune(now: now)
        let day = Self.day(now)
        if let index = counts.firstIndex(where: {
            $0.day == day && $0.action == action && $0.app == app?.rawValue && $0.source == source?.label
        }) {
            counts[index].count += 1
        } else {
            counts.append(ActivityCount(day: day, action: action, app: app?.rawValue, source: source?.label, count: 1))
        }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(counts) { defaults.set(data, forKey: countsKey) }
    }
}

struct ShelfActivityView: View {
    @ObservedObject var activity: ShelfActivity
    @State private var confirmClear = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { clock in
            let dates = ShelfActivity.week(ending: clock.date)
            let days = dates.map(ShelfActivity.day)
            let week = activity.counts.filter { days.contains($0.day) }
            let chats = week.filter { $0.action == .selectChat }
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("Last 7 days").font(.headline)
                    Spacer()
                    Toggle("Record on this Mac", isOn: Binding(get: { activity.enabled }, set: activity.setEnabled))
                        .toggleStyle(.switch).controlSize(.small)
                }
                HStack(spacing: 28) {
                    metric("Chat selections", chats)
                    metric("Launcher opens", week.filter { $0.action == .openLauncher })
                    metric("New chat requests", week.filter { $0.action == .requestNewChat })
                }
                Chart(Array(zip(dates, days)), id: \.1) { date, day in
                    BarMark(x: .value("Day", date, unit: .day), y: .value("Chat selections", chats.filter { $0.day == day }.reduce(0) { $0 + $1.count }))
                        .foregroundStyle(Color.accentColor).cornerRadius(3)
                }
                .chartXAxis { AxisMarks(values: dates) { AxisValueLabel(format: .dateTime.weekday(.abbreviated)) } }
                .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
                .frame(height: 92).accessibilityLabel("Daily chat selections")
                if chats.isEmpty {
                    Text(activity.enabled ? "Select a chat from the shelf or launcher to see it here." :
                            "Turn on recording to see how you use Chat Shelf.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    HStack(alignment: .top, spacing: 28) {
                        breakdown("How you select chats", counts: chats, key: \.source)
                        breakdown("Apps you select", counts: chats, key: \.app)
                    }
                }
                Divider()
                HStack {
                    Text("Daily counts stay on this Mac.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear history…") { confirmClear = true }.controlSize(.small).disabled(week.isEmpty)
                }
            }
            .padding(20)
            .onChange(of: days.last) { _, _ in activity.prune(now: clock.date) }
        }
        .alert("Clear activity history?", isPresented: $confirmClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) { activity.clear() }
        }
    }

    private func metric(_ title: String, _ rows: [ActivityCount]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(rows.reduce(0) { $0 + $1.count }, format: .number).font(.title2).monospacedDigit()
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func breakdown(_ title: String, counts: [ActivityCount], key: KeyPath<ActivityCount, String?>) -> some View {
        let totals = counts.reduce(into: [String: Int]()) { result, row in
            if let label = row[keyPath: key] { result[label, default: 0] += row.count }
        }
        let ordered = totals.keys.sorted { a, b in
            if totals[a] == totals[b] { return a < b }
            return totals[a, default: 0] > totals[b, default: 0]
        }
        return VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.bold())
            ForEach(ordered, id: \.self) { label in
                HStack {
                    Text(label)
                    Spacer()
                    Text(totals[label]!, format: .number).foregroundStyle(.secondary).monospacedDigit()
                }.font(.callout)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
