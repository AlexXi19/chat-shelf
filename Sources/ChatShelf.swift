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
    var projectPath: String? = nil
    var projectPort: Int? = nil
    var workingSince: Double? = nil
    var preview: String? = nil
    var previewKind: String? = nil
    var requestText: String? = nil
    var isFork: Bool? = nil
    var observedStart = false
    enum CodingKeys: String, CodingKey {
        case app,key,title,project,status,host,time,unread,projectKey,projectHost,projectPath,projectPort,workingSince,preview,previewKind,requestText,isFork
    }
    var isWorking: Bool { status == "Working" }
    var hasCodexQuestion: Bool { app == "Codex" && isWorking && requestText?.isEmpty == false }
    var attention: String? {
        if hasCodexQuestion { return "Pending question" }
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
        return moreRecent(a, b)
    }
    static func moreRecent(_ a: Chat, _ b: Chat) -> Bool {
        a.time == b.time ? a.id < b.id : a.time > b.time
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
    var bundle: String { NewChatApp(rawValue: app)?.bundle ?? "" }

}
struct SavedProject: Decodable, Equatable {
    let key, name: String
    let host: String?
    var source: String? = nil
    var path: String? = nil
    var app: NewChatApp? {
        if let source { return NewChatApp(rawValue: source) }
        return .antigravity
    }
}
struct Snapshot: Decodable {
    let rows: [Chat]
    let notice: String
    let projects: [SavedProject]?
    let usage: [String: PlanReading]?
    let weeklyTokens: WeeklyTokens?
}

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
func conversationURL(_ raw: String) -> URL? {
    guard !raw.isEmpty else { return nil }
    // Electron can expose loopback links as a bare host:port in AXValue.
    let address = raw.hasPrefix("127.0.0.1:") || raw.hasPrefix("localhost:") || raw.hasPrefix("[::1]:")
        ? "http://" + raw : raw
    return URL(string: address)
}
func idInURL(_ raw: String, _ key: String) -> Bool {
    guard !key.isEmpty, let url = conversationURL(raw) else { return false }
    return url.pathComponents.contains { $0.caseInsensitiveCompare(key) == .orderedSame }
        || URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains {
            $0.value?.caseInsensitiveCompare(key) == .orderedSame
        } == true
}
func linkFor(_ root: AXUIElement, _ chat: Chat) -> AXUIElement? {
    find(root) { e, role in role == "AXLink" && (idInURL(string(e,"AXURL"),chat.key) || idInURL(string(e,"AXValue"),chat.key)) }
}
private func gravitySearchField(_ window: AXUIElement) -> AXUIElement? {
    guard let dialog = find(window, limit: 150, { e, role in
        role == "AXGroup" && string(e, "AXSubrole") == "AXApplicationDialog"
    }) else { return nil }
    return find(dialog, limit: 50) { e, role in
        guard role == "AXComboBox" || role == "AXTextField" else { return false }
        let label = ["AXPlaceholderValue", "AXDescription", "AXTitle"].map { string(e, $0) }.joined(separator: " ").lowercased()
        return label.contains("search") && label.contains("conversation")
    }
}

private func dismissGravitySearch(_ field: AXUIElement, app: NSRunningApplication) {
    guard app.isActive, editorIsFocused(field, app: app) else { return }
    for down in [true, false] {
        CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Escape), keyDown: down)?.postToPid(app.processIdentifier)
    }
}

func gravityResultIndex(labels: [[String]], title: String, project: String, uniqueOnHost: Bool) -> Int? {
    let matches = labels.indices.filter { labels[$0].first == title }
    let scoped = matches.filter { labels[$0].dropFirst().first == project }
    if scoped.count == 1 { return scoped[0] }
    return uniqueOnHost && matches.count == 1 ? matches[0] : nil
}

private func gravitySearchResult(_ field: AXUIElement, chat: Chat, uniqueOnHost: Bool) -> AXUIElement? {
    guard let list = (attribute(field, "AXLinkedUIElements") as? [AXUIElement])?.first(where: { string($0, "AXRole") == "AXList" })
    else { return nil }
    if let link = linkFor(list, chat) { return link }
    // Electron exposes each option as pressable static text, with child labels for title and project.
    var queue = children(list), options: [AXUIElement] = [], labels: [[String]] = []
    var index = 0
    while index < queue.count && index < 500 {
        let node = queue[index]
        index += 1
        let role = string(node, "AXRole")
        if role == "AXGroup" { queue.append(contentsOf: children(node)); continue }
        guard role == "AXStaticText" || role == "AXButton" else { continue }
        var actions: CFArray?
        AXUIElementCopyActionNames(node, &actions)
        guard (actions as? [String])?.contains(kAXPressAction as String) == true else { continue }
        options.append(node)
        labels.append(children(node).map { string($0, "AXValue") }.filter { !$0.isEmpty })
    }
    guard let exact = gravityResultIndex(labels: labels, title: chat.title, project: chat.project, uniqueOnHost: uniqueOnHost) else { return nil }
    return options[exact]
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

private func focusedAntigravityComposer(_ app: NSRunningApplication) -> Bool {
    let root = AXUIElementCreateApplication(app.processIdentifier)
    guard let raw = attribute(root, "AXFocusedUIElement"), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return false }
    let element = raw as! AXUIElement
    return string(element, "AXDescription").lowercased() == "message input"
}

// Use Antigravity's Focus Input command only after its web area confirms the
// conversation, and target its process so a foreground change cannot type elsewhere.
private func focusAntigravityInput(_ app: NSRunningApplication) {
    guard app.isActive,
          let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_L), keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_L), keyDown: false) else { return }
    for event in [down, up] {
        event.flags = .maskCommand
        event.postToPid(app.processIdentifier)
    }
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
    let newChatStarted = PassthroughSubject<Void, Never>()
    @Published var rows:[Chat] = []
    @Published var weeklyTokens: WeeklyTokens?
    @Published var planUsage: [String: PlanReading] = [:]
    @Published var savedProjects: [SavedProject] = []
    @Published var notice = "Loading conversations…"
    @Published var feedback = ""
    @Published var selected = ""
    @Published var launcherMenuTitle = "Open Chat Launcher"
    @Published var hasSavedLayout = false
    @Published var fitHeight = true
    @Published var edgeHide = false
    @Published var displayChoices: [ShelfDisplayChoice] = []
    var process: Process?
    var opening: Task<Void,Never>?
    @Published var enabledRecentSlots = Set<Int>()
    @Published var registeredRecentSlots = Set<Int>()
    var recentTargets: ArraySlice<Chat> { rows.prefix(2) }
    func shortcutSlot(for chat: Chat) -> Int? {
        guard let index = recentTargets.firstIndex(where: { $0.id == chat.id }),
              registeredRecentSlots.contains(index + 1) else { return nil }
        return index + 1
    }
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
                        let projects = snapshot.projects ?? []
                        if self.savedProjects != projects { self.savedProjects = projects }
                        let usage = snapshot.usage ?? [:]
                        if self.planUsage != usage { self.planUsage = usage }
                        if self.weeklyTokens != snapshot.weeklyTokens { self.weeklyTokens = snapshot.weeklyTokens }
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
    var onChooseWorkspace: ((NewChatApp, LaunchProject?) -> Void)?
    func select(_ chat: Chat, via source: ShelfInteraction) {
        ShelfActivity.shared.record(.selectChat, app: NewChatApp(rawValue: chat.app), source: source)
        if let app = NewChatApp(rawValue: chat.app) {
            onChooseWorkspace?(app, LaunchProject(chat, app: app))
        }
        opening?.cancel()
        if selected != chat.id { selected = chat.id }
        opening = Task { await open(chat) }
    }
    func startChat(in source: NewChatApp, project: LaunchProject? = nil) {
        ShelfActivity.shared.record(.requestNewChat, app: source)
        onChooseWorkspace?(source, project)
        opening?.cancel()
        feedback = ""
        opening = Task {
            if source == .opencode, project?.host != nil || NSWorkspace.shared.urlForApplication(withBundleIdentifier: source.bundle) == nil {
                do {
                    try await OpenCode.openTerminal(directory: project?.path ?? NSHomeDirectory(), session: nil, host: project?.host)
                    newChatStarted.send()
                } catch { feedback = error.localizedDescription }
                return
            }
            guard let target = NSWorkspace.shared.urlForApplication(withBundleIdentifier: source.bundle) else {
                feedback = source.rawValue + " is unavailable."
                return
            }
            newChatStarted.send()
            // The Antigravity URL opens the local host. Use the visible workspace's
            // own New Conversation action to retain an active SSH environment.
            if source == .antigravity, (project == nil || project?.host != nil), AXIsProcessTrusted(),
               let app = NSRunningApplication.runningApplications(withBundleIdentifier: source.bundle).first {
                let root = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                let raw = attribute(root, "AXFocusedWindow")
                let focused = raw.flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
                var windows = focused.map { [$0] } ?? []
                if let project {
                    let others = attribute(root, "AXWindows") as? [AXUIElement] ?? []
                    windows += others.filter { candidate in !windows.contains { CFEqual($0, candidate) } }
                    windows = windows.filter { window in
                        let title = string(window, "AXTitle")
                        return project.host.map { title.contains("(SSH: " + $0 + ")") } ?? !title.contains("(SSH: ")
                    }
                }
                for window in windows {
                    let action = find(window, limit: project == nil ? 300 : 1400) { node, role in
                        if let project {
                            guard role == "AXLink" else { return false }
                            return ["AXURL", "AXValue"].contains { attribute in
                                conversationURL(string(node, attribute)).map(project.matchesGravityComposer) == true
                            }
                        }
                        return (role == "AXLink" || role == "AXButton") &&
                            [string(node, "AXDescription"), string(node, "AXTitle")].contains("New Conversation")
                    }
                    if let action {
                        app.unhide()
                        NSApp.yieldActivation(to: app)
                        app.activate(options: [])
                        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                        if AXUIElementPerformAction(action, kAXPressAction as CFString) == .success {
                            for _ in 0..<20 {
                                await pause(75)
                                guard !Task.isCancelled, app.isActive else { return }
                                guard let web = find(window, limit: 40, { _, role in role == "AXWebArea" }),
                                      let url = conversationURL(string(web, "AXURL")),
                                      url.path.isEmpty || url.path == "/",
                                      project?.matchesGravityComposer(url) != false else { continue }
                                if focusedAntigravityComposer(app) { return }
                                focusAntigravityInput(app)
                                await pause(100)
                                guard !Task.isCancelled, app.isActive else { return }
                                if !focusedAntigravityComposer(app), let box = composer(web) {
                                    _ = focusEditor(box, app: app)
                                }
                                return
                            }
                            feedback = "Antigravity did not open the new composer."
                            return
                        }
                    }
                    if project == nil && string(window, "AXTitle").contains("(SSH: ") {
                        feedback = "Open the Antigravity sidebar to start a chat in this SSH workspace."
                        return
                    }
                }
            }
            if let project, source == .antigravity, project.host != nil {
                feedback = AXIsProcessTrusted()
                    ? "Open " + project.name + " in the Antigravity sidebar on " + (project.host ?? "this Mac") + "."
                    : "Selecting an Antigravity project requires Accessibility access."
                return
            }
            if let project, project.host == nil, source != .antigravity {
                var directory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: project.path, isDirectory: &directory), directory.boolValue else {
                    feedback = "Project folder is unavailable: " + project.path
                    return
                }
            }
            do {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                let url: URL
                if let project {
                    guard let destination = project.composerURL else {
                        feedback = "Could not open the selected project."
                        return
                    }
                    url = destination
                } else { url = source.composerURL }
                let app = try await NSWorkspace.shared.open([url], withApplicationAt: target, configuration: configuration)
                if let project, source == .codex, project.host != nil, !Task.isCancelled {
                    let duplicate = savedProjects.contains {
                        $0.app == .codex && $0.host == project.host && $0.name == project.name && $0.key != project.key
                    }
                    let composer = CodexRemoteComposer(app: app, project: project, hasDuplicateNameOnHost: duplicate)
                    let message = await composer.select()
                    if !Task.isCancelled { feedback = message ?? "" }
                }
            } catch {
                if !Task.isCancelled { feedback = error.localizedDescription }
            }
        }
    }
    func pause(_ ms:Int) async { try? await Task.sleep(nanoseconds:UInt64(ms)*1_000_000) }
    private func switchGravityChat(_ chat: Chat, window: AXUIElement, app: NSRunningApplication) async -> Bool {
        var field = gravitySearchField(window)
        if field == nil {
            let sidebar = find(window, limit: 100) { node, _ in
                string(node, "AXDescription") == "Sidebar" || string(node, "AXTitle") == "Sidebar"
            }
            if let link = linkFor(sidebar ?? window, chat),
               AXUIElementPerformAction(link, kAXPressAction as CFString) == .success { return true }
            guard let button = find(window, limit: 200, { node, role in
                role == "AXButton" && [string(node, "AXDescription"), string(node, "AXTitle")].contains("Search Conversations")
            }), AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else { return false }
            for _ in 0..<12 {
                await pause(65)
                guard !Task.isCancelled, app.isActive else { return false }
                field = gravitySearchField(window)
                if field != nil { break }
            }
        }
        guard let field, !Task.isCancelled, app.isActive else { return false }
        guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, chat.title as CFString) == .success else {
            dismissGravitySearch(field, app: app)
            return false
        }
        let sameTitle = rows.filter { $0.app == chat.app && $0.host == chat.host && $0.title == chat.title }
        let ambiguous = sameTitle.contains { $0.key != chat.key && $0.project == chat.project }
        for _ in 0..<25 {
            await pause(80)
            guard !Task.isCancelled, app.isActive else { return false }
            // Updating the query can replace the combobox while results are loading.
            let current = string(field, "AXRole").isEmpty ? gravitySearchField(window) : field
            guard let current else { continue }
            let query = string(current, "AXValue")
            if query.isEmpty { continue }
            guard query == chat.title else { return false }
            if !ambiguous, let result = gravitySearchResult(current, chat: chat, uniqueOnHost: sameTitle.count == 1),
               AXUIElementPerformAction(result, kAXPressAction as CFString) == .success { return true }
        }
        if let current = gravitySearchField(window), string(current, "AXValue") == chat.title {
            dismissGravitySearch(current, app: app)
        }
        return false
    }
    func open(_ chat: Chat) async {
        if chat.app == NewChatApp.opencode.rawValue {
            let unique = !rows.contains { $0.app == chat.app && $0.id != chat.id && $0.title.localizedCaseInsensitiveContains(chat.title) }
            if !(await OpenCode.focusVisibleChat(chat, uniqueTitle: unique)) {
                guard !Task.isCancelled else { return }
                do {
                    try await OpenCode.openTerminal(directory: chat.projectPath ?? chat.project, session: chat.key, host: chat.host)
                } catch { feedback = error.localizedDescription; return }
            }
            feedback = ""
            UserDefaults.standard.set(chat.id, forKey: "lastFocusedChat")
            return
        }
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
            if chat.hasCodexQuestion {
                feedback = ""
                UserDefaults.standard.set(chat.id, forKey: "lastFocusedChat")
                return
            }
            if !AXIsProcessTrusted() {
                feedback = chat.app == "Antigravity"
                    ? "To select this Antigravity chat, enable Chat Shelf in Accessibility."
                    : "Chat opened. Keyboard focus needs Accessibility access."
                return
            }
            let antigravity = chat.app == "Antigravity"
            if !antigravity { await pause(350) }
            guard !Task.isCancelled else { return }
            var window = targetWindow(app, chat)
            if antigravity && window == nil {
                for _ in 0..<12 {
                    await pause(100)
                    guard !Task.isCancelled else { return }
                    window = targetWindow(app, chat)
                    if window != nil { break }
                }
            }
            guard let win = window else { feedback="Open the source workspace, then click again.";return }
            var activeWeb: AXUIElement?
            if antigravity {
                AXUIElementPerformAction(win,kAXRaiseAction as CFString)
                let web = find(win,limit:40) { _,r in r == "AXWebArea" }
                activeWeb = web
                if !idInURL(web.map {string($0,"AXURL")} ?? "",chat.key) {
                    guard await switchGravityChat(chat, window: win, app: app) else {
                        if !Task.isCancelled { feedback = "Couldn’t select this conversation in the Antigravity workspace." }
                        return
                    }
                } else if let field = gravitySearchField(win) {
                    dismissGravitySearch(field, app: app)
                }
            }
            var confirmed = !antigravity
            var focusRequested = false
            for attempt in 0..<16 {
                if attempt > 0 || !antigravity { await pause(antigravity && attempt < 6 ? 50 : 180) }
                guard !Task.isCancelled else { return }
                let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                if front != chat.bundle {
                    if front == Bundle.main.bundleIdentifier || (antigravity && attempt < 2) { continue }
                    feedback = "Focus moved to another app."
                    return
                }
                let w = antigravity ? win : (targetWindow(app, chat) ?? win)
                let web: AXUIElement?
                if antigravity {
                    if activeWeb.map({ string($0, "AXRole") }) != "AXWebArea" {
                        activeWeb = find(w, limit: 40) { _, role in role == "AXWebArea" }
                    }
                    guard let current = activeWeb, idInURL(string(current, "AXURL"), chat.key) else { continue }
                    web = current
                    confirmed = true
                    if focusedAntigravityComposer(app) {
                        feedback = ""
                        UserDefaults.standard.set(chat.id, forKey: "lastFocusedChat")
                        return
                    }
                    if !focusRequested {
                        focusAntigravityInput(app)
                        focusRequested = true
                        continue
                    }
                } else {
                    web = find(w, limit: 110) { e, role in
                        role == "AXWebArea" && (idInURL(string(e, "AXURL"), chat.key) ||
                            string(e, "AXTitle").localizedCaseInsensitiveContains(chat.title))
                    }
                }
                if web == nil {await pause(300)}
                guard !Task.isCancelled, let box=composer(web ?? w) else {continue}
                if focusEditor(box,app:app) { feedback=""; UserDefaults.standard.set(chat.id, forKey:"lastFocusedChat"); return }
            }
            feedback = confirmed ? "Chat opened. Click its message box to type." : "Antigravity did not switch to this conversation."
        } catch { if !Task.isCancelled { feedback = error.localizedDescription } }
    }
}
@MainActor
enum SourceIcons {
    static let icons: [String: NSImage] = {
        var result: [String: NSImage] = [:]
        for bundle in NewChatApp.allCases.map(\.bundle) {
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
        case "OpenCode": return rgb(0xA3B7AA)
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

private struct ShortcutKeycap: View {
    let label: String
    var body: some View {
        Text(verbatim: label)
            .font(.system(size: 9, weight: .medium).monospacedDigit())
            .padding(.horizontal, 3).padding(.vertical, 1)
            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 3))
            .fixedSize().accessibilityHidden(true)
    }
}

struct ChatRow: View {
    static let minimumHeight: CGFloat = 35
    let chat: Chat
    let selected: Bool
    let showsDetail: Bool
    var shortcutSlot: Int? = nil
    var launcherSlot: Int? = nil
    private var shortcutHint: String? {
        let hints = [shortcutSlot.map { "Command Shift " + String($0) }, launcherSlot.map { "Control " + String($0) }].compactMap { $0 }
        return hints.isEmpty ? nil : hints.joined(separator: " or ")
    }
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
        if let shortcutSlot {
            ShortcutKeycap(label: "⌘⇧" + String(shortcutSlot))
                .foregroundStyle(contrast ? colors.secondary : Color.secondary)
        }
        if let launcherSlot {
            ShortcutKeycap(label: "⌃" + String(launcherSlot))
                .foregroundStyle(contrast ? colors.secondary : Color.secondary)
        }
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
        return [chat.displayTitle, chat.app + " · " + time, shortcutHint.map { "Open with " + $0 }, observed, requestLine ?? preview]
            .compactMap { $0 }.joined(separator: "\n")
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { tick in
            let stamp = activityTime(chat.time, at: tick.date)
            let state = chat.isWorking ? workingTime(chat, at: tick.date) : stamp
            let description = [chat.displayTitle, chat.app, shortcutHint ?? "", chat.unread == true ? "Unread" : "", state, requestLine ?? detail ?? ""]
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
                .frame(minHeight: Self.minimumHeight)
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

enum NewChatApp: String, CaseIterable, Identifiable {
    case codex = "Codex", claude = "Claude Code", antigravity = "Antigravity", opencode = "OpenCode"

    var id: String { "new:" + rawValue }
    var bundle: String {
        switch self {
        case .codex: return "com.openai.codex"
        case .claude: return "com.anthropic.claudefordesktop"
        case .opencode: return OpenCode.bundle
        case .antigravity: return "com.google.antigravity"
        }
    }
    var composerURL: URL {
        switch self {
        case .codex: return URL(string: "codex://threads/new")!
        case .claude: return URL(string: "claude://code/new")!
        case .opencode: return OpenCode.draftURL(directory: NSHomeDirectory())!
        case .antigravity: return URL(string: "antigravity://open")!
        }
    }
    var mention: String {
        switch self {
        case .codex: return "@codex"
        case .claude: return "@claude"
        case .opencode: return "@opencode"
        case .antigravity: return "@agy"
        }
    }
    static func mentionQuery(_ query: String) -> String? {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("@") { return text }
        let parts = text.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        if parts.count == 2, parts[0].lowercased() == "/new" {
            let rest = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if rest.hasPrefix("@") { return rest }
        }
        return nil
    }
    static func choices(for query: String) -> [Self]? {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text == "/" || text == "/new" { return allCases }
        let name: String
        if let mentions = mentionQuery(text) {
            name = String(mentions.dropFirst())
        } else {
            let parts = text.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard parts.count == 2, parts[0] == "/new" else { return nil }
            name = String(parts[1])
        }
        if name == "oc" { return [.opencode] }
        return allCases.filter {
            $0.rawValue.lowercased().hasPrefix(name) || $0.mention.dropFirst().hasPrefix(name)
        }
    }
}

enum ProjectMachine {
    case all, local, remote
    var mention: String {
        switch self {
        case .all: return ""
        case .local: return "@local"
        case .remote: return "@remote"
        }
    }
    func includes(_ project: LaunchProject) -> Bool {
        switch self {
        case .all: return true
        case .local: return project.host == nil
        case .remote: return project.host != nil
        }
    }
}

struct LaunchProject: Identifiable, Hashable {
    let app: NewChatApp
    let key, name, path: String
    let host: String?
    let port: Int?
    var id: String { [app.id, host ?? "", port.map(String.init) ?? "", key].joined(separator: "\u{0}") }
    var detail: String {
        let location = host.map { "SSH · " + $0 + (port.map { ":" + String($0) } ?? "") } ?? "This Mac"
        return [location, path != name && !path.isEmpty ? path : nil].compactMap { $0 }.joined(separator: " · ")
    }

    init(_ catalog: SavedProject, app: NewChatApp, recent: LaunchProject?) {
        self.app = app
        key = catalog.key
        name = catalog.name
        path = catalog.path ?? recent?.path ?? ""
        host = catalog.host
        port = nil
    }

    init?(_ chat: Chat, app: NewChatApp) {
        guard chat.app == app.rawValue, chat.projectKey != "__unfiled" else { return nil }
        let folder = chat.projectPath ?? chat.project
        let remote = chat.projectHost ?? chat.host
        self.host = remote == "local" ? nil : remote
        self.port = host == nil ? nil : chat.projectPort
        self.path = folder.hasPrefix("/") || (host != nil && folder.hasPrefix("~/")) ? folder : ""
        self.app = app
        switch app {
        case .antigravity:
            guard let key = chat.projectKey, UUID(uuidString: key) != nil else { return nil }
            self.key = key
        case .codex, .claude, .opencode:
            guard !path.isEmpty, app != .codex || host == nil else { return nil }
            self.key = chat.projectKey ?? path
        }
        let label = (chat.project as NSString).lastPathComponent
        self.name = label.isEmpty ? folder : label
    }

    var composerURL: URL? {
        guard var link = URLComponents(url: app.composerURL, resolvingAgainstBaseURL: false) else { return nil }
        var items: [URLQueryItem]
        switch app {
        case .opencode:
            return host == nil ? OpenCode.draftURL(directory: path) : nil
        case .codex:
            if host != nil { return app.composerURL }
            items = [.init(name: "path", value: path)]
            if key != path { items.append(.init(name: "projectId", value: key)) }
        case .claude:
            if let host {
                items = [.init(name: "ssh_host", value: host), .init(name: "ssh_folder", value: path)]
                if let port { items.append(.init(name: "ssh_port", value: String(port))) }
            } else { items = [.init(name: "folder", value: path)] }
        case .antigravity:
            guard host == nil else { return nil }
            // Antigravity delivers this deep link specifically to its local hub.
            items = [.init(name: "project", value: key)]
        }
        link.queryItems = items
        // The receivers use URLSearchParams, which decodes literal plus as a space.
        link.percentEncodedQuery = link.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return link.url
    }

    func matchesGravityComposer(_ url: URL) -> Bool {
        (url.path.isEmpty || url.path == "/") &&
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains {
                $0.name == "project" && $0.value?.caseInsensitiveCompare(key) == .orderedSame
            } == true
    }
}

@MainActor final class LauncherSelection: NSObject, ObservableObject, NSTextFieldDelegate {
    @Published private(set) var results: [Chat] = []
    @Published private(set) var query = ""
    private let defaults: UserDefaults
    private static let usageKey = "launcherLastUsedByID"
    private var lastUsed: [String: Double]
    private var appActivity: [String: Double] = [:]
    @Published private var appOrder = NewChatApp.allCases

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.lastUsed = defaults.data(forKey: Self.usageKey).flatMap {
            try? JSONDecoder().decode([String: Double].self, from: $0)
        } ?? [:]
        super.init()
        sortApps()
    }

    private func sortApps() {
        let ordered = NewChatApp.allCases.sorted {
            max(lastUsed[$0.id] ?? 0, appActivity[$0.rawValue] ?? 0) >
                max(lastUsed[$1.id] ?? 0, appActivity[$1.rawValue] ?? 0)
        }
        if ordered != appOrder { appOrder = ordered }
    }

    func recordUse(_ app: NewChatApp, project: LaunchProject? = nil, at time: Double = Date().timeIntervalSince1970) {
        lastUsed[app.id] = time
        if let project { lastUsed[project.id] = time }
        if let data = try? JSONEncoder().encode(lastUsed) { defaults.set(data, forKey: Self.usageKey) }
        sortApps()
        dirty = true
        if active { refresh(preserveSelection: true) }
    }

    var newChatChoices: [NewChatApp]? {
        guard let matches = NewChatApp.choices(for: query) else { return nil }
        return appOrder.filter(matches.contains)
    }
    @Published private(set) var projectChoices: [LaunchProject]? = nil
    var usesMentions: Bool { NewChatApp.mentionQuery(query) != nil }
    var projectCommand: (app: NewChatApp, filter: String, machine: ProjectMachine)? {
        let command = NewChatApp.mentionQuery(query) ?? query
        guard let marker = command.range(of: " @"),
              let apps = NewChatApp.choices(for: String(command[..<marker.lowerBound])),
              apps.count == 1 else { return nil }
        var machine: ProjectMachine = .all
        var words: [String] = []
        for word in command[marker.lowerBound...].split(whereSeparator: { $0.isWhitespace }) {
            switch word.lowercased() {
            case "@local": machine = .local
            case "@remote", "@ssh": machine = .remote
            default: words.append(String(word))
            }
        }
        let filter = words.joined(separator: " ")
        return (apps[0], filter.hasPrefix("@") ? String(filter.dropFirst()) : filter, machine)
    }

    func pickProject(_ app: NewChatApp) {
        recordUse(app)
        replaceQuery((usesMentions ? app.mention : "/new " + app.rawValue.lowercased()) + " @")
    }

    func completeProject(_ project: LaunchProject) {
        let prefix = usesMentions ? project.app.mention : "/new " + project.app.rawValue.lowercased()
        var machine = projectCommand?.machine ?? .all
        if machine == .all, projectChoices?.contains(where: {
            $0.name.localizedCaseInsensitiveCompare(project.name) == .orderedSame && ($0.host == nil) != (project.host == nil)
        }) == true {
            machine = project.host == nil ? .local : .remote
        }
        let scope = machine == .all ? "" : " " + machine.mention
        replaceQuery(prefix + scope + " @" + project.name)
        // Identically named projects can live on different hosts.
        id = project.id
    }

    private func replaceQuery(_ command: String) {
        field.stringValue = command
        search(command)
        field.window?.makeFirstResponder(field)
        field.currentEditor()?.selectedRange = NSRange(location: command.utf16.count, length: 0)
    }

    private static let batch = 24
    @Published private(set) var visibleCount = batch
    @Published private(set) var openings = 0
    private var source: [Chat] = []
    private var catalog: [SavedProject] = []
    private var index: [(title: String, text: String)]?
    private var dirty = true
    @Published private(set) var active = false
    lazy var field: NSTextField = {
        let field = NSTextField()
        (field.cell as? NSTextFieldCell)?.allowedInputSourceLocales = ["en"]
        field.placeholderString = "Search chats or type @ for a new chat"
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

    func updateSource(_ chats: [Chat], catalog: [SavedProject] = []) {
        self.catalog = catalog
        source = chats
        appActivity = chats.reduce(into: [:]) { times, chat in
            times[chat.app] = max(times[chat.app] ?? 0, chat.time)
        }
        sortApps()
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
        if let command = projectCommand {
            let tokens = folded(command.filter).split(whereSeparator: { $0.isWhitespace })
            var activity: [String: Double] = [:]
            var projects = source.sorted(by: Chat.moreRecent).compactMap { chat -> LaunchProject? in
                guard let project = LaunchProject(chat, app: command.app), activity[project.id] == nil else { return nil }
                activity[project.id] = chat.time
                return project
            }
            if !catalog.isEmpty {
                var positions = Dictionary(uniqueKeysWithValues: projects.indices.map { (projects[$0].id, $0) })
                for entry in catalog where entry.app == command.app {
                    let item = LaunchProject(entry, app: command.app, recent: nil)
                    if let index = positions[item.id] {
                        projects[index] = LaunchProject(entry, app: command.app, recent: projects[index])
                    } else {
                        positions[item.id] = projects.count
                        projects.append(item)
                    }
                }
            }
            let choices = projects.filter { project in
                guard command.machine.includes(project) else { return false }
                let text = folded(project.name + " " + project.detail)
                return tokens.allSatisfy { text.contains($0) }
            }.sorted {
                max(activity[$0.id] ?? 0, lastUsed[$0.id] ?? 0) >
                    max(activity[$1.id] ?? 0, lastUsed[$1.id] ?? 0)
            }
            if projectChoices != choices { projectChoices = choices }
            if !results.isEmpty { results = [] }
            if !preserveSelection || !choices.contains(where: { $0.id == id }) { id = choices.first?.id }
            dirty = false
            return
        }
        if projectChoices != nil { projectChoices = nil }
        if let choices = newChatChoices {
            if !results.isEmpty { results = [] }
            if !preserveSelection || !choices.contains(where: { $0.id == id }) { id = choices.first?.id }
            dirty = false
            return
        }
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

    var numberedIDs: [String] {
        if let projects = projectChoices { return projects.prefix(9).map(\.id) }
        if let apps = newChatChoices { return apps.prefix(9).map(\.id) }
        return results.prefix(9).map(\.id)
    }

    func slot(for id: String) -> Int? { numberedIDs.firstIndex(of: id).map { $0 + 1 } }

    func selectSlot(_ slot: Int) -> Bool {
        let ids = numberedIDs
        guard slot > 0, slot <= ids.count else { return false }
        id = ids[slot - 1]
        return true
    }

    @Published var id: String?
    func reset(_ chats: [Chat]) { id = chats.first?.id }
    func step(_ offset: Int, in chats: [Chat]) {
        if let keys = projectChoices?.map(\.id) ?? newChatChoices?.map(\.id) {
            guard let index = keys.firstIndex(of: id ?? "") else { return }
            id = keys[min(keys.count - 1, max(0, index + offset))]
            return
        }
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

enum RecentShortcut: Int, CaseIterable {
    case first = 1, second

    var title: String { self == .first ? "First chat  ⌘⇧1" : "Second chat  ⌘⇧2" }
    var preference: String { "recentShortcut" + String(rawValue) + "Enabled" }

    static func enabled(in defaults: UserDefaults) -> Set<Int> {
        Set(allCases.filter { defaults.bool(forKey: $0.preference) }.map(\.rawValue))
    }
}

struct LauncherShortcut: Codable, Equatable {
    static func saved(in defaults: UserDefaults) -> Self? {
        guard let data = defaults.data(forKey: "launcherShortcut") else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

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
    let openActivity: () -> Void
    let editShortcut: () -> Void
    let setRecentShortcut: (RecentShortcut, Bool) -> Void
    let choose: (Chat) -> Void
    var newChat: (NewChatApp, LaunchProject?) -> Void = { _, _ in }
    var saveLayout: () -> Void = {}
    var loadLayout: () -> Void = {}
    var setWidth: (CGFloat) -> Void = { _ in }
    var toggleHeight: () -> Void = {}
    var setDisplayAutoHide: (String, Bool) -> Void = { _, _ in }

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
                showsDetail: store.detailedIDs.contains(chat.id), shortcutSlot: store.shortcutSlot(for: chat),
                launcherSlot: selection.active ? selection.slot(for: chat.id) : nil,
                compact: compact, theme: theme, action: { choose(chat) })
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
            shelf(width: geometry.size.width)
        }
    }

    private func shelf(width: CGFloat) -> some View {
        let compact = width < 300
        return VStack(alignment: .leading, spacing: 0) {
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
                        Button("Activity…", action: openActivity)
                        Button(store.launcherMenuTitle, action: openLauncher)
                        Button("Set Launcher Shortcut…", action: editShortcut)
                        Menu("Recent Chat Shortcuts") {
                            ForEach(RecentShortcut.allCases, id: \.self) { shortcut in
                                Toggle(shortcut.title, isOn: Binding(
                                    get: { store.enabledRecentSlots.contains(shortcut.rawValue) },
                                    set: { setRecentShortcut(shortcut, $0) }))
                            }
                        }
                        Divider()
                        Button("Save Layout", action: saveLayout)
                        Button("Load Layout", action: loadLayout).disabled(!store.hasSavedLayout)
                        Divider()
                        Menu("Shelf Width") {
                            ForEach([240, 314, 400, 500], id: \.self) { points in
                                Button { setWidth(CGFloat(points)) } label: {
                                    if Int(width.rounded()) == points {
                                        Label("\(points) pt", systemImage: "checkmark")
                                    } else { Text("\(points) pt") }
                                }
                            }
                        }
                        Button(action: toggleHeight) {
                            if store.fitHeight { Label("Fit Screen Height", systemImage: "checkmark") }
                            else { Text("Fit Screen Height") }
                        }
                        Menu("Display Behavior") {
                            ForEach(store.displayChoices) { display in
                                Menu(display.name) {
                                    Picker("Visibility", selection: Binding(get: { display.autoHide }, set: { setDisplayAutoHide(display.id, $0) })) {
                                        Text("Always Visible").tag(false)
                                        Text("Auto-hide at Left Edge").tag(true)
                                    }.pickerStyle(.inline).labelsHidden()
                                }
                            }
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
                        Image(systemName: "gearshape")
                            .font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
                            .frame(width: compact ? 20 : 28, height: 24).contentShape(Rectangle())
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                     .accessibilityLabel("Settings").help("Settings")
                }
                if !launcher {
                    ZStack {
                        WindowDragRegion().accessibilityHidden(true)
                        PlanUsageBar(readings: store.planUsage, weekly: store.weeklyTokens, compact: compact)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity).frame(height: 22)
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
                            .frame(width: compact ? 20 : 28, height: 24).contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Group chats").accessibilityValue(mode.rawValue)
                    .help("Group chats · " + mode.rawValue)
                }
            }
            .padding(.horizontal, compact && !launcher ? 5 : (compact ? 9 : 14)).padding(.top, launcher ? 14 : 10).padding(.bottom, 8)

            if !store.notice.isEmpty {
                Text(store.notice)
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 16).padding(.bottom, 8)
            }
            if launcher, let projects = selection.projectChoices {
                if projects.isEmpty { Text("No matching projects").foregroundStyle(.secondary).padding() }
            } else if launcher, let choices = selection.newChatChoices {
                if choices.isEmpty { Text("No matching apps").foregroundStyle(.secondary).padding() }
            } else if launcher && !selection.query.isEmpty && selection.results.isEmpty {
                Text("No matching chats").foregroundStyle(.secondary).padding()
            } else if store.rows.isEmpty && store.notice.isEmpty {
                Text("No recent chats").foregroundStyle(.secondary).padding()
            }

            ScrollViewReader { proxy in
                List {
                    if launcher, let projects = selection.projectChoices {
                        ForEach(projects) { project in
                            Button { newChat(project.app, project) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: project.host == nil ? "folder" : "network")
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: project.name)
                                        if !project.detail.isEmpty {
                                            Text(verbatim: project.detail).font(.caption).foregroundStyle(.secondary)
                                                .lineLimit(1).truncationMode(.middle)
                                        }
                                    }
                                    Spacer()
                                    if let slot = selection.slot(for: project.id) {
                                        ShortcutKeycap(label: "⌃" + String(slot)).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(RoundedRectangle(cornerRadius: 7)
                                    .fill(selection.id == project.id ? Color.primary.opacity(0.09) : .clear))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            .accessibilityAddTraits(selection.id == project.id ? .isSelected : [])
                        }
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    } else if launcher, let choices = selection.newChatChoices {
                        ForEach(choices) { app in
                            Button {
                                if selection.usesMentions { selection.pickProject(app) }
                                else { newChat(app, nil) }
                            } label: {
                                HStack(spacing: 10) {
                                    if let icon = SourceIcons.icons[app.bundle] {
                                        Image(nsImage: icon).resizable().frame(width: 22, height: 22)
                                    }
                                    if selection.usesMentions {
                                        Text(verbatim: app.mention)
                                        Text(app.rawValue).foregroundStyle(.secondary)
                                    } else { Text("New chat in " + app.rawValue) }
                                    Spacer()
                                    if let slot = selection.slot(for: app.id) {
                                        ShortcutKeycap(label: "⌃" + String(slot)).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, 12).padding(.vertical, 9)
                                .background(RoundedRectangle(cornerRadius: 7)
                                    .fill(selection.id == app.id ? Color.primary.opacity(0.09) : .clear))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selection.id == app.id ? .isSelected : [])
                        }
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    } else if mode == .recents {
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
                    Text("↑ ↓  Navigate")
                    Text("⌃1–9  Choose")
                    Text(selection.usesMentions && selection.projectChoices == nil ? "↵  Choose app" : "↵  Open")
                    if let project = selection.projectChoices?.first(where: { $0.id == selection.id }) {
                        Button("⇥  Complete") { selection.completeProject(project) }.buttonStyle(.plain)
                    }
                    if let app = selection.newChatChoices?.first(where: { $0.id == selection.id }) {
                        Button("⇥  Project…") { selection.pickProject(app) }.buttonStyle(.plain)
                    }
                    Spacer(); Text("esc  Close")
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

final class ShelfHostingView<Content: View>: NSHostingView<Content> {
    private weak var list: NSScrollView?

    private var scrollSubscriptions = Set<AnyCancellable>()
    private var pendingRestore: DispatchWorkItem?
    private var liveScrolling = false

    func trackShelfPosition(_ store: Inbox) {
        // Published sends before SwiftUI applies the new collection. Capture the
        // actual visible outline items while their original frames still exist.
        store.$rows.dropFirst().sink { [weak self] _ in self?.capturePosition() }
            .store(in: &scrollSubscriptions)
        store.newChatStarted.sink { [weak self] in
            self?.pendingRestore?.cancel()
            self?.pendingRestore = nil
            if let list = self?.list { self?.scroll(list, to: -list.contentInsets.top) }
        }.store(in: &scrollSubscriptions)
        for notification in [NSScrollView.willStartLiveScrollNotification, NSScrollView.didEndLiveScrollNotification] {
            NotificationCenter.default.publisher(for: notification).sink { [weak self] note in
                guard let self, let scroll = note.object as? NSScrollView, scroll === self.list else { return }
                self.liveScrolling = note.name == NSScrollView.willStartLiveScrollNotification
                self.pendingRestore?.cancel()
                self.pendingRestore = nil
            }.store(in: &scrollSubscriptions)
        }
    }

    private func scroll(_ list: NSScrollView, to y: CGFloat) {
        let clip = list.contentView
        var bounds = clip.bounds
        bounds.origin.y = y
        let target = clip.constrainBoundsRect(bounds).origin
        if abs(target.y - clip.bounds.minY) > 0.5 {
            clip.scroll(to: target)
            list.reflectScrolledClipView(clip)
        }
    }

    private func capturePosition() {
        guard !liveScrolling, pendingRestore == nil, let list,
              let outline = list.documentView as? NSOutlineView else { return }
        let y = list.contentView.bounds.minY
        let atTop = y + list.contentInsets.top <= 3
        let range = outline.rows(in: outline.visibleRect)
        var anchors: [(item: Any, offset: CGFloat)] = []
        if !atTop, range.length > 0 {
            for row in range.location..<NSMaxRange(range) {
                if let item = outline.item(atRow: row) {
                    anchors.append((item, y - outline.rect(ofRow: row).minY))
                }
            }
        }
        let restore = DispatchWorkItem { [weak self, weak list, weak outline] in
            guard let self else { return }
            self.pendingRestore = nil
            guard !self.liveScrolling, let list, let outline else { return }
            self.layoutSubtreeIfNeeded()
            if atTop {
                self.scroll(list, to: -list.contentInsets.top)
            } else {
                for anchor in anchors {
                    let row = outline.row(forItem: anchor.item)
                    if row >= 0 {
                        self.scroll(list, to: outline.rect(ofRow: row).minY + anchor.offset)
                        break
                    }
                }
            }
        }
        pendingRestore = restore
        DispatchQueue.main.async(execute: restore)
    }

    override func layout() {
        super.layout()
        if list?.window == nil { list = firstScrollView(in: self) }
        guard let list else { return }
        if list.scrollerStyle != .overlay { list.scrollerStyle = .overlay }
        // SwiftUI configures this list with a one-point step for line-based wheels.
        // AppKit applies this increment only to line input and handles precise gestures itself.
        if list.verticalLineScroll != ChatRow.minimumHeight { list.verticalLineScroll = ChatRow.minimumHeight }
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
    var handleSlot: ((Int) -> Bool)?
    var handleKey: ((UInt16) -> Bool)?

    private var shortcutTap: CFMachPort?

    override func becomeKey() {
        super.becomeKey()
        guard shortcutTap == nil, AXIsProcessTrusted() else { return }
        // Mission Control can own these digits before AppKit receives them. The
        // tap is attached only while the launcher is key and handles only slot keys.
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let panel = Unmanaged<LauncherPanel>.fromOpaque(context).takeUnretainedValue()
            return MainActor.assumeIsolated {
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = panel.shortcutTap { CGEvent.tapEnable(tap: tap, enable: true) }
                } else if type == .keyDown, panel.isKeyWindow, NSApp.isActive,
                          event.flags.intersection([.maskControl, .maskShift, .maskAlternate, .maskCommand]) == .maskControl,
                          let key = NSEvent(cgEvent: event), panel.performSlot(key) {
                    return nil
                }
                return Unmanaged.passUnretained(event)
            }
        }
        for location: CGEventTapLocation in [.cghidEventTap, .cgSessionEventTap] {
            guard let tap = CGEvent.tapCreate(tap: location, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: 1 << CGEventType.keyDown.rawValue, callback: callback,
                userInfo: Unmanaged.passUnretained(self).toOpaque()) else { continue }
            shortcutTap = tap
            CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            break
        }
    }

    override func resignKey() {
        if let tap = shortcutTap { CFMachPortInvalidate(tap); shortcutTap = nil }
        super.resignKey()
    }

    private func performSlot(_ event: NSEvent) -> Bool {
        guard isKeyWindow, event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .control,
              (firstResponder as? NSTextView)?.hasMarkedText() != true,
              let text = event.characters(byApplyingModifiers: []), text.count == 1,
              let slot = Int(text), (1...9).contains(slot) else { return false }
        return event.isARepeat || handleSlot?(slot) == true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        performSlot(event) || super.performKeyEquivalent(with: event)
    }
    override var canBecomeKey: Bool { true }
    override func sendEvent(_ event: NSEvent) {
        if performSlot(event) { return }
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
    private var activityWindow: NSWindow?
    private var edgeSurface: EdgeSurface!
    private var edgeTimer: Timer?
    private var menuDepth = 0
    private var hideAfter: TimeInterval = 0
    private let displaySettings = ShelfDisplaySettings(defaults: .standard)
    private var activeDisplayID: String?
    private var lastScreenNumber: NSNumber?
    private var manualHidden = false
    private var fittingPanel = false
    private var heightItem: NSMenuItem?
    private var edgeItem: NSMenuItem?
    let selection = LauncherSelection()
    private var launcherFeed: AnyCancellable?
    var panel: NSPanel!
    var launcher: LauncherPanel!
    var item: NSStatusItem!
    private var accessibilityItem: NSMenuItem?
    private var recentHotKeys: [Int: EventHotKeyRef] = [:]
    private var recentKeyRetry: Timer?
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
        store.hasSavedLayout = layout.hasSaved
        store.onChooseWorkspace = { [weak self] app, project in self?.selection.recordUse(app, project: project) }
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
        let shelfContent = ShelfHostingView(rootView: listView(launcher: false))
        shelfContent.trackShelfPosition(store)
        edgeSurface = EdgeSurface(content: shelfContent,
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
        updateConnectedDisplays()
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
        launcherFeed = store.$rows.combineLatest(store.$savedProjects).sink { [weak self] rows, catalog in
            self?.selection.updateSource(rows, catalog: catalog)
        }
        launcher.contentView = ShelfHostingView(rootView: listView(launcher: true).ignoresSafeArea(.container, edges: .top))
        launcher.contentView?.layoutSubtreeIfNeeded()
        launcher.initialFirstResponder = selection.field
        launcher.handleSlot = { [weak self] slot in
            guard let self, self.selection.selectSlot(slot) else { return false }
            return self.launcherKey(UInt16(kVK_Return), via: .launcherNumber(slot))
        }
        launcher.handleKey = { [weak self] key in self?.launcherKey(key) ?? false }

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: "Chat Shelf")
        let menu = NSMenu()
        launchItem = menu.addItem(withTitle: store.launcherMenuTitle, action: #selector(toggleLauncher), keyEquivalent: "")
        launchItem?.target = self
        menu.addItem(withTitle: "Set Launcher Shortcut…", action: #selector(setLauncherShortcut), keyEquivalent: "").target = self
        let shortcuts = NSMenu(title: "Recent Chat Shortcuts")
        shortcuts.delegate = self
        for shortcut in RecentShortcut.allCases {
            let entry = shortcuts.addItem(withTitle: shortcut.title, action: #selector(toggleRecentShortcut(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = shortcut.rawValue
        }
        menu.addItem(withTitle: shortcuts.title, action: nil, keyEquivalent: "").submenu = shortcuts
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
        menu.addItem(withTitle: "Activity…", action: #selector(showActivity), keyEquivalent: "").target = self
        accessibilityItem = menu.addItem(withTitle: "Accessibility Settings…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
        accessibilityItem?.target = self
        menu.addItem(withTitle: "Quit Chat Shelf", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        item.menu = menu
        reveal()
        updateEdgeTimer()
        store.start()
    }

    func listView(launcher: Bool) -> RecentChats {
        RecentChats(store: store, selection: selection, launcher: launcher,
                    openLauncher: { [weak self] in self?.toggleLauncher() },
                    openActivity: { [weak self] in self?.showActivity() },
                    editShortcut: { [weak self] in self?.setLauncherShortcut() },
                    setRecentShortcut: { [weak self] shortcut, enabled in self?.setRecentShortcut(shortcut, enabled: enabled) },
                    choose: { [weak self] chat in
                        guard let self else { return }
                        if launcher { self.launcher.orderOut(nil) }
                        self.store.select(chat, via: launcher ? .launcherClick : .shelf)
                    }, newChat: { [weak self] app, project in self?.launchNewChat(app, project: project) }, saveLayout: { [weak self] in self?.saveLayout() },
                    loadLayout: { [weak self] in self?.loadLayout() },
                    setWidth: { [weak self] in self?.setShelfWidth($0) },
                    toggleHeight: { [weak self] in self?.toggleFitHeight() },
                    setDisplayAutoHide: { [weak self] id, enabled in self?.setDisplayAutoHide(enabled, on: id) })
    }

    @objc func showActivity() {
        ShelfActivity.shared.prune()
        if activityWindow == nil {
            let view = ScrollView { ShelfActivityView(activity: .shared) }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 415),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "Activity"
            window.minSize = NSSize(width: 405, height: 320)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view)
            window.center()
            activityWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        activityWindow?.makeKeyAndOrderFront(nil)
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
            guard error == noErr, id.signature == 0x53484C46 || id.signature == 0x52534C54 else { return OSStatus(eventNotHandledErr) }
            let delegate = Unmanaged<ShelfDelegate>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                if id.signature == 0x52534C54 {
                    let slot = Int(id.id)
                    if !delegate.recordingShortcut, delegate.store.registeredRecentSlots.contains(slot),
                       delegate.store.recentTargets.indices.contains(slot - 1) {
                        delegate.launcher?.orderOut(nil)
                        delegate.store.select(delegate.store.recentTargets[slot - 1], via: .recentShortcut(slot))
                    }
                } else if delegate.hotKey != nil, delegate.hotkeyID == id.id {
                    if delegate.recordingShortcut { NSApp.stopModal() }
                    else { delegate.toggleLauncher() }
                }
            }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard result == noErr else { return }
        store.enabledRecentSlots = RecentShortcut.enabled(in: .standard)
        registerRecentShortcuts()
        if let custom = LauncherShortcut.saved(in: .standard), !installShortcut(custom) {
            store.launcherMenuTitle = "Open Chat Launcher (shortcut unavailable)"
        }
    }

    @objc private func toggleRecentShortcut(_ sender: NSMenuItem) {
        guard let shortcut = RecentShortcut(rawValue: sender.tag) else { return }
        setRecentShortcut(shortcut, enabled: !store.enabledRecentSlots.contains(sender.tag))
    }

    private func setRecentShortcut(_ shortcut: RecentShortcut, enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: shortcut.preference)
        store.enabledRecentSlots = RecentShortcut.enabled(in: .standard)
        registerRecentShortcuts()
    }

    private func registerRecentShortcuts() {
        let keys = [kVK_ANSI_1, kVK_ANSI_2]
        for (index, key) in keys.enumerated() {
            let slot = index + 1
            guard store.enabledRecentSlots.contains(slot) else {
                if let reference = recentHotKeys.removeValue(forKey: slot) { UnregisterEventHotKey(reference) }
                continue
            }
            guard recentHotKeys[slot] == nil else { continue }
            var reference: EventHotKeyRef?
            let id = EventHotKeyID(signature: 0x52534C54, id: UInt32(slot))
            let result = RegisterEventHotKey(UInt32(key), UInt32(cmdKey | shiftKey), id,
                                             GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &reference)
            if result == noErr, let reference { recentHotKeys[slot] = reference }
        }
        let slots = Set(recentHotKeys.keys)
        if slots != store.registeredRecentSlots { store.registeredRecentSlots = slots }
        if slots == store.enabledRecentSlots {
            recentKeyRetry?.invalidate()
            recentKeyRetry = nil
        } else if recentKeyRetry == nil {
            recentKeyRetry = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.registerRecentShortcuts() }
            }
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
        if LauncherShortcut.saved(in: .standard) != nil { alert.addButton(withTitle: "Remove Shortcut") }
        let status = NSTextField(labelWithString: activeShortcut.map { "Current shortcut: " + $0.label } ?? "No active shortcut")
        status.frame = NSRect(x: 0, y: 0, width: 310, height: 22)
        alert.accessoryView = status
        let previous = NSWorkspace.shared.frontmostApplication
        recordingShortcut = true
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === alert.window else { return event }
            if event.keyCode == kVK_Escape { NSApp.stopModal(); return nil }
            if [kVK_Tab, kVK_Space, kVK_Return].contains(Int(event.keyCode)),
               event.modifierFlags.intersection([.control, .command, .option]).isEmpty { return event }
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
        if alert.runModal() == .alertSecondButtonReturn {
            if let hotKey { UnregisterEventHotKey(hotKey) }
            hotKey = nil
            activeShortcut = nil
            UserDefaults.standard.removeObject(forKey: "launcherShortcut")
            store.launcherMenuTitle = "Open Chat Launcher"
            launchItem?.title = store.launcherMenuTitle
        }
        if let monitor { NSEvent.removeMonitor(monitor) }
        recordingShortcut = false
        if let previous, previous != NSRunningApplication.current, NSApp.isActive {
            NSApp.yieldActivation(to: previous)
            previous.activate(options: [])
        }
    }

    func launchNewChat(_ app: NewChatApp, project: LaunchProject? = nil) {
        launcher.orderOut(nil)
        store.startChat(in: app, project: project)
    }

    func launcherKey(_ key: UInt16, via source: ShelfInteraction = .launcherReturn) -> Bool {
        switch Int(key) {
        case kVK_DownArrow: selection.step(1, in: selection.results)
        case kVK_UpArrow: selection.step(-1, in: selection.results)
        case kVK_Tab:
            if let projects = selection.projectChoices {
                if let project = projects.first(where: { $0.id == selection.id }) { selection.completeProject(project) }
                return true
            }
            guard let app = selection.newChatChoices?.first(where: { $0.id == selection.id }) else { return false }
            selection.pickProject(app)
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if let projects = selection.projectChoices {
                if let project = projects.first(where: { $0.id == selection.id }) { launchNewChat(project.app, project: project) }
                return true
            }
            if let choices = selection.newChatChoices {
                if let app = choices.first(where: { $0.id == selection.id }) {
                    if selection.usesMentions { selection.pickProject(app) }
                    else { launchNewChat(app) }
                }
                return true
            }
            guard let chat = selection.results.first(where: { $0.id == selection.id }) else { return true }
            launcher.orderOut(nil); store.select(chat, via: source)
        case kVK_Escape: dismissLauncher()
        default: return false
        }
        return true
    }

    @objc func toggleLauncher() {
        if launcher.isVisible && launcher.isKeyWindow { dismissLauncher(); return }
        previousApp = NSWorkspace.shared.frontmostApplication
        ShelfActivity.shared.record(.openLauncher)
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

    private func refreshDisplayChoices() {
        let screens = NSScreen.screens
        let builtIn = ShelfDisplaySettings.builtIn
        var names = [(builtIn, screens.first { $0.shelfDisplayID == builtIn }?.localizedName ?? "Built-in Display")]
        names += screens.filter { $0.shelfDisplayID != builtIn }.map { ($0.shelfDisplayID, $0.localizedName) }
        let choices = names.map { ShelfDisplayChoice(id: $0.0, name: $0.1, autoHide: displaySettings.autoHide(on: $0.0)) }
        if choices != store.displayChoices { store.displayChoices = choices }
    }

    private func updateConnectedDisplays() {
        guard panel != nil else { return }
        refreshDisplayChoices()
        let screens = NSScreen.screens
        let id = displaySettings.destination(connected: screens.map(\.shelfDisplayID), current: shelfScreen?.shelfDisplayID)
        guard let screen = screens.first(where: { $0.shelfDisplayID == id }) else { return }
        if displaySettings.preferred == nil { displaySettings.prefer(screen.shelfDisplayID) }
        updatePanelFrame(on: screen)
    }

    private func updatePanelFrame(on target: NSScreen? = nil) {
        guard let panel, !fittingPanel, let screen = target ?? shelfScreen else { return }
        fittingPanel = true
        defer { fittingPanel = false }
        lastScreenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        let id = screen.shelfDisplayID
        let switched = activeDisplayID != id
        activeDisplayID = id
        let autoHide = displaySettings.autoHide(on: id)
        let changedMode = autoHide != store.edgeHide
        if changedMode { store.edgeHide = autoHide }
        let area = screen.visibleFrame
        var base = panel.frame
        if target != nil && (panel.screen?.shelfDisplayID != id || !area.intersects(base)) {
            base.origin = CGPoint(x: area.minX, y: area.maxY - min(area.height, base.height))
        }
        let frame = ShelfPlacement.frame(base, in: area, fit: store.fitHeight, dock: autoHide)
        if panel.frame != frame { panel.setFrame(frame, display: panel.isVisible) }
        if switched || changedMode {
            updateEdgeTimer()
            hideAfter = ProcessInfo.processInfo.systemUptime + 0.5
            if !manualHidden { presentShelf(true, animated: false) }
        }
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) { updateConnectedDisplays() }
    func windowDidChangeScreen(_ notification: Notification) {
        guard notification.object as? NSWindow === panel, !fittingPanel else { return }
        if (NSEvent.pressedMouseButtons & 1 != 0 || layout.busy), let screen = panel.screen {
            displaySettings.prefer(screen.shelfDisplayID)
        }
        updatePanelFrame()
    }
    func windowDidEndLiveResize(_ notification: Notification) {
        if notification.object as? NSWindow === panel { updatePanelFrame() }
    }
    func setShelfWidth(_ width: CGFloat) {
        guard let screen = shelfScreen else { return }
        let area = screen.visibleFrame
        var frame = panel.frame
        frame.size.width = min(max(width, panel.minSize.width), area.width)
        frame.origin.x = store.edgeHide ? area.minX : min(max(frame.minX, area.minX), area.maxX - frame.width)
        panel.setFrame(frame, display: true)
        panel.saveFrame(usingName: "ChatShelfPanel")
    }

    @objc func toggleFitHeight() {
        store.fitHeight.toggle()
        UserDefaults.standard.set(store.fitHeight, forKey: "shelfFitScreenHeight")
        updatePanelFrame()
    }
    private func setDisplayAutoHide(_ value: Bool, on id: String) {
        displaySettings.setAutoHide(value, on: id)
        refreshDisplayChoices()
        if let screen = shelfScreen, screen.shelfDisplayID == id {
            updatePanelFrame(on: screen)
        }
    }

    @objc func toggleAutoHide() {
        guard let screen = shelfScreen else { return }
        setDisplayAutoHide(!store.edgeHide, on: screen.shelfDisplayID)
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
        for entry in menu.items where entry.action == #selector(toggleRecentShortcut(_:)) {
            entry.state = store.enabledRecentSlots.contains(entry.tag) ? .on : .off
        }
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
        if url.host == "open", let chat = store.rows.first(where: { $0.key == url.lastPathComponent }) { store.select(chat, via: .link) }
    }
    func applicationWillTerminate(_ n: Notification) {
        edgeTimer?.invalidate()
        recentKeyRetry?.invalidate()
        for reference in recentHotKeys.values { UnregisterEventHotKey(reference) }
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        if let process = store.process, process.isRunning { process.terminate() }
    }
}
