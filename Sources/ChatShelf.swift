import AppKit
import SwiftUI
import Combine
import QuartzCore
import Carbon
import ApplicationServices

struct Chat: Decodable, Identifiable, Hashable {
    let app, key, title, project, status: String
    let host: String?
    let time: Double
    var unread: Bool? = nil
    var projectKey: String? = nil
    var projectHost: String? = nil
    var workingSince: Double? = nil
    var preview: String? = nil
    var previewKind: String? = nil
    var requestText: String? = nil
    var isFork: Bool? = nil
    var observedStart = false
    enum CodingKeys: String, CodingKey {
        case app,key,title,project,status,host,time,unread,projectKey,projectHost,workingSince,preview,previewKind,requestText,isFork
    }
    var isWorking: Bool { status == "Working" }
    var attention: String? {
        switch status {
        case "Needs input": return "等你输入"
        case "Needs approval": return "等你审批"
        default: return nil
        }
    }
    var forkBase: String? {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.lowercased().hasSuffix("(fork)") {
            return String(clean.dropLast(6)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return isFork == true ? clean : nil
    }
    var displayTitle: String {
        guard let base = forkBase else { return title }
        return base.isEmpty ? "(fork)" : base + " (fork)"
    }
    static func ordered(_ a: Chat, _ b: Chat) -> Bool {
        if a.isWorking != b.isWorking { return a.isWorking }
        return a.time == b.time ? a.id < b.id : a.time > b.time
    }
    var threadDetail: String {
        if attention != nil, let request = requestText, !request.isEmpty { return request }
        if let preview = preview?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preview.isEmpty, preview.caseInsensitiveCompare(title) != .orderedSame { return preview }
        if let attention { return attention }
        let folder = (project as NSString).lastPathComponent
        return folder.isEmpty || folder == app || folder == "Recents" ? app : app + " · " + folder
    }
    var id: String { app + ":" + (host ?? "") + ":" + key }
    var bundle: String { app == "Codex" ? "com.openai.codex" : app == "Claude Code" ? "com.anthropic.claudefordesktop" : "com.google.antigravity" }

}
struct Snapshot: Decodable { let rows: [Chat]; let notice: String }

func attribute(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el,name as CFString,&result) == .success else { return nil }
    return result
}
func string(_ e: AXUIElement, _ key: String) -> String {
    let item = attribute(e,key)
    if let u = item as? URL { return u.absoluteString }
    return item as? String ?? ""
}
func children(_ e: AXUIElement) -> [AXUIElement] { attribute(e,"AXChildren") as? [AXUIElement] ?? [] }
func find(_ root: AXUIElement, limit: Int = 4800, _ match: (AXUIElement,String)->Bool) -> AXUIElement? {
    var queue = [root], i = 0
    while i < queue.count && i < limit {
        let node = queue[i]; i += 1
        let role = string(node,"AXRole")
        if match(node,role) { return node }
        if !["AXStaticText","AXImage","AXTextField","AXTextArea","AXTable","AXMenuBar"].contains(role) {
            queue.append(contentsOf:children(node))
        }
    }
    return nil
}
func targetWindow(_ app: NSRunningApplication, _ chat: Chat) -> AXUIElement? {
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root,1)
    AXUIElementSetAttributeValue(root,"AXManualAccessibility" as CFString,kCFBooleanTrue)
    let windows = attribute(root,"AXWindows") as? [AXUIElement] ?? []
    if chat.app == "Antigravity" {
        if let host = chat.host, host != "local" {
            return windows.first { string($0,"AXTitle").contains("(SSH: \(host))") }
        }
        return windows.first { !string($0,"AXTitle").contains("(SSH: ") }
    }
    return windows.first
}
func idInURL(_ raw: String, _ key: String) -> Bool {
    guard let url = URL(string:raw) else { return false }
    return url.pathComponents.contains(key) || URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems?.contains(where:{$0.value == key}) == true
}
func linkFor(_ root: AXUIElement, _ chat: Chat) -> AXUIElement? {
    find(root) { e, role in role == "AXLink" && (idInURL(string(e,"AXURL"),chat.key) || idInURL(string(e,"AXValue"),chat.key)) }
}
func composer(_ root: AXUIElement) -> AXUIElement? {
    var editors:[AXUIElement] = []
    let known = find(root) { e, role in
        guard role == "AXTextArea" || role == "AXTextField" else { return false }
        let label = ["AXTitle","AXDescription","AXPlaceholderValue","AXHelp","AXDOMIdentifier"].map {string(e,$0)}.joined(separator:" ").lowercased()
        if role == "AXTextArea" { editors.append(e) }
        return ["message input","message claude","prompt","reply","follow-up","follow up","ask anything","send a message","prompt-textarea","message composer"].contains { label.contains($0) }
            && !label.contains("search")
    }
    return known ?? (editors.count == 1 ? editors[0] : nil)
}

func editorIsFocused(_ box:AXUIElement, app:NSRunningApplication) -> Bool {
    if attribute(box,"AXFocused") as? Bool == true { return true }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    guard let raw=attribute(root,"AXFocusedUIElement"), CFGetTypeID(raw)==AXUIElementGetTypeID() else {return false}
    var node = raw as! AXUIElement
    for _ in 0..<6 {
        if CFEqual(node,box) {return true}
        guard let parent=attribute(node,"AXParent"), CFGetTypeID(parent)==AXUIElementGetTypeID() else {break}
        node=parent as! AXUIElement
    }
    return false
}
func focusEditor(_ box:AXUIElement, app:NSRunningApplication) -> Bool {
    if editorIsFocused(box,app:app) {return true}
    AXUIElementSetAttributeValue(box,kAXFocusedAttribute as CFString,kCFBooleanTrue)
    return editorIsFocused(box, app:app)
}

@MainActor final class Inbox: ObservableObject {
    @Published var rows:[Chat] = []
    @Published var notice = "Loading conversations…"
    @Published var feedback = ""
    @Published var selected = ""
    @Published var launcherMenuTitle = "Open Chat Launcher"
    @Published var hasSavedLayout = false
    @Published var fitHeight = true
    @Published var edgeHide = false
    var process: Process?
    var opening: Task<Void,Never>?
    private(set) var detailedIDs = Set<String>()
    private var firstSeen: [String: Double] = [:]
    func update(_ incoming: [Chat], now: Double = Date().timeIntervalSince1970) {
        var observed: [String: Double] = [:]
        let sorted = incoming.map { original in
            var chat = original
            if chat.isWorking {
                let start = firstSeen[chat.id] ?? now
                observed[chat.id] = start
                if !(chat.workingSince.map { $0 > 0 && $0 <= now } ?? false) {
                    chat.workingSince = start
                    chat.observedStart = true
                }
            }
            return chat
        }.sorted(by: Chat.ordered)
        firstSeen = observed
        if rows != sorted {
            detailedIDs = Set(sorted.prefix(10).map(\.id))
            rows = sorted
        }
    }
    func start() {
        guard let script = Bundle.main.url(forResource:"feed",withExtension:"py") else { return }
        let pipe = Pipe(), p = Process()
        p.executableURL = URL(fileURLWithPath:"/usr/bin/python3"); p.arguments = ["-B",script.path]
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        process = p
        do { try p.run() } catch { notice = error.localizedDescription; return }
        Task.detached(priority: .utility) { [self] in
            let decoder = JSONDecoder()
            do {
                for try await line in pipe.fileHandleForReading.bytes.lines {
                    guard let snapshot = try? decoder.decode(Snapshot.self, from: Data(line.utf8)) else {
                        await MainActor.run { self.notice = "Could not read this refresh." }
                        continue
                    }
                    await MainActor.run {
                        self.update(snapshot.rows)
                        if self.notice != snapshot.notice { self.notice = snapshot.notice }
                    }
                }
                await MainActor.run { self.notice = "Refresh stopped. Reopen Chat Shelf to reconnect." }
            } catch {
                await MainActor.run { self.notice = "Could not refresh chat data." }
            }
        }
    }
    func select(_ chat: Chat) {
        opening?.cancel()
        if selected != chat.id { selected = chat.id }
        opening = Task { await open(chat) }
    }
    func pause(_ ms:Int) async { try? await Task.sleep(nanoseconds:UInt64(ms)*1_000_000) }
    func open(_ chat: Chat) async {
        guard let target = NSWorkspace.shared.urlForApplication(withBundleIdentifier:chat.bundle) else { feedback = "App unavailable"; return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let url:URL?
        if chat.app == "Codex" { url = URL(string:"codex://threads/"+chat.key) }
        else if chat.app == "Claude Code" {
            var c=URLComponents(); c.scheme="claude"; c.host="code"; c.path="/continue"
            c.queryItems=[URLQueryItem(name:"session",value:chat.key)]; url=c.url
        } else { url=nil }
        do {
            let app:NSRunningApplication
            if let url { app = try await NSWorkspace.shared.open([url],withApplicationAt:target,configuration:config) }
            else if let live = NSRunningApplication.runningApplications(withBundleIdentifier:chat.bundle).first { app=live; app.unhide(); NSApp.yieldActivation(to:app); app.activate(options:[]) }
            else { app=try await NSWorkspace.shared.openApplication(at:target,configuration:config) }
            guard !Task.isCancelled else { return }
            if !AXIsProcessTrusted() {
                feedback = chat.app == "Antigravity"
                    ? "To select this Antigravity chat, enable Chat Shelf in Accessibility."
                    : "Chat opened. Keyboard focus needs Accessibility access."
                return
            }
            await pause(350)
            guard !Task.isCancelled else { return }
            guard let win=targetWindow(app,chat) else { feedback="Open the source workspace, then click again.";return }
            if chat.app=="Antigravity" {
                AXUIElementPerformAction(win,kAXRaiseAction as CFString)
                let web = find(win,limit:40) { _,r in r == "AXWebArea" }
                if !idInURL(web.map {string($0,"AXURL")} ?? "",chat.key) {
                    let scope = find(win,limit:100) { e,_ in string(e,"AXDescription")=="Sidebar" || string(e,"AXTitle")=="Sidebar" }
                    var link = linkFor(scope ?? win,chat)
                    if link == nil {
                        if let toggle = find(win, limit: 170, { e,r in r == "AXButton" && (string(e,"AXDescription")=="Search Conversations" || string(e,"AXTitle")=="Search Conversations") }) {
                            AXUIElementPerformAction(toggle,kAXPressAction as CFString)
                            await pause(200)
                            guard !Task.isCancelled else { return }
                            if let input = find(win, limit: 700, { e,r in
                                ["AXTextField","AXComboBox"].contains(r) && ["AXTitle","AXDescription","AXPlaceholderValue"].map{string(e,$0)}.joined().lowercased().contains("search")
                            }) {
                                AXUIElementSetAttributeValue(input,kAXValueAttribute as CFString,chat.title as CFString)
                                await pause(400)
                                guard !Task.isCancelled else { return }
                                link = linkFor(win,chat)
                            }
                        }
                    }
                    guard let link, AXUIElementPerformAction(link,kAXPressAction as CFString) == .success else {
                        feedback = "Open this project in the Antigravity sidebar so its chat link is available."; return
                    }
                }
            }
            for _ in 0..<12 {
                await pause(180)
                guard !Task.isCancelled else { return }
                let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                if front != chat.bundle {
                    if front == Bundle.main.bundleIdentifier { continue }
                    feedback = "Focus moved to another app."
                    return
                }
                guard let w = targetWindow(app,chat) else {continue}
                let web = find(w,limit:110, { e,r in
                    guard r=="AXWebArea" else {return false}
                    return idInURL(string(e,"AXURL"),chat.key) || string(e,"AXTitle").localizedCaseInsensitiveContains(chat.title)
                })
                // Antigravity must confirm the selected ID or title after pressing a link.
                if chat.app=="Antigravity" && web == nil {continue}
                if web == nil {await pause(300)}
                guard !Task.isCancelled, let box=composer(web ?? w) else {continue}
                if focusEditor(box,app:app) { feedback=""; UserDefaults.standard.set(chat.id, forKey:"lastFocusedChat"); return }
            }
            feedback="Chat opened. Click its message box to type."
        } catch { if !Task.isCancelled { feedback = error.localizedDescription } }
    }
}
@MainActor
enum SourceIcons {
    static let icons: [String: NSImage] = {
        var result: [String: NSImage] = [:]
        for bundle in ["com.openai.codex", "com.anthropic.claudefordesktop", "com.google.antigravity"] {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
                result[bundle] = NSWorkspace.shared.icon(forFile: url.path)
            }
        }
        return result
    }()
}

func activityTime(_ timestamp: Double, at now: Date) -> String {
    guard timestamp > 0 else { return "" }
    let date = Date(timeIntervalSince1970: timestamp)
    let minutes = max(0, Int(now.timeIntervalSince(date)) / 60)
    if minutes < 1 { return "now" }
    if minutes < 60 { return "\(minutes)m" }
    if Calendar.current.isDate(date, inSameDayAs: now) { return "\(minutes / 60)h" }
    if let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now),
       Calendar.current.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
    if Calendar.current.component(.year, from: date) == Calendar.current.component(.year, from: now) {
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
    return date.formatted(.dateTime.year(.twoDigits).month(.abbreviated).day())
}

func workingTime(_ chat: Chat, at now: Date) -> String {
    guard let start = chat.workingSince else { return "Working" }
    let minutes = max(0, Int(now.timeIntervalSince1970 - start) / 60)
    if minutes < 1 { return chat.observedStart ? "Working" : "Working · <1m" }
    let elapsed = minutes < 60 ? "\(minutes)m" : "\(minutes / 60)h \(minutes % 60)m"
    return "Working · " + elapsed + (chat.observedStart ? "+" : "")
}

enum ShelfPalette {
    static func rgb(_ value: Int) -> Color {
        Color(.sRGB, red: Double((value >> 16) & 255) / 255,
              green: Double((value >> 8) & 255) / 255,
              blue: Double(value & 255) / 255, opacity: 1)
    }
    static func source(_ app: String) -> Color {
        switch app {
        case "Antigravity": return rgb(0xBB9AF7)
        case "Claude Code": return rgb(0xFF9E64)
        case "Codex": return rgb(0x7AA2F7)
        default: return Color.secondary
        }
    }
}

enum ShelfTheme: String, CaseIterable {
    case light = "Light"
    case soft = "Soft"
    case crisp = "Crisp"
    case agent = "Agent Contrast"
    case system = "System"

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        default: return .dark
        }
    }

    var palette: ShelfColors {
        switch self {
        case .light: return ShelfColors(0xFAFAF8, 0xFAFAF8, 0x232527, 0x55595D, 0x00746B, 0x357FE9, 0xFFFFFF, 0xFFFFFF, 0xCDD5D1)
        case .soft: return ShelfColors(0x202123, 0x1C1D1F, 0xF2F1EF, 0xAEAEB2, 0x83D5C4, 0x79AFFF, 0x323438, 0x323438, 0x47494E)
        case .crisp: return ShelfColors(0x1D1F20, 0x1D1F20, 0xF2F2F1, 0xB1B2B2, 0x95D8CA, 0x86B8FF, 0x303437, 0x303437, 0xAECEFF)
        case .agent, .system: return ShelfColors(0x202124, 0x202124, 0xF0F3F6, 0xB7C0CA, 0x86DDD1, 0x71ADFF, 0x303844, 0x303844, 0xA9B9C9)
        }
    }
}

struct ShelfColors {
    let background, backgroundEnd, title, secondary, working, unread, selected, selectedEnd, outline: Color
    init(_ base: Int, _ end: Int, _ ink: Int, _ muted: Int, _ active: Int, _ dot: Int, _ selection: Int, _ selectionEnd: Int, _ border: Int) {
        background = ShelfPalette.rgb(base); backgroundEnd = ShelfPalette.rgb(end)
        title = ShelfPalette.rgb(ink); secondary = ShelfPalette.rgb(muted)
        working = ShelfPalette.rgb(active); unread = ShelfPalette.rgb(dot)
        selected = ShelfPalette.rgb(selection); selectedEnd = ShelfPalette.rgb(selectionEnd)
        outline = ShelfPalette.rgb(border)
    }
}

struct WorkingSignal: View {
    let label: String
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rotating = false

    var body: some View {
        HStack(spacing: 5) {
            ZStack {
                Circle().stroke(color.opacity(0.28), lineWidth: 1.6)
                Circle().trim(from: 0, to: 0.42)
                    .stroke(color, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    .rotationEffect(.degrees(rotating && !reduceMotion ? 275 : -85))
            }
            .frame(width: 9, height: 9)
            Text(label).font(.system(size: 10, weight: .medium))
        }
        .foregroundStyle(color)
        .onAppear {
            if !reduceMotion {
                withAnimation(.linear(duration: 1.15).repeatForever(autoreverses: false)) { rotating = true }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }
}

private struct ShelfRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

struct ChatRow: View {
    let chat: Chat
    let selected: Bool
    let showsDetail: Bool
    let compact: Bool
    let theme: ShelfTheme
    private var contrast: Bool { theme != .system }
    private var colors: ShelfColors { theme.palette }
    let action: () -> Void
    @State private var hovered = false

    private var detail: String? {
        guard let text = chat.preview?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.caseInsensitiveCompare(chat.title) != .orderedSame else { return nil }
        return text
    }

    @ViewBuilder private var rowTitle: some View {
        if let base = chat.forkBase {
            ViewThatFits(in: .horizontal) {
                Text(chat.displayTitle.replacingOccurrences(of: "\n", with: " ")).lineLimit(1).fixedSize()
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(base.replacingOccurrences(of: "\n", with: " "))
                        .lineLimit(1).truncationMode(.middle)
                    Text(verbatim: "(fork)").fixedSize()
                }
            }
        } else {
            Text(chat.title.replacingOccurrences(of: "\n", with: " "))
                .lineLimit(contrast ? 2 : 1).multilineTextAlignment(.leading)
        }
    }

    @Environment(\.colorScheme) private var scheme
    private var attentionColor: Color { ShelfPalette.rgb(scheme == .light ? 0x865209 : 0xF4C472) }
    private var requestLine: String? {
        chat.attention.map { label in
            guard let text = chat.requestText, !text.isEmpty else { return label }
            return label + " · " + text
        }
    }

    @ViewBuilder private var previewLine: some View {
        if showsDetail {
            Text(chat.threadDetail)
                .font(.system(size: 11.5))
                .foregroundStyle(contrast ? colors.secondary : Color.secondary)
                .lineLimit(1).truncationMode(.tail)
        }
    }

    @ViewBuilder private func badges(stamp: String, state: String) -> some View {
        if chat.attention != nil {
            Image(systemName: "questionmark.bubble.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(attentionColor).fixedSize().accessibilityHidden(true)
        } else if chat.unread == true {
            Circle().fill(contrast ? colors.unread : Color.blue).frame(width: 6, height: 6)
        }
        if chat.isWorking && contrast {
            WorkingSignal(label: state == "Working" ? state : state.replacingOccurrences(of: "Working · ", with: ""), color: colors.working)
                .fixedSize()
        } else if !chat.isWorking {
            Text(stamp).font(.system(size: 10)).foregroundStyle(contrast ? colors.secondary : Color.secondary).fixedSize()
        }
    }

    private var tooltip: String {
        let preview = detail.map { (chat.previewKind ?? "Latest message") + " · " + $0 }
        let time = Date(timeIntervalSince1970: chat.time).formatted()
        let observed = chat.observedStart ? "Duration since Chat Shelf first observed this run" : nil
        return [chat.displayTitle, chat.app + " · " + time, observed, requestLine ?? preview]
            .compactMap { $0 }.joined(separator: "\n")
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { tick in
            let stamp = activityTime(chat.time, at: tick.date)
            let state = chat.isWorking ? workingTime(chat, at: tick.date) : stamp
            let description = [chat.displayTitle, chat.app, chat.unread == true ? "Unread" : "", state, requestLine ?? detail ?? ""]
                .filter { !$0.isEmpty }.joined(separator: ", ")
            Button(action: action) {
                HStack(alignment: .top, spacing: compact ? 5 : 8) {
                    Group {
                        if let icon = SourceIcons.icons[chat.bundle] {
                            Image(nsImage: icon).resizable().interpolation(.high)
                        } else {
                            Image(systemName: "bubble.left")
                        }
                    }
                    .frame(width: 16, height: 16)
                    .padding(compact ? 0 : 2)
                    .background(RoundedRectangle(cornerRadius: 5).fill(theme == .agent ? ShelfPalette.source(chat.app).opacity(0.16) : Color.clear))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(theme == .agent ? ShelfPalette.source(chat.app) : Color.clear, lineWidth: 1))
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: theme == .soft ? 2 : 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            rowTitle.font(.system(size: 13, weight: chat.unread == true ? .semibold : .regular))
                            Spacer(minLength: 0)
                            if !compact || !showsDetail { badges(stamp: stamp, state: state) }
                        }
                        if chat.isWorking && !contrast { WorkingSignal(label: state, color: .teal) }
                        if compact && showsDetail {
                            HStack(alignment: .firstTextBaseline, spacing: 5) {
                                previewLine.frame(maxWidth: .infinity, alignment: .leading)
                                badges(stamp: stamp, state: state)
                            }
                        } else {
                            previewLine
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, compact ? 5 : 9).padding(.vertical, 7)
                .frame(minHeight: 35)
                .contentShape(Rectangle())
                .background {
                    let form = RoundedRectangle(cornerRadius: theme == .crisp ? 3 : 6)
                    if selected && contrast {
                        form.fill(LinearGradient(colors: [colors.selected, colors.selectedEnd], startPoint: .leading, endPoint: .trailing))
                            .shadow(color: .black.opacity(theme == .light ? 0.1 : 0), radius: 2, y: 1)
                        if theme == .crisp {
                            form.fill(colors.outline).frame(width: 2).frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            form.strokeBorder(colors.outline, lineWidth: 1)
                        }
                    } else {
                        form.fill(selected ? Color.accentColor.opacity(0.13) : Color.primary.opacity(hovered ? 0.055 : 0))
                    }
                }
            }
            .buttonStyle(ShelfRowButtonStyle())
            .onHover { hovered = $0 }
            .help(tooltip)
            .accessibilityLabel(description)
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

@MainActor final class LauncherSelection: NSObject, ObservableObject, NSTextFieldDelegate {
    @Published private(set) var results: [Chat] = []
    @Published private(set) var query = ""
    private static let batch = 24
    @Published private(set) var visibleCount = batch
    @Published private(set) var openings = 0
    private var source: [Chat] = []
    private var index: [(title: String, text: String)]?
    private var dirty = true
    private var active = false
    lazy var field: NSTextField = {
        let field = NSTextField()
        field.placeholderString = "Search chats"
        field.setAccessibilityLabel("Search chats")
        field.font = .systemFont(ofSize: 16)
        field.focusRingType = .none
        field.isBordered = false
        field.drawsBackground = false
        field.isBezeled = false
        field.usesSingleLineMode = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = self
        return field
    }()

    func updateSource(_ chats: [Chat]) {
        source = chats
        index = nil
        dirty = true
        if active { refresh(preserveSelection: true) }
    }

    func beginSearch() {
        active = true
        openings += 1
        if visibleCount != Self.batch { visibleCount = Self.batch }
        field.stringValue = ""
        if !query.isEmpty { query = ""; dirty = true }
        if dirty { refresh(preserveSelection: false) }
        else { reset(results) }
    }

    func showNextBatch(after last: String) {
        guard active, visibleCount < results.count, results[visibleCount - 1].id == last else { return }
        visibleCount += Self.batch
    }

    func endSearch() { active = false }

    func controlTextDidChange(_ notification: Notification) { search(field.stringValue) }

    func search(_ text: String) {
        guard query != text else { return }
        query = text
        if visibleCount != Self.batch { visibleCount = Self.batch }
        refresh(preserveSelection: false)
    }

    private func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }

    private func refresh(preserveSelection: Bool) {
        let tokens = folded(query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if tokens.isEmpty { results = source }
        else {
            if index == nil {
                index = source.map { chat in
                    let title = folded(chat.displayTitle)
                    return (title, title + " " + folded(chat.app + " " + chat.project))
                }
            }
            var titles: [Chat] = [], other: [Chat] = []
            for (chat, entry) in zip(source, index ?? []) where tokens.allSatisfy(entry.text.contains) {
                if tokens.allSatisfy(entry.title.contains) { titles.append(chat) }
                else { other.append(chat) }
            }
            results = titles + other
        }
        dirty = false
        if !preserveSelection || !results.contains(where: { $0.id == id }) { reset(results) }
    }

    @Published var id: String?
    func reset(_ chats: [Chat]) { id = chats.first?.id }
    func step(_ offset: Int, in chats: [Chat]) {
        guard !chats.isEmpty else { id = nil; return }
        let index = chats.firstIndex { $0.id == id } ?? 0
        let next = min(chats.count - 1, max(0, index + offset))
        if next >= visibleCount { visibleCount = next + Self.batch }
        id = chats[next].id
    }
}

private struct LauncherSearchField: NSViewRepresentable {
    let selection: LauncherSelection
    func makeNSView(context: Context) -> NSTextField { selection.field }
    func updateNSView(_ field: NSTextField, context: Context) {}
}

enum ListMode: String, CaseIterable {
    case recents = "Recents", app = "By app", project = "By project"
}

struct ChatGroup: Identifiable {
    let id: [String]
    let title: String
    let subtitle: String?
    let chats: [Chat]

    static func groups(_ rows: [Chat], mode: ListMode) -> [ChatGroup] {
        let buckets = Dictionary(grouping: rows) { chat in
            mode == .app ? [chat.app] : [chat.app, chat.projectHost ?? chat.host ?? "local", chat.projectKey ?? chat.project]
        }
        return buckets.compactMap { id, chats in
            guard let first = chats.first else { return nil }
            let name = first.project == "Recents" ? "Unfiled" : (first.project as NSString).lastPathComponent
            let host = first.projectHost ?? first.host
            let subtitle = [first.app, host == "local" ? nil : host].compactMap { $0 }.joined(separator: " · ")
            return ChatGroup(id: id, title: mode == .app ? first.app : name,
                             subtitle: mode == .project ? subtitle : nil, chats: chats)
        }.sorted { Chat.ordered($0.chats[0], $1.chats[0]) }
    }
}

struct LauncherShortcut: Codable, Equatable {
    let code: UInt32
    let modifiers: UInt32
    let label: String

    static func recorded(_ event: NSEvent) -> Self? {
        let flags = event.modifierFlags
        guard event.type == .keyDown, !flags.intersection([.command, .option, .control]).isEmpty else { return nil }
        let code = Int(event.keyCode)
        let names = [kVK_Space: "Space", kVK_Tab: "Tab", kVK_Return: "Return",
                     kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_LeftArrow: "←", kVK_RightArrow: "→",
                     kVK_Delete: "Delete", kVK_ForwardDelete: "⌦", kVK_Home: "Home", kVK_End: "End",
                     kVK_PageUp: "Page Up", kVK_PageDown: "Page Down"]
        let key: String
        if let name = names[code] { key = name }
        else if let chars = event.characters(byApplyingModifiers: []), chars.count == 1, let scalar = chars.unicodeScalars.first {
            if (0xF704...0xF717).contains(scalar.value) { key = "F" + String(scalar.value - 0xF703) }
            else if scalar.value >= 32 && scalar.value < 0xF700 { key = chars.uppercased() }
            else { return nil }
        } else { return nil }
        var mask: UInt32 = 0, label = ""
        for (flag, bit, symbol): (NSEvent.ModifierFlags, Int, String) in
            [(.control, controlKey, "⌃"), (.option, optionKey, "⌥"), (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")] where flags.contains(flag) {
            mask |= UInt32(bit)
            label += symbol
        }
        return Self(code: UInt32(code), modifiers: mask, label: label + key)
    }
}

enum GroupPageSize {
    static let key = "shelfTasksPerGroup"
    static let choices = [1, 3, 5, 10, 20, 50]
    static func initial(_ preference: Int) -> Int { choices.contains(preference) ? preference : 10 }
}

struct RecentChats: View {
    @ObservedObject var store: Inbox
    @ObservedObject var selection: LauncherSelection
    let launcher: Bool
    let openLauncher: () -> Void
    let editShortcut: () -> Void
    let choose: (Chat) -> Void
    var saveLayout: () -> Void = {}
    var loadLayout: () -> Void = {}
    var toggleHeight: () -> Void = {}
    var toggleEdge: () -> Void = {}

    @Environment(\.colorScheme) private var inheritedScheme
    @AppStorage("chatShelfTheme") private var theme: ShelfTheme = .soft
    private var contrast: Bool { theme != .system }
    @AppStorage("chatShelfListMode") private var savedMode = ListMode.recents.rawValue
    @State private var expanded: Set<[String]> = []
    @State private var groupLimits: [[String]: Int] = [:]
    @AppStorage(GroupPageSize.key) private var tasksPerGroup = 10
    @State private var extraWorking = 0
    @State private var groupCount = 10
    private var mode: ListMode { launcher ? .recents : ListMode(rawValue: savedMode) ?? .recents }

    private func row(_ chat: Chat, compact: Bool) -> some View {
        ChatRow(chat: chat, selected: launcher ? selection.id == chat.id : store.selected == chat.id,
                showsDetail: store.detailedIDs.contains(chat.id), compact: compact, theme: theme, action: { choose(chat) })
    }

    private func more(_ remaining: Int, action: @escaping () -> Void) -> some View {
        Button("Load \(min(10, remaining)) more", action: action)
            .font(.callout).buttonStyle(.plain).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity).padding(.vertical, 8)
    }

    @ViewBuilder private func grouped(compact: Bool) -> some View {
        let working = store.rows.prefix(while: { $0.isWorking })
        let workingLimit = GroupPageSize.initial(tasksPerGroup) + extraWorking
        ForEach(working.prefix(workingLimit)) { row($0, compact: compact) }
        if working.count > workingLimit {
            more(working.count - workingLimit) { extraWorking += 10 }
        }
        let groups = ChatGroup.groups(Array(store.rows.dropFirst(working.count)), mode: mode)
        if !working.isEmpty && !groups.isEmpty { Divider().padding(.vertical, 5) }
        ForEach(groups.prefix(groupCount)) { group in
            let open = expanded.contains(group.id)
            Button {
                if open { expanded.remove(group.id) } else { expanded.insert(group.id) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary).frame(width: 10)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.title).lineLimit(1)
                        if let subtitle = group.subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Text(String(group.chats.count)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }.padding(.horizontal, 8).padding(.vertical, 6).contentShape(Rectangle())
            }.buttonStyle(.plain).help(mode == .project ? group.chats[0].project : group.title)
            if open {
                let limit = groupLimits[group.id] ?? GroupPageSize.initial(tasksPerGroup)
                ForEach(group.chats.prefix(limit)) { row($0, compact: compact) }
                if group.chats.count > limit { more(group.chats.count - limit) { groupLimits[group.id] = limit + 10 } }
            }
        }
        if groups.count > groupCount { more(groups.count - groupCount) { groupCount += 10 } }
    }

    var body: some View {
        GeometryReader { geometry in
            shelf(compact: geometry.size.width < 300)
        }
    }

    private func shelf(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: compact ? 4 : 8) {
                if launcher {
                    HStack(spacing: 9) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
                            .frame(width: 18).accessibilityHidden(true)
                        LauncherSearchField(selection: selection)
                            .frame(maxWidth: .infinity).fixedSize(horizontal: false, vertical: true)
                        if !selection.query.isEmpty {
                            Button {
                                selection.field.stringValue = ""
                                selection.search("")
                                selection.field.window?.makeFirstResponder(selection.field)
                            } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }.buttonStyle(.plain).accessibilityLabel("Clear search")
                        }
                    }.frame(height: 28)
                }
                else {
                    Menu {
                        Menu("Tasks per Group") {
                            ForEach(GroupPageSize.choices, id: \.self) { count in
                                Button { tasksPerGroup = count } label: {
                                    if count == GroupPageSize.initial(tasksPerGroup) {
                                        Label(String(count), systemImage: "checkmark")
                                    } else { Text(String(count)) }
                                }
                            }
                        }
                        Divider()
                        Button(store.launcherMenuTitle, action: openLauncher)
                        Button("Set Launcher Shortcut…", action: editShortcut)
                        Divider()
                        Button("Save Layout", action: saveLayout)
                        Button("Load Layout", action: loadLayout).disabled(!store.hasSavedLayout)
                        Divider()
                        Button(action: toggleHeight) {
                            if store.fitHeight { Label("Fit Screen Height", systemImage: "checkmark") }
                            else { Text("Fit Screen Height") }
                        }
                        Button(action: toggleEdge) {
                            if store.edgeHide { Label("Auto-hide at Left Edge", systemImage: "checkmark") }
                            else { Text("Auto-hide at Left Edge") }
                        }
                        Divider()
                        Menu("Appearance") {
                            ForEach(ShelfTheme.allCases, id: \.self) { choice in
                                Button { theme = choice } label: {
                                    if theme == choice { Label(choice.rawValue, systemImage: "checkmark") }
                                    else { Text(choice.rawValue) }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text("Chat Shelf").font(.system(size: 17, weight: .semibold))
                            Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
                        }
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Chat Shelf settings").help("Chat Shelf settings")
                }
                if !launcher {
                    WindowDragRegion().frame(maxWidth: .infinity).frame(height: 22).accessibilityHidden(true)
                    Menu {
                        ForEach(ListMode.allCases, id: \.self) { option in
                            Button { savedMode = option.rawValue } label: {
                                if mode == option { Label(option.rawValue, systemImage: "checkmark") }
                                else { Text(option.rawValue) }
                            }
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease")
                            .font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
                            .frame(width: 28, height: 24).contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Group chats").accessibilityValue(mode.rawValue)
                    .help("Group chats · " + mode.rawValue)
                }
            }
            .padding(.horizontal, compact ? 9 : 14).padding(.top, launcher ? 14 : 10).padding(.bottom, 8)

            if !store.notice.isEmpty {
                Text(store.notice)
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 16).padding(.bottom, 8)
            }
            if launcher && !selection.query.isEmpty && selection.results.isEmpty {
                Text("No matching chats").foregroundStyle(.secondary).padding()
            } else if store.rows.isEmpty && store.notice.isEmpty {
                Text("No recent chats").foregroundStyle(.secondary).padding()
            }

            ScrollViewReader { proxy in
                List {
                    if mode == .recents {
                        ForEach(launcher ? selection.results.prefix(selection.visibleCount) : store.rows[...]) { chat in
                            if launcher {
                                row(chat, compact: compact)
                                    .onAppear { selection.showNextBatch(after: chat.id) }
                            } else {
                                row(chat, compact: compact)
                            }
                        }
                        .listRowInsets(EdgeInsets(top: 1, leading: compact ? 2 : 7, bottom: 1, trailing: compact ? 2 : 7))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    } else {
                        grouped(compact: compact)
                            .listRowInsets(EdgeInsets(top: 1, leading: compact ? 2 : 7, bottom: 1, trailing: compact ? 2 : 7))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }
                }
                .listStyle(.plain)
                .environment(\.defaultMinListRowHeight, 1)
                .scrollContentBackground(.hidden)
                .contentMargins(.horizontal, compact ? 3 : nil, for: .scrollContent)
                .contentMargins(.vertical, 4, for: .scrollContent)
                .onChange(of: selection.openings) { _, _ in
                    if launcher, let first = selection.results.first { proxy.scrollTo(first.id, anchor: .top) }
                }
                .onChange(of: selection.id) { _, id in
                    if launcher, let id { proxy.scrollTo(id) }
                }
            }
            .onChange(of: savedMode) { _, _ in
                expanded.removeAll(); groupLimits.removeAll(); groupCount = 10
                extraWorking = 0
            }
            .onChange(of: tasksPerGroup) { _, _ in
                groupLimits.removeAll()
                extraWorking = 0
            }
            if !store.feedback.isEmpty {
                Text(store.feedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 6)
            }
            if launcher {
                Divider()
                HStack(spacing: 16) {
                    Text("↑ ↓  Navigate"); Text("↵  Open"); Spacer(); Text("esc  Close")
                }.font(.caption).foregroundStyle(.secondary)
                 .padding(.horizontal, 17).padding(.vertical, 9)
            }
        }
        .foregroundStyle(contrast ? theme.palette.title : Color.primary)
        .background {
            if !contrast { Color(nsColor: .windowBackgroundColor) }
            if contrast {
                LinearGradient(colors: [theme.palette.background, theme.palette.backgroundEnd],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .environment(\.colorScheme, theme.colorScheme ?? inheritedScheme)
        .preferredColorScheme(theme.colorScheme)
    }
}

// Retain the entire native hit target while drawing only a narrow thumb.
final class ShelfScroller: NSScroller {
    override func draw(_ dirtyRect: NSRect) {
        guard isEnabled, knobProportion < 1 else { return }
        let knob = rect(for: .knob)
        guard knob.height > 0 else { return }
        let hovering = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
        let thumb = NSRect(x: knob.midX - 2, y: knob.minY, width: 4, height: knob.height)
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        NSColor.labelColor.withAlphaComponent(highContrast ? 0.5 : (hovering ? 0.29 : 0.13)).setFill()
        NSBezierPath(roundedRect: thumb, xRadius: 2, yRadius: 2).fill()
    }

    override func mouseEntered(with event: NSEvent) { super.mouseEntered(with: event); needsDisplay = true }
    override func mouseExited(with event: NSEvent) { super.mouseExited(with: event); needsDisplay = true }
}

final class ShelfHostingView<Content: View>: NSHostingView<Content> {
    private weak var list: NSScrollView?

    override func layout() {
        super.layout()
        if list?.window == nil { list = firstScrollView(in: self) }
        guard let list, let original = list.verticalScroller, !(original is ShelfScroller) else { return }
        let scroller = ShelfScroller(frame: original.frame)
        // A native legacy scroller calls draw(_:); overlay scrollers paint their own track.
        list.scrollerStyle = .legacy
        list.verticalScroller = scroller
        list.autohidesScrollers = true
    }

    private func firstScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = firstScrollView(in: child) { return scroll }
        }
        return nil
    }
}

private struct WindowDragRegion: NSViewRepresentable {
    final class Handle: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) {}
}

final class LauncherPanel: NSPanel {
    var handleKey: ((UInt16) -> Bool)?
    override var canBecomeKey: Bool { true }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown,
           (firstResponder as? NSTextView)?.hasMarkedText() != true,
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           handleKey?(event.keyCode) == true { return }
        super.sendEvent(event)
    }
}

// Animate the shelf content within its stationary window, including across direction changes.
@MainActor final class EdgeSurface: NSView {
    private(set) var wantsVisible = true
    private var transitionID = 0
    private var edgeTracking: NSTrackingArea?
    var pointerEntered: (() -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let edgeTracking { removeTrackingArea(edgeTracking) }
        let tracking = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                      owner: self, userInfo: nil)
        addTrackingArea(tracking)
        edgeTracking = tracking
    }

    override func mouseEntered(with event: NSEvent) { pointerEntered?() }

    init(content: NSView, frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        content.wantsLayer = true
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
    }

    required init?(coder: NSCoder) { nil }

    func present(_ visible: Bool, in panel: NSPanel, animated: Bool, reduceMotion: Bool) {
        guard let layer else { return }
        if visible == wantsVisible && animated && panel.isVisible == visible { return }
        transitionID += 1
        let id = transitionID
        wantsVisible = visible
        let opacity: Float = visible ? 1 : 0
        let distance: CGFloat = reduceMotion ? 0 : -16
        let endTransform = CATransform3DMakeTranslation(visible ? 0 : distance, 0, 0)
        let inFlight = layer.animation(forKey: "edgeTransition") != nil
        let current = inFlight ? (layer.presentation() ?? layer) : layer
        let startOpacity = panel.isVisible ? current.opacity : 0
        let startTransform = panel.isVisible ? current.sublayerTransform : CATransform3DMakeTranslation(distance, 0, 0)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "edgeTransition")
        layer.opacity = opacity
        layer.sublayerTransform = endTransform
        if visible && !panel.isVisible { panel.orderFrontRegardless() }

        let remaining = Double(abs(opacity - startOpacity))
        if animated && remaining > 0.01 {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = startOpacity
            fade.toValue = opacity
            let slide = CABasicAnimation(keyPath: "sublayerTransform")
            slide.fromValue = NSValue(caTransform3D: startTransform)
            slide.toValue = NSValue(caTransform3D: endTransform)
            let group = CAAnimationGroup()
            group.animations = reduceMotion ? [fade] : [fade, slide]
            group.duration = max(0.065, (reduceMotion ? 0.10 : visible ? 0.20 : 0.16) * remaining)
            group.timingFunction = CAMediaTimingFunction(name: visible ? .easeOut : .easeInEaseOut)
            if !visible {
                CATransaction.setCompletionBlock { [weak self, weak panel] in
                    Task { @MainActor in
                        guard self?.transitionID == id else { return }
                        panel?.orderOut(nil)
                    }
                }
            }
            layer.add(group, forKey: "edgeTransition")
        } else if !visible {
            panel.orderOut(nil)
        }
        CATransaction.commit()
    }
}

@MainActor final class ShelfDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    let store = Inbox()
    let layout = WorkspaceLayout()
    private var edgeSurface: EdgeSurface!
    private var edgeTimer: Timer?
    private var menuDepth = 0
    private var hideAfter: TimeInterval = 0
    private var lastScreenNumber: NSNumber?
    private var manualHidden = false
    private var fittingPanel = false
    private var heightItem: NSMenuItem?
    private var edgeItem: NSMenuItem?
    let selection = LauncherSelection()
    private var launcherFeed: AnyCancellable?
    let shelfPage = LauncherSelection()
    var panel: NSPanel!
    var launcher: LauncherPanel!
    var item: NSStatusItem!
    private var accessibilityItem: NSMenuItem?
    var hotKey: EventHotKeyRef?
    var handler: EventHandlerRef?
    private var activeShortcut: LauncherShortcut?
    private var hotkeyID: UInt32 = 1
    private var recordingShortcut = false
    private var launchItem: NSMenuItem?
    var previousApp: NSRunningApplication?

    func applicationDidFinishLaunching(_ n: Notification) {
        UserDefaults.standard.register(defaults: ["shelfFitScreenHeight": true, "shelfAutoHideLeft": false])
        store.fitHeight = UserDefaults.standard.bool(forKey: "shelfFitScreenHeight")
        store.edgeHide = UserDefaults.standard.bool(forKey: "shelfAutoHideLeft")
        store.hasSavedLayout = layout.hasSaved
        registerLauncherShortcut()
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 314, height: 646),
                        styleMask: [.nonactivatingPanel, .resizable],
                        backing: .buffered, defer: false)
        panel.title = "Chat Shelf"; panel.level = .floating; panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 224, height: 220)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        edgeSurface = EdgeSurface(content: ShelfHostingView(rootView: listView(launcher: false)),
                                  frame: panel.contentRect(forFrameRect: panel.frame))
        edgeSurface.pointerEntered = { [weak self] in
            self?.checkEdge(at: NSEvent.mouseLocation, now: ProcessInfo.processInfo.systemUptime)
        }
        panel.contentView = edgeSurface
        if !panel.setFrameUsingName("ChatShelfPanel"), let screen = NSScreen.main {
            panel.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.maxX - panel.frame.width - 8, y: screen.visibleFrame.maxY - 12))
        }
        panel.setFrameAutosaveName("ChatShelfPanel")
        panel.delegate = self
        updatePanelFrame()
        NotificationCenter.default.addObserver(self, selector: #selector(menuOpened), name: NSMenu.didBeginTrackingNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(menuClosed), name: NSMenu.didEndTrackingNotification, object: nil)

        launcher = LauncherPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 412),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        launcher.title = "Chat launcher"; launcher.titleVisibility = .hidden
        launcher.isOpaque = false; launcher.backgroundColor = .clear; launcher.hasShadow = true
        launcher.level = .modalPanel; launcher.isReleasedWhenClosed = false
        launcher.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        launcher.delegate = self
        launcher.animationBehavior = .none
        launcherFeed = store.$rows.sink { [weak self] rows in self?.selection.updateSource(rows) }
        launcher.contentView = ShelfHostingView(rootView: listView(launcher: true).ignoresSafeArea(.container, edges: .top))
        launcher.contentView?.layoutSubtreeIfNeeded()
        launcher.initialFirstResponder = selection.field
        launcher.handleKey = { [weak self] key in self?.launcherKey(key) ?? false }

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: "Chat Shelf")
        let menu = NSMenu()
        launchItem = menu.addItem(withTitle: store.launcherMenuTitle, action: #selector(toggleLauncher), keyEquivalent: "")
        launchItem?.target = self
        menu.addItem(withTitle: "Set Launcher Shortcut…", action: #selector(setLauncherShortcut), keyEquivalent: "").target = self
        menu.addItem(.separator())
        for (name, action) in [
                               ("Show Chat Shelf", #selector(reveal)), ("Hide Chat Shelf", #selector(hideShelf))] {
            menu.addItem(withTitle: name, action: action, keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        heightItem = menu.addItem(withTitle: "Fit Screen Height", action: #selector(toggleFitHeight), keyEquivalent: "")
        heightItem?.target = self
        edgeItem = menu.addItem(withTitle: "Auto-hide at Left Edge", action: #selector(toggleAutoHide), keyEquivalent: "")
        edgeItem?.target = self
        let counts = NSMenu(title: "Tasks per Group")
        counts.delegate = self
        for count in GroupPageSize.choices {
            let choice = counts.addItem(withTitle: String(count), action: #selector(setGroupPageSize(_:)), keyEquivalent: "")
            choice.target = self
            choice.tag = count
        }
        menu.addItem(withTitle: "Tasks per Group", action: nil, keyEquivalent: "").submenu = counts
        menu.addItem(.separator())
        menu.delegate = self
        accessibilityItem = menu.addItem(withTitle: "Accessibility Settings…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
        accessibilityItem?.target = self
        menu.addItem(withTitle: "Quit Chat Shelf", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        item.menu = menu
        reveal()
        updateEdgeTimer()
        store.start()
    }

    func listView(launcher: Bool) -> RecentChats {
        RecentChats(store: store, selection: launcher ? selection : shelfPage, launcher: launcher,
                    openLauncher: { [weak self] in self?.toggleLauncher() },
                    editShortcut: { [weak self] in self?.setLauncherShortcut() },
                    choose: { [weak self] chat in
                        guard let self else { return }
                        if launcher { self.launcher.orderOut(nil) }
                        self.store.select(chat)
                    }, saveLayout: { [weak self] in self?.saveLayout() },
                    loadLayout: { [weak self] in self?.loadLayout() },
                    toggleHeight: { [weak self] in self?.toggleFitHeight() },
                    toggleEdge: { [weak self] in self?.toggleAutoHide() })
    }

    func saveLayout() {
        do {
            try layout.save(panel: panel)
            store.hasSavedLayout = true
            store.feedback = "Layout saved."
        } catch { store.feedback = error.localizedDescription }
    }

    func loadLayout() {
        Task {
            do {
                let skipped = try await layout.load(panel: panel)
                updatePanelFrame()
                store.feedback = skipped == 0 ? "Layout loaded." : "Layout loaded · \(skipped) unavailable."
            } catch { store.feedback = error.localizedDescription }
        }
    }

    func registerLauncherShortcut() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let error = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                          nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard error == noErr, id.signature == 0x53484C46 else { return OSStatus(eventNotHandledErr) }
            let delegate = Unmanaged<ShelfDelegate>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                if delegate.hotkeyID == id.id {
                    if delegate.recordingShortcut { NSApp.stopModal() }
                    else { delegate.toggleLauncher() }
                }
            }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard result == noErr else { return }
        if let data = UserDefaults.standard.data(forKey: "launcherShortcut"),
           let custom = try? JSONDecoder().decode(LauncherShortcut.self, from: data) {
            if !installShortcut(custom) { store.launcherMenuTitle = "Open Chat Launcher (shortcut unavailable)" }
            return
        }
        for (mods, label) in [(controlKey | optionKey, "⌃⌥Space"), (controlKey | optionKey | cmdKey, "⌃⌥⌘Space")] {
            if installShortcut(.init(code: UInt32(kVK_Space), modifiers: UInt32(mods), label: label)) { return }
        }
    }

    private func installShortcut(_ shortcut: LauncherShortcut) -> Bool {
        guard handler != nil else { return false }
        if activeShortcut?.code == shortcut.code && activeShortcut?.modifiers == shortcut.modifiers { return true }
        let next: UInt32 = hotkeyID == 1 ? 2 : 1
        var replacement: EventHotKeyRef?
        guard RegisterEventHotKey(shortcut.code, shortcut.modifiers, EventHotKeyID(signature: 0x53484C46, id: next),
                                  GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &replacement) == noErr,
              let replacement else { return false }
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = replacement
        hotkeyID = next
        activeShortcut = shortcut
        store.launcherMenuTitle = "Open Chat Launcher   " + shortcut.label
        launchItem?.title = store.launcherMenuTitle
        return true
    }

    @objc func setLauncherShortcut() {
        guard !recordingShortcut else { return }
        let alert = NSAlert()
        alert.messageText = "Launcher shortcut"
        alert.informativeText = "Press a key with Control, Option, or Command. Press Escape to cancel."
        alert.addButton(withTitle: "Cancel")
        let status = NSTextField(labelWithString: activeShortcut.map { "Current shortcut: " + $0.label } ?? "No active shortcut")
        status.frame = NSRect(x: 0, y: 0, width: 310, height: 22)
        alert.accessoryView = status
        let previous = NSWorkspace.shared.frontmostApplication
        recordingShortcut = true
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === alert.window else { return event }
            if event.keyCode == kVK_Escape { NSApp.stopModal(); return nil }
            guard !event.isARepeat else { return nil }
            guard let shortcut = LauncherShortcut.recorded(event) else {
                status.stringValue = "Include Control, Option, or Command with a key."
                return nil
            }
            guard self.installShortcut(shortcut) else {
                status.stringValue = "That shortcut is unavailable. Try another."
                return nil
            }
            UserDefaults.standard.set(try? JSONEncoder().encode(shortcut), forKey: "launcherShortcut")
            NSApp.stopModal()
            return nil
        }
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        if let monitor { NSEvent.removeMonitor(monitor) }
        recordingShortcut = false
        if let previous, previous != NSRunningApplication.current, NSApp.isActive {
            NSApp.yieldActivation(to: previous)
            previous.activate(options: [])
        }
    }

    func launcherKey(_ key: UInt16) -> Bool {
        switch Int(key) {
        case kVK_DownArrow: selection.step(1, in: selection.results)
        case kVK_UpArrow: selection.step(-1, in: selection.results)
        case kVK_Return, kVK_ANSI_KeypadEnter:
            guard let chat = selection.results.first(where: { $0.id == selection.id }) else { return true }
            launcher.orderOut(nil); store.select(chat)
        case kVK_Escape: dismissLauncher()
        default: return false
        }
        return true
    }

    @objc func toggleLauncher() {
        if launcher.isVisible && launcher.isKeyWindow { dismissLauncher(); return }
        previousApp = NSWorkspace.shared.frontmostApplication
        selection.beginSearch()
        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        if let area = screen?.visibleFrame {
            launcher.setFrameOrigin(NSPoint(x: area.midX - launcher.frame.width / 2, y: area.midY - launcher.frame.height / 2))
        }
        NSApp.activate(ignoringOtherApps: true)
        launcher.makeKeyAndOrderFront(nil)
        launcher.makeFirstResponder(selection.field)
    }

    func dismissLauncher() {
        launcher.orderOut(nil)
        if let previousApp, previousApp.bundleIdentifier != Bundle.main.bundleIdentifier {
            NSApp.yieldActivation(to: previousApp); previousApp.activate(options: [])
        }
        previousApp = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        if notification.object as? NSWindow === launcher { selection.endSearch(); launcher.orderOut(nil) }
    }

    private var shelfScreen: NSScreen? {
        let screens = NSScreen.screens
        if panel.isVisible, let screen = panel.screen { return screen }
        return screens.first { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber == lastScreenNumber }
            ?? panel.screen ?? NSScreen.main
    }

    private func updatePanelFrame() {
        guard let panel, !fittingPanel, let screen = shelfScreen else { return }
        lastScreenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        let frame = ShelfPlacement.frame(panel.frame, in: screen.visibleFrame, fit: store.fitHeight, dock: store.edgeHide)
        if panel.frame != frame {
            fittingPanel = true
            panel.setFrame(frame, display: panel.isVisible)
            fittingPanel = false
        }
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) { updatePanelFrame() }
    func windowDidChangeScreen(_ notification: Notification) {
        if notification.object as? NSWindow === panel { updatePanelFrame() }
    }
    func windowDidEndLiveResize(_ notification: Notification) {
        if notification.object as? NSWindow === panel { updatePanelFrame() }
    }
    @objc func toggleFitHeight() {
        store.fitHeight.toggle()
        UserDefaults.standard.set(store.fitHeight, forKey: "shelfFitScreenHeight")
        updatePanelFrame()
    }
    @objc func toggleAutoHide() {
        store.edgeHide.toggle()
        UserDefaults.standard.set(store.edgeHide, forKey: "shelfAutoHideLeft")
        updateEdgeTimer()
        reveal()
    }
    @objc private func menuOpened() {
        menuDepth += 1
        if panel.isVisible && !edgeSurface.wantsVisible { presentShelf(true, animated: true) }
    }
    @objc private func menuClosed() {
        menuDepth = max(0, menuDepth - 1)
        hideAfter = ProcessInfo.processInfo.systemUptime + 0.50
    }

    private func updateEdgeTimer() {
        edgeTimer?.invalidate()
        edgeTimer = nil
        guard store.edgeHide else { return }
        let timer = Timer(timeInterval: 0.06, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkEdge(at: NSEvent.mouseLocation, now: ProcessInfo.processInfo.systemUptime) }
        }
        timer.tolerance = 0.01
        RunLoop.main.add(timer, forMode: .common)
        edgeTimer = timer
    }
    func checkEdge(at mouse: CGPoint, now: TimeInterval) {
        guard store.edgeHide, !manualHidden, menuDepth == 0, !recordingShortcut, launcher?.isVisible != true,
              !panel.inLiveResize, NSEvent.pressedMouseButtons == 0, let screen = shelfScreen else { return }
        let atEdge = ShelfPlacement.isAtLeftEdge(mouse, display: screen.frame, usable: screen.visibleFrame)
        let inside = panel.isVisible && panel.frame.insetBy(dx: -5, dy: -5).contains(mouse)
        if atEdge || inside {
            hideAfter = now + 0.50
            if !edgeSurface.wantsVisible || !panel.isVisible {
                updatePanelFrame()
                presentShelf(true, animated: true)
            }
        } else if edgeSurface.wantsVisible && panel.isVisible && now >= hideAfter {
            presentShelf(false, animated: true)
        }
    }

    private func presentShelf(_ visible: Bool, animated: Bool) {
        edgeSurface.present(visible, in: panel, animated: animated,
                            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    @objc private func setGroupPageSize(_ sender: NSMenuItem) {
        UserDefaults.standard.set(GroupPageSize.initial(sender.tag), forKey: GroupPageSize.key)
    }

    func menuWillOpen(_ menu: NSMenu) {
        for choice in menu.items where choice.action == #selector(setGroupPageSize(_:)) {
            choice.state = choice.tag == GroupPageSize.initial(UserDefaults.standard.integer(forKey: GroupPageSize.key)) ? .on : .off
        }
        heightItem?.state = store.fitHeight ? .on : .off
        edgeItem?.state = store.edgeHide ? .on : .off
        accessibilityItem?.state = AXIsProcessTrusted() ? .on : .off
    }

    @objc func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func reveal() {
        manualHidden = false
        updatePanelFrame()
        hideAfter = ProcessInfo.processInfo.systemUptime + 1.4
        presentShelf(true, animated: false)
        panel.orderFrontRegardless()
    }
    @objc func hideShelf() {
        manualHidden = !store.edgeHide
        presentShelf(false, animated: false)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { reveal(); return true }
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.last, url.scheme == "chatshelf" else { return }
        if url.host == "launcher" { toggleLauncher(); return }
        if url.host == "open", let chat = store.rows.first(where: { $0.key == url.lastPathComponent }) { store.select(chat) }
    }
    func applicationWillTerminate(_ n: Notification) {
        edgeTimer?.invalidate()
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        if let process = store.process, process.isRunning { process.terminate() }
    }
}
