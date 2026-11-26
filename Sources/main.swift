import AppKit
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = MainActor.assumeIsolated { ShelfDelegate() }
app.delegate = delegate
app.run()
