import AppKit
import ApplicationServices

enum OpenCode {
    static let bundle = "ai.opencode.desktop"

    static func draftURL(directory: String) -> URL? {
        guard directory.hasPrefix("/"), directory.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        var url = URLComponents()
        url.scheme = "opencode"
        url.host = "new-session"
        url.queryItems = [URLQueryItem(name: "directory", value: directory)]
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return url.url
    }

    static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func terminalCommand(directory: String, session: String?, host: String?, localCLI: String?) -> String? {
        guard directory.hasPrefix("/"), !directory.utf8.contains(0) else { return nil }
        if let session, session.range(of: #"^ses_[A-Za-z0-9_-]+$"#, options: .regularExpression) == nil { return nil }
        let arguments = ([directory] + (session.map { ["--session", $0] } ?? [])).map(quoted).joined(separator: " ")
        guard let host else { return localCLI.map { "exec " + quoted($0) + " " + arguments } }
        guard host.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil else { return nil }
        // The desktop SSH connector installs a versioned CLI outside the login shell's PATH.
        let remote = """
        cli=''
        for file in "$HOME"/.opencode/desktop-ssh/*/opencode; do
          if [ -x "$file" ] && { [ -z "$cli" ] || [ "$file" -nt "$cli" ]; }; then cli="$file"; fi
        done
        if [ -z "$cli" ]; then cli=$(command -v opencode) || cli="$HOME/.opencode/bin/opencode"; fi
        exec "$cli" \(arguments)
        """
        return "exec /usr/bin/ssh -t -o ClearAllForwardings=yes -o ForwardAgent=no -- " + quoted(host) + " " + quoted(remote)
    }

    @MainActor static func openTerminal(directory: String, session: String?, host: String?) async throws {
        let desktopCLI = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)?
            .appendingPathComponent("Contents/Resources/opencode-cli").path
        let paths = [desktopCLI, NSHomeDirectory() + "/.opencode/bin/opencode", "/opt/homebrew/bin/opencode", "/usr/local/bin/opencode"]
        let cli = paths.compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let command = terminalCommand(directory: directory, session: session, host: host, localCLI: cli),
              let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            throw NSError(domain: "ChatShelf", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not locate OpenCode or its workspace."])
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("OpenCode-" + UUID().uuidString + ".command")
        let script = "#!/bin/sh\n/bin/rm -f \"$0\"\n" + command + "\n"
        try Data(script.utf8).write(to: file, options: .withoutOverwriting)
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            _ = try await NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: .init())
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    private static func sessionLink(_ window: AXUIElement, id: String) -> AXUIElement? {
        find(window, limit: 450) { element, role in
            guard role == "AXLink" else { return false }
            return ["AXURL", "AXValue"].contains { key in
                guard let url = URL(string: string(element, key)), url.scheme == "oc", url.host == "renderer" else { return false }
                let parts = url.pathComponents
                return parts.count == 5 && parts[1] == "server" && parts[3] == "session" && parts[4] == id
            }
        }
    }

    private static func pressKey(_ code: CGKeyCode, in app: NSRunningApplication) {
        for down in [true, false] {
            CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)?.postToPid(app.processIdentifier)
        }
    }

    @MainActor static func focusVisibleChat(_ chat: Chat, uniqueTitle: Bool) async -> Bool {
        guard AXIsProcessTrusted(), let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { return false }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.5)
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let windows = attribute(root, "AXWindows") as? [AXUIElement] ?? []
        func activate(_ window: AXUIElement) {
            app.unhide()
            NSApp.yieldActivation(to: app)
            app.activate(options: [])
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
        func focusPrompt(_ window: AXUIElement) async {
            for _ in 0..<5 {
                try? await Task.sleep(nanoseconds: 70_000_000)
                guard !Task.isCancelled, app.isActive else { return }
                if let editor = composer(window), focusEditor(editor, app: app) { return }
            }
        }
        for window in windows {
            if let link = sessionLink(window, id: chat.key) {
                activate(window)
                if AXUIElementPerformAction(link, kAXPressAction as CFString) == .success {
                    await focusPrompt(window)
                    return true
                }
            }
        }
        // OpenCode 2 exposes closed tabs through its native session picker. Only
        // confirm a matched result in that picker and verify its session ID afterwards.
        guard uniqueTitle, let window = windows.first, let search = find(window, limit: 220, { e, role in
            role == "AXButton" && [string(e,"AXTitle"), string(e,"AXDescription")].contains("Search sessions")
        }) else { return false }
        activate(window)
        guard AXUIElementPerformAction(search, kAXPressAction as CFString) == .success else { return false }
        var picker: AXUIElement?
        for _ in 0..<6 {
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard !Task.isCancelled, app.isActive else { return false }
            picker = find(window, limit: 1500) { e, role in
                role == "AXComboBox" && [string(e,"AXTitle"), string(e,"AXDescription")].contains("Search sessions")
            }
            if picker != nil { break }
        }
        guard let picker else { return false }
        guard AXUIElementSetAttributeValue(picker, kAXValueAttribute as CFString, chat.title as CFString) == .success else {
            if app.isActive { pressKey(53, in: app) }
            return false
        }
        for _ in 0..<6 {
            try? await Task.sleep(nanoseconds: 90_000_000)
            guard !Task.isCancelled, app.isActive, string(picker, "AXValue") == chat.title else { return false }
            guard let list = find(window, limit: 1500, { e, role in
                ["AXList","AXListBox"].contains(role) && [string(e,"AXTitle"), string(e,"AXDescription")].contains("Search sessions")
            }) else { continue }
            let selected = find(list) { e, _ in
                guard attribute(e,"AXSelected") as? Bool == true else { return false }
                return ["AXValue","AXTitle","AXDescription"].contains { string(e,$0).contains(chat.title) }
            }
            if selected != nil {
                pressKey(36, in: app)
                for _ in 0..<8 {
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    guard !Task.isCancelled, app.isActive else { return false }
                    if sessionLink(window, id: chat.key) != nil { await focusPrompt(window); return true }
                }
                break
            }
        }
        if app.isActive, string(picker, "AXValue") == chat.title { pressKey(53, in: app) }
        return false
    }
}
