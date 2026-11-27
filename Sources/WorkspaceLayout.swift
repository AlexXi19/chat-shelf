import AppKit
import ApplicationServices

enum ShelfPlacement {
    static func frame(_ current: CGRect, in usable: CGRect, fit: Bool, dock: Bool) -> CGRect {
        var r = current
        if fit {
            r.origin.y = usable.minY
            r.size.height = usable.height
        }
        if dock { r.origin.x = usable.minX }
        return r
    }

    static func isAtLeftEdge(_ mouse: CGPoint, display: CGRect, usable: CGRect) -> Bool {
        display.contains(mouse) && mouse.x < display.minX + 4 &&
            mouse.y >= usable.minY && mouse.y < usable.maxY
    }
}

// Screen-relative, top-left coordinates avoid dependence on the primary display's origin.
struct SavedFrame: Codable, Equatable {
    let display: String
    let areaSize: CGSize
    let rect: CGRect

    init(display: String, area: CGRect, frame: CGRect) {
        self.display = display
        areaSize = area.size
        rect = frame.offsetBy(dx: -area.minX, dy: -area.minY)
    }

    func restored(in area: CGRect) -> CGRect {
        let x = area.width / areaSize.width, y = area.height / areaSize.height
        return CGRect(x: area.minX + (rect.minX*x).rounded(), y: area.minY + (rect.minY*y).rounded(),
                      width: (rect.width*x).rounded(), height: (rect.height*y).rounded())
    }
}

struct SavedWorkspace: Codable {
    struct Window: Codable {
        let bundle: String
        let pid: pid_t
        let number: CGWindowID
        let location: SavedFrame
    }
    let shelf: SavedFrame
    let windows: [Window]
}

private struct LayoutFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

extension NSScreen {
    var layoutID: String {
        guard let n = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(n.uint32Value)?.takeRetainedValue() else { return "" }
        return CFUUIDCreateString(nil, uuid) as String
    }

    var shelfDisplayID: String {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return localizedName }
        if CGDisplayIsBuiltin(number.uint32Value) != 0 { return ShelfDisplaySettings.builtIn }
        let uuid = layoutID
        return uuid.isEmpty ? "display-\(number)" : uuid
    }

    var desktopRect: CGRect {
        let r = visibleFrame
        return CGRect(x: r.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - r.maxY,
                      width: r.width, height: r.height)
    }
}

struct ShelfDisplayChoice: Identifiable, Equatable {
    let id, name: String
    let autoHide: Bool
}

struct ShelfDisplaySettings {
    static let builtIn = "built-in"
    let defaults: UserDefaults
    private let modesKey = "shelfAutoHideByDisplay"
    private let preferredKey = "shelfPreferredDisplay"

    func autoHide(on id: String) -> Bool {
        if let saved = defaults.dictionary(forKey: modesKey)?[id] as? Bool { return saved }
        return id == Self.builtIn || defaults.bool(forKey: "shelfAutoHideLeft")
    }

    func setAutoHide(_ value: Bool, on id: String) {
        var modes = defaults.dictionary(forKey: modesKey) ?? [:]
        modes[id] = value
        defaults.set(modes, forKey: modesKey)
    }

    var preferred: String? { defaults.string(forKey: preferredKey) }
    func prefer(_ id: String) { defaults.set(id, forKey: preferredKey) }

    func destination(connected: [String], current: String?) -> String? {
        if let preferred, connected.contains(preferred) { return preferred }
        if let current, connected.contains(current) { return current }
        return connected.first
    }
}

@MainActor final class WorkspaceLayout {
    private let savedKey = "savedWorkspaceFrames.v1"
    private let clients: [String]
    init(clients: [String] = ["com.openai.codex", "com.anthropic.claudefordesktop", "com.google.antigravity", "ai.opencode.desktop",
                              "com.electron.lark", "app.zen-browser.zen"]) {
        self.clients = clients
    }
    private(set) var busy = false
    var hasSaved: Bool { UserDefaults.standard.data(forKey: savedKey) != nil }

    private struct LiveWindow {
        let number: CGWindowID
        let rect: CGRect
    }

    private func visibleWindows(_ app: NSRunningApplication) -> [LiveWindow] {
        let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String:Any]] ?? []
        return entries.compactMap { entry in
            guard entry[kCGWindowOwnerPID as String] as? Int32 == app.processIdentifier,
                  entry[kCGWindowLayer as String] as? Int == 0,
                  let number = entry[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.width >= 300, rect.height >= 200 else { return nil }
            return LiveWindow(number:number, rect:rect)
        }
    }

    func save(panel: NSPanel) throws {
        guard !busy, let screen = panel.screen else { throw LayoutFailure("Wait for the layout to finish loading.") }
        let top = NSScreen.screens.first!.frame.maxY
        let r = panel.frame
        let shelf = SavedFrame(display: screen.layoutID, area: screen.desktopRect,
                               frame: CGRect(x:r.minX, y:top-r.maxY, width:r.width, height:r.height))
        var windows: [SavedWorkspace.Window] = []
        for bundle in clients {
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier:bundle).first,
                  let w = visibleWindows(app).first,
                  let display = NSScreen.screens.max(by: {
                      let a = $0.desktopRect.intersection(w.rect), b = $1.desktopRect.intersection(w.rect)
                      return a.width*a.height < b.width*b.height
                  }), display.desktopRect.intersects(w.rect) else { continue }
            windows.append(.init(bundle:bundle, pid:app.processIdentifier, number:w.number,
                                 location:SavedFrame(display:display.layoutID, area:display.desktopRect, frame:w.rect)))
        }
        let data = try JSONEncoder().encode(SavedWorkspace(shelf:shelf, windows:windows))
        UserDefaults.standard.set(data, forKey:savedKey)
    }

    private func same(_ a: CGRect?, _ b: CGRect) -> Bool {
        guard let a else { return false }
        return abs(a.minX-b.minX) <= 2 && abs(a.minY-b.minY) <= 2 &&
               abs(a.width-b.width) <= 2 && abs(a.height-b.height) <= 2
    }

    private func bounds(_ w: AXUIElement) -> CGRect? {
        guard let p = attribute(w,"AXPosition"), let s = attribute(w,"AXSize"),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue,.cgPoint,&origin), AXValueGetValue(s as! AXValue,.cgSize,&size) else { return nil }
        return CGRect(origin:origin,size:size)
    }

    private func place(_ app: NSRunningApplication, window: LiveWindow, at target: CGRect, screen: NSScreen) async throws {
        if same(window.rect,target) { return }
        func arrived() -> Bool { same(visibleWindows(app).first(where:{ $0.number == window.number })?.rect,target) }
        let name = app.localizedName ?? "the app"
        if AXIsProcessTrusted() {
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.6)
            let windows = attribute(root,"AXWindows") as? [AXUIElement] ?? []
            guard let w = windows.first(where: { same(bounds($0),window.rect) && string($0,"AXSubrole") == "AXStandardWindow" }),
                  attribute(w,"AXFullScreen") as? Bool != true else {
                throw LayoutFailure("Show the saved regular window in " + name + ".")
            }
            var origin = target.origin, size = target.size
            let pos = AXValueCreate(.cgPoint,&origin)!, dim = AXValueCreate(.cgSize,&size)!
            for _ in 0..<3 {
                _ = AXUIElementSetAttributeValue(w,kAXSizeAttribute as CFString,dim)
                _ = AXUIElementSetAttributeValue(w,kAXPositionAttribute as CFString,pos)
                try await Task.sleep(nanoseconds:100_000_000)
                if arrived() { return }
            }
        } else {
            guard let raycast = NSWorkspace.shared.urlForApplication(withBundleIdentifier:"com.raycast.macos") else {
                throw LayoutFailure("Enable Chat Shelf in Accessibility to load this layout.")
            }
            let area = screen.desktopRect
            guard area.contains(CGPoint(x:window.rect.midX,y:window.rect.midY)) else {
                throw LayoutFailure("Move " + name + " onto its saved display, or enable Chat Shelf in Accessibility.")
            }
            app.activate(options:[])
            for _ in 0..<15 where !app.isActive { try await Task.sleep(nanoseconds:50_000_000) }
            guard app.isActive, visibleWindows(app).first?.number == window.number else {
                throw LayoutFailure("Bring the saved window to the front in " + name + ".")
            }
            var url = URLComponents()
            url.scheme = "raycast"; url.host = "customWindowManagementCommand"
            url.queryItems = [("absoluteWidth",target.width),("absoluteHeight",target.height),
                              ("absoluteXOffset",target.minX-area.minX),("absoluteYOffset",target.minY-area.minY)]
                .map { URLQueryItem(name:$0.0,value:String(Double($0.1))) }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            _ = try await NSWorkspace.shared.open([url.url!],withApplicationAt:raycast,configuration:config)
            for _ in 0..<20 {
                try await Task.sleep(nanoseconds:100_000_000)
                if arrived() { return }
            }
        }
        throw LayoutFailure(name + " could not restore its saved frame. Check window size limits and Accessibility access.")
    }

    func load(panel: NSPanel) async throws -> Int {
        guard !busy else { throw LayoutFailure("Layout is already loading.") }
        guard let data = UserDefaults.standard.data(forKey:savedKey) else { throw LayoutFailure("Save a layout first.") }
        let plan = try JSONDecoder().decode(SavedWorkspace.self,from:data)
        let displays = NSScreen.screens
        func screen(_ id: String) throws -> NSScreen {
            guard let screen = displays.first(where:{ $0.layoutID == id }) else {
                throw LayoutFailure("Reconnect the display used for this layout.")
            }
            return screen
        }
        let shelfScreen = try screen(plan.shelf.display)
        var moves: [(NSRunningApplication,LiveWindow,CGRect,NSScreen)] = []
        var skipped = 0
        for entry in plan.windows {
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier:entry.bundle).first else {
                skipped += 1; continue
            }
            let visible = visibleWindows(app)
            let window = app.processIdentifier == entry.pid ? visible.first(where:{ $0.number == entry.number })
                : (visible.count == 1 ? visible.first : nil)
            guard let window else { skipped += 1; continue }
            let display = try screen(entry.location.display)
            moves.append((app,window,entry.location.restored(in:display.desktopRect),display))
        }
        busy = true
        let front = NSWorkspace.shared.frontmostApplication
        defer {
            busy = false
            if let front, !front.isHidden && !front.isActive { front.activate(options:[]) }
        }
        var attempted: [(NSRunningApplication, LiveWindow)] = []
        do {
            for (app,w,r,display) in moves where !same(w.rect,r) {
                attempted.append((app,w))
                try await place(app,window:w,at:r,screen:display)
            }
        } catch {
            var rollbackFailed = false
            for (app,original) in attempted.reversed() {
                guard let current = visibleWindows(app).first(where: { $0.number == original.number }),
                      let originalScreen = displays.first(where: { $0.desktopRect.contains(CGPoint(x:original.rect.midX,y:original.rect.midY)) })
                else { rollbackFailed = true; continue }
                do { try await place(app,window:current,at:original.rect,screen:originalScreen) }
                catch { rollbackFailed = true }
            }
            if rollbackFailed { throw LayoutFailure(error.localizedDescription + " Some prior positions could not be recovered.") }
            throw error
        }
        let r = plan.shelf.restored(in:shelfScreen.desktopRect)
        panel.setFrame(CGRect(x:r.minX,y:displays[0].frame.maxY-r.maxY,width:r.width,height:r.height),display:true)
        return skipped
    }
}
