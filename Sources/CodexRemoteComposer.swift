import AppKit
import ApplicationServices
import Carbon.HIToolbox

// Codex uses its new-chat Location menu to switch execution hosts. Choosing an
// existing project here also works when the local and SSH folders share a name.
@MainActor
struct CodexRemoteComposer {
    let app: NSRunningApplication
    let project: LaunchProject
    let hasDuplicateNameOnHost: Bool

    private func labels(_ element: AXUIElement) -> [String] {
        ["AXTitle", "AXDescription", "AXValue", "AXPlaceholderValue", "AXHelp"].compactMap {
            let label = string(element, $0)
            return label.isEmpty ? nil : label
        }
    }

    private func focusedWindow() -> AXUIElement? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard let window = attribute(root, "AXFocusedWindow"), CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return (window as! AXUIElement)
    }

    private func wait(for lookup: () -> AXUIElement?) async -> AXUIElement? {
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            guard !Task.isCancelled, app.isActive else { return nil }
            if let result = lookup() { return result }
            try? await Task.sleep(for: .milliseconds(90))
        } while ContinuousClock.now < deadline
        return nil
    }

    private func control(in window: AXUIElement, matching: (String) -> Bool) -> AXUIElement? {
        find(window) { node, role in
            ["AXButton", "AXMenuButton", "AXPopUpButton", "AXComboBox"].contains(role)
                && labels(node).contains(where: matching)
        }
    }

    private func press(_ element: AXUIElement?) -> Bool {
        guard !Task.isCancelled, app.isActive, let element, attribute(element, "AXEnabled") as? Bool != false else { return false }
        return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    // Search only the open popover. Same-named sidebar items can be visible
    // throughout this operation and must never receive the press.
    private func option(in window: AXUIElement, search: AXUIElement?, name: String, path: String? = nil) -> AXUIElement? {
        let roles = ["AXMenuItem", "AXMenuButton", "AXButton", "AXRadioButton", "AXCheckBox", "AXCell", "AXRow", "AXListBoxOption"]
        func match(in scope: AXUIElement) -> AXUIElement? {
            find(scope) { node, role in
                guard roles.contains(role) else { return false }
                let parts = labels(node) + children(node).filter { string($0, "AXRole") == "AXStaticText" }.flatMap(labels)
                return Self.matchesOption(parts, name: name, path: path)
            }
        }
        if let search {
            var node = search
            for _ in 0..<8 {
                guard let parent = attribute(node, "AXParent"), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
                node = parent as! AXUIElement
                if ["AXWebArea", "AXWindow", "AXApplication", "AXSplitGroup"].contains(string(node, "AXRole")) { break }
                if let item = match(in: node) { return item }
                if ["AXMenu", "AXDialog", "AXPopover"].contains(string(node, "AXRole")) { break }
            }
        }
        var result: AXUIElement?
        _ = find(window) { node, role in
            guard ["AXMenu", "AXListBox", "AXPopover", "AXDialog"].contains(role) else { return false }
            result = match(in: node)
            return result != nil
        }
        return result
    }

    static func matchesOption(_ labels: [String], name: String, path: String?) -> Bool {
        let lines = labels.flatMap { $0.components(separatedBy: .newlines) }.map { $0.trimmingCharacters(in: .whitespaces) }
        if let path { return lines.contains(path) || lines.contains(name + " " + path) }
        return lines.contains(name) || ["Connected", "Offline", "Online", "Connecting"].contains { lines.contains(name + " " + $0) }
    }

    private func searchField(in window: AXUIElement, matching: (String) -> Bool) -> AXUIElement? {
        find(window) { node, role in
            ["AXTextField", "AXComboBox", "AXSearchField"].contains(role) && labels(node).contains(where: matching)
        }
    }

    private func openSSHSubmenu(_ submenu: AXUIElement) -> Bool {
        guard app.isActive, !Task.isCancelled else { return false }
        if AXUIElementPerformAction(submenu, kAXShowMenuAction as CFString) == .success { return true }
        // Pressing the SSH row can select its default host. Right Arrow opens its
        // flyout. Send it only while that particular menu item has keyboard focus.
        guard focusEditor(submenu, app: app),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_RightArrow), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_RightArrow), keyDown: false)
        else { return false }
        down.postToPid(app.processIdentifier)
        up.postToPid(app.processIdentifier)
        return true
    }

    func select() async -> String? {
        guard let host = project.host else { return nil }
        let hostHelp = "In the Codex composer, choose Work in → SSH → " + host + "."
        let projectHelp = "In the Codex composer, choose " + project.path + " on " + host + "."
        guard AXIsProcessTrusted() else { return hostHelp + " Enable Accessibility for automatic selection." }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetMessagingTimeout(root, 0.5)
        // LaunchServices may return before the new window receives activation.
        for _ in 0..<15 where !app.isActive && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard let window = await wait(for: focusedWindow) else { return hostHelp }
        let location = await wait { control(in: window) { ["Location", "Select where to run the chat", "Work in"].contains($0) } }
        guard press(location) else { return hostHelp }
        let field = await wait { searchField(in: window) { ["Work in", "Search locations"].contains($0) } }
        guard let field, !Task.isCancelled, app.isActive else { return hostHelp }
        let ssh = option(in: window, search: field, name: "SSH")
        let openedFlyout = ssh.map(openSSHSubmenu) == true
        var hostOption = openedFlyout ? await wait { option(in: window, search: field, name: host) } : nil
        if hostOption == nil, !Task.isCancelled, app.isActive {
            // Searching the top-level Work in field also exposes individual hosts.
            AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, host as CFString)
            hostOption = await wait { option(in: window, search: field, name: host) }
        }
        guard press(hostOption) else { return hostHelp }
        // Wait for the location menu to close before reading the project chip.
        guard await wait(for: { self.searchField(in: window) { ["Work in", "Search locations"].contains($0) } == nil ? window : nil }) != nil
        else { return hostHelp }
        func projectButton() -> AXUIElement? {
            control(in: window) { $0 == "Choose project" || $0 == "Select your project" || $0.hasPrefix("Change project: ") }
        }
        let current = "Change project: " + project.name
        guard let button = await wait(for: projectButton) else { return projectHelp }
        if hasDuplicateNameOnHost || !labels(button).contains(current) {
            guard press(button) else { return projectHelp }
            let choice = await wait {
                let search = searchField(in: window) { $0.localizedCaseInsensitiveContains("project") }
                if let exactPath = option(in: window, search: search, name: project.name, path: project.path) { return exactPath }
                return hasDuplicateNameOnHost ? nil : option(in: window, search: search, name: project.name)
            }
            guard press(choice) else { return projectHelp }
        }
        guard await wait(for: { control(in: window) { $0 == current } }) != nil else { return projectHelp }
        if !Task.isCancelled, app.isActive, let box = composer(window) { _ = focusEditor(box, app: app) }
        return nil
    }
}
