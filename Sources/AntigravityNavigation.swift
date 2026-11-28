import AppKit
import ApplicationServices

// Antigravity virtualizes its project list. Advance through rendered rows and
// press only a conversation link whose path identifies the requested chat.
enum AntigravityNavigation {
    static func conversationID(_ raw: String) -> String? {
        guard let url = conversationURL(raw), let host = url.host,
              ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host.lowercased()),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        let parts = url.pathComponents
        guard parts.count == 3, parts[1] == "c" else { return nil }
        return parts[2].lowercased()
    }

    private struct Page {
        var target: AXUIElement?
        var links: [(id: String, element: AXUIElement)] = []
        var disclosure: AXUIElement?
        var more: AXUIElement?

        mutating func scan(_ node: AXUIElement, chat: Chat) {
            let role = string(node, "AXRole")
            switch role {
            case "AXLink":
                let raw = string(node, "AXURL")
                guard let id = AntigravityNavigation.conversationID(raw.isEmpty ? string(node, "AXValue") : raw) else { return }
                links.append((id, node))
                if id == chat.key.lowercased() { target = node }
            case "AXButton":
                let title = string(node, "AXTitle")
                if [chat.project, "Projects", "Conversations"].contains(title),
                   attribute(node, "AXExpanded") as? Bool == false { disclosure = node }
                let label = title.isEmpty ? string(node, "AXDescription") : title
                if label.hasPrefix("See ") && label.localizedCaseInsensitiveContains("more") { more = node }
            case "AXStaticText", "AXImage", "AXTextField", "AXComboBox", "AXMenuBar":
                break
            default:
                for child in children(node) {
                    scan(child, chat: chat)
                    if target != nil { return }
                }
            }
        }
    }

    private static func sidebar(in window: AXUIElement) -> AXUIElement? {
        find(window, limit: 150) { node, role in
            role == "AXGroup" && (string(node, "AXDescription") == "Sidebar" || string(node, "AXTitle") == "Sidebar")
        }
    }

    @MainActor static func open(_ chat: Chat, in window: AXUIElement, alreadySelected: Bool) async -> Bool {
        var sidebar = sidebar(in: window)
        if sidebar == nil {
            guard let toggle = find(window, limit: 220, { node, role in
                role == "AXButton" && [string(node, "AXDescription"), string(node, "AXTitle")].contains("Toggle Sidebar")
            }) else { return false }
            if attribute(toggle, "AXExpanded") as? Bool == false {
                guard AXUIElementPerformAction(toggle, kAXPressAction as CFString) == .success else { return false }
            }
        }
        for _ in 0..<15 where sidebar == nil && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 50_000_000)
            sidebar = Self.sidebar(in: window)
        }
        guard let sidebar, !Task.isCancelled else { return false }
        if alreadySelected { return true }
        var upwards = true
        var lastBoundary: String?
        var stationary = 0
        var pressed = [AXUIElement]()
        let deadline = ProcessInfo.processInfo.systemUptime + 18
        while !Task.isCancelled && ProcessInfo.processInfo.systemUptime < deadline {
            var page = Page()
            page.scan(sidebar, chat: chat)
            if let target = page.target {
                return AXUIElementPerformAction(target, kAXPressAction as CFString) == .success
            }
            let control = [page.disclosure, page.more].compactMap { $0 }.first { candidate in
                !pressed.contains { CFEqual($0, candidate) }
            }
            if let control {
                pressed.append(control)
                AXUIElementPerformAction(control, kAXPressAction as CFString)
                lastBoundary = nil
                stationary = 0
            } else {
                guard let edge = upwards ? page.links.first : page.links.last else { return false }
                stationary = edge.id == lastBoundary ? stationary + 1 : 0
                if stationary >= 2 {
                    guard upwards else { return false }
                    upwards = false
                    stationary = 0
                    lastBoundary = nil
                    continue
                }
                lastBoundary = edge.id
                AXUIElementPerformAction(edge.element, "AXScrollToVisible" as CFString)
            }
            try? await Task.sleep(nanoseconds: 75_000_000)
        }
        return false
    }
}
