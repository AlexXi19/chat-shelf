import Foundation

let shortcutSuite = "ChatShelfShortcutTests-" + UUID().uuidString
let shortcutDefaults = UserDefaults(suiteName: shortcutSuite)!
precondition(RecentShortcut.enabled(in: shortcutDefaults).isEmpty && LauncherShortcut.saved(in: shortcutDefaults) == nil)
shortcutDefaults.set(true, forKey: RecentShortcut.second.preference)
precondition(RecentShortcut.enabled(in: shortcutDefaults) == [2])
shortcutDefaults.set(true, forKey: RecentShortcut.first.preference)
shortcutDefaults.set(false, forKey: RecentShortcut.second.preference)
precondition(RecentShortcut.enabled(in: shortcutDefaults) == [1])
shortcutDefaults.removePersistentDomain(forName: shortcutSuite)

let routeID = "A0B1-C2D3"
precondition(idInURL("127.0.0.1:43343/c/a0b1-c2d3", routeID))
precondition(idInURL("http://localhost:43343/c/A0B1-C2D3", routeID))
precondition(!idInURL("127.0.0.1:43343/c/a0b1-c2d30", routeID))

let searchOptions = [["Other", "Demo"], ["Review", "Test"], ["Review", "Demo"]]
precondition(gravityResultIndex(labels: searchOptions, title: "Review", project: "Demo", uniqueOnHost: false) == 2)
precondition(gravityResultIndex(labels: searchOptions, title: "Review", project: "Missing", uniqueOnHost: false) == nil)
precondition(gravityResultIndex(labels: [["Review details", "Demo"]], title: "Review", project: "Demo", uniqueOnHost: true) == nil)
precondition(gravityResultIndex(labels: [["Review"]], title: "Review", project: "Demo", uniqueOnHost: true) == 0)

let snapshot = """
{"rows":[
  {"app":"Claude Code","key":"child","title":"Example (fork)","project":"Workspace","status":"Needs input","time":200,"isFork":true},
  {"app":"Codex","key":"run","title":"Example","project":"Workspace","status":"Working","time":100},
  {"app":"Antigravity","key":"read","title":"Example","project":"Workspace","status":"Idle","time":150,"unread":true}
],"notice":""}
"""
let fixture = try JSONDecoder().decode(Snapshot.self, from: Data(snapshot.utf8))
MainActor.assumeIsolated {
    let inbox = Inbox()
    inbox.update(fixture.rows, now: 300)
    precondition(inbox.rows.map(\.key) == ["run", "child", "read"])
    precondition(inbox.rows[1].attention != nil && inbox.rows[1].displayTitle == "Example (fork)")
    let selection = LauncherSelection()
    let suite = "ChatShelfRankingTests-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let search = LauncherSelection(defaults: defaults)
    var named = fixture.rows[0]
    named.preview = "Unrelated transcript"
    let titleMatch = Chat(app: "Codex", key: "unicode", title: "Café 字幕", project: "Demo",
                          status: "Idle", host: nil, time: 1)
    let projectMatch = Chat(app: "Codex", key: "project", title: "Design", project: "Café",
                            status: "Working", host: nil, time: 2)
    search.updateSource([projectMatch, named, titleMatch])
    search.beginSearch()
    precondition(search.numberedIDs == [projectMatch.id, named.id, titleMatch.id])
    precondition(search.selectSlot(3) && search.id == titleMatch.id)
    precondition(!search.selectSlot(0) && !search.selectSlot(4))
    search.search("CAFE")
    precondition(search.results.map(\.key) == ["unicode", "project"])
    search.search("codex 字幕")
    precondition(search.id == titleMatch.id)
    search.search("no such chat")
    precondition(search.results.isEmpty && search.id == nil)
    search.search("cafe")
    search.step(1, in: search.results)
    search.updateSource([titleMatch, projectMatch])
    precondition(search.id == projectMatch.id)
    search.updateSource([titleMatch])
    precondition(search.id == titleMatch.id)
    search.endSearch()
    search.updateSource([named])
    search.beginSearch()
    precondition(search.query.isEmpty && search.results == [named])
    search.search("/new")
    precondition(search.newChatChoices == [.claude, .codex, .antigravity, .opencode] && search.id == NewChatApp.claude.id)
    precondition(search.slot(for: NewChatApp.antigravity.id) == 3)
    search.step(1, in: search.results)
    search.updateSource([])
    precondition(search.id == NewChatApp.codex.id)
    search.search("/new agy")
    precondition(search.id == NewChatApp.antigravity.id)
    search.search("/new unknown")
    precondition(search.id == nil && search.newChatChoices == [])
    search.step(1, in: search.results)
    search.search("/Users")
    precondition(search.newChatChoices == nil)
    search.endSearch()
    search.beginSearch()
    precondition(search.query.isEmpty && search.newChatChoices == nil)
    let local = Chat(app: "Claude Code", key: "first", title: "First", project: "/dev/C++ test", status: "Idle", host: nil, time: 1)
    var remote = local
    remote.projectHost = "dev-host"
    remote.projectPort = 2222
    search.updateSource([local, remote, local, titleMatch])
    search.search("/new claude @test")
    precondition(search.projectChoices?.count == 2)
    search.step(1, in: [])
    let chosen = search.id
    search.updateSource([local, remote])
    precondition(search.id == chosen)
    search.search("/new claude @dev-host")
    let ssh = search.projectChoices!.first!
    precondition(ssh.composerURL!.absoluteString.contains("ssh_folder=/dev/C%2B%2B%20test"))
    precondition(ssh.composerURL!.absoluteString.contains("ssh_host=dev-host") && ssh.composerURL!.absoluteString.contains("ssh_port=2222"))
    precondition(LaunchProject(local, app: .claude)!.composerURL!.absoluteString.contains("folder=/dev/C%2B%2B%20test"))
    var namedProject = titleMatch
    namedProject.projectKey = "project-1"
    namedProject.projectPath = "/repo"
    let link = LaunchProject(namedProject, app: .codex)!.composerURL!
    precondition(link.absoluteString.contains("path=/repo") && link.absoluteString.contains("projectId=project-1"))
    namedProject.projectKey = "__unfiled"
    precondition(LaunchProject(namedProject, app: .codex) == nil)
    var ag = Chat(app: "Antigravity", key: "chat", title: "Chat", project: "/dev/demo", status: "Idle", host: "ssh", time: 2)
    ag.projectKey = UUID().uuidString
    let agProject = LaunchProject(ag, app: .antigravity)!
    precondition(agProject.matchesGravityComposer(URL(string: "http://localhost/?project=" + ag.projectKey!)!))
    precondition(!agProject.matchesGravityComposer(URL(string: "http://localhost/c/chat?project=" + ag.projectKey!)!))
    search.updateSource([ag])
    search.pickProject(.antigravity)
    precondition(search.id == agProject.id && search.field.stringValue == "/new antigravity @")
    search.search("@")
    precondition(search.newChatChoices == [.antigravity, .codex, .claude, .opencode])
    for prefix in ["@a", "@AG", "/new @ag"] {
        search.search(prefix)
        precondition(search.newChatChoices == [.antigravity])
        search.pickProject(.antigravity)
        precondition(search.query == "@agy @" && search.id == agProject.id)
        search.search("@agy @de")
        search.completeProject(agProject)
        precondition(search.field.stringValue == "@agy @demo" && search.id == agProject.id)
    }
    search.search("@cl")
    precondition(search.newChatChoices == [.claude] && search.projectChoices == nil)
    search.search("/new @agy @dem")
    precondition(search.id == agProject.id)
    search.updateSource([local, remote])
    search.search("@claude @C++")
    search.step(1, in: [])
    let second = search.projectChoices!.first { $0.id == search.id }!
    search.completeProject(second)
    search.updateSource([remote, local])
    precondition(search.query == "@claude " + (second.host == nil ? "@local" : "@remote") + " @C++ test" && search.id == second.id)
    search.updateSource([ag])
    let catalog = [SavedProject(key: agProject.key, name: "demo", host: nil),
                   SavedProject(key: agProject.key, name: "demo", host: "ssh")]
    search.updateSource([ag], catalog: catalog)
    search.search("@agy @demo")
    precondition(search.projectChoices?.count == 2)
    let numberedProjects = search.projectChoices!
    precondition(search.selectSlot(2) && search.id == numberedProjects[1].id)
    search.search("@agy @local @demo")
    let localProject = search.projectChoices!.first!
    precondition(search.query == "@agy @local @demo" && search.projectChoices?.count == 1)
    precondition(localProject.host == nil && localProject.composerURL!.absoluteString.contains("project="))
    search.completeProject(localProject)
    precondition(search.projectCommand?.machine == .local)
    search.search("@agy @demo @ssh")
    precondition(search.projectChoices?.count == 1 && search.projectChoices?.first?.host == "ssh")
    precondition(search.projectChoices?.first?.composerURL == nil)
    search.updateSource([], catalog: [catalog[0]])
    precondition(search.projectChoices == [] && search.id == nil)
    search.search("@agy @demo")
    precondition(search.projectChoices?.first?.id == localProject.id)
    search.updateSource([ag])
    let remoteCode = SavedProject(key: "remote-id", name: "demo", host: "build-box", source: "Codex", path: "/srv/Dev + CI")
    search.updateSource([ag], catalog: [remoteCode])
    search.search("@codex @remote @demo")
    precondition(search.projectChoices?.first?.composerURL == NewChatApp.codex.composerURL)
    precondition(CodexRemoteComposer.matchesOption(["dev-host Connected"], name: "dev-host", path: nil))
    precondition(!CodexRemoteComposer.matchesOption(["dev-host-2"], name: "dev-host", path: nil))
    precondition(!CodexRemoteComposer.matchesOption(["demo", "/srv/other/demo"], name: "demo", path: "/srv/demo"))
    search.search("@codex @local @demo")
    precondition(search.projectChoices == [])
    let localDemo = Chat(app: "Codex", key: "local", title: "Chat", project: "/work/demo", status: "Idle", host: nil, time: 10)
    let remoteDemo = LaunchProject(remoteCode, app: .codex, recent: nil)
    search.updateSource([localDemo], catalog: [remoteCode])
    search.search("@codex @demo")
    precondition(search.projectChoices?.first?.host == nil && search.projectChoices?.count == 2)
    search.recordUse(.codex, project: remoteDemo, at: 20)
    let reopened = LauncherSelection(defaults: defaults)
    reopened.updateSource([localDemo], catalog: [remoteCode])
    reopened.search("@codex @demo")
    precondition(reopened.id == remoteDemo.id && reopened.projectChoices?.first?.id == remoteDemo.id)
    let newer = Chat(app: "Codex", key: "local", title: "Chat", project: "/work/demo", status: "Idle", host: nil, time: 30)
    reopened.beginSearch()
    reopened.updateSource([newer], catalog: [remoteCode])
    reopened.search("@codex @demo")
    precondition(reopened.projectChoices?.first?.host == nil)
    search.updateSource([ag])
    search.search("/new agy @unknown")
    precondition(search.projectChoices == [] && search.id == nil)
    search.beginSearch()
    precondition(search.projectChoices == nil && search.id == ag.id)
    selection.reset(inbox.rows)
    selection.step(1, in: inbox.rows)
    let selectedID = selection.id
    inbox.update(fixture.rows, now: 421)
    precondition(selectedID == inbox.rows[1].id)
    selection.step(-1, in: inbox.rows)
    precondition(selection.id == inbox.rows[0].id)
    precondition(workingTime(inbox.rows[0], at: Date(timeIntervalSince1970: 421)) == "Working · 2m+")
    var asking = fixture.rows[1]
    asking.requestText = "Which branch?"
    precondition(asking.isWorking && asking.hasCodexQuestion && asking.attention != nil)
    precondition(asking.threadDetail == "Which branch?")
    asking.requestText = nil
    precondition(asking.attention == nil && asking.isWorking)
    var exact = fixture.rows[1]
    exact.workingSince = 60
    inbox.update([exact], now: 420)
    precondition(workingTime(inbox.rows[0], at: Date(timeIntervalSince1970: 420)) == "Working · 6m")
    let many: [Chat] = (0..<15).map { (index: Int) -> Chat in
        Chat(app: "Codex", key: String(index), title: "Chat", project: "/workspace/demo",
             status: index == 14 ? "Working" : "Idle", host: nil, time: Double(20-index))
    }
    inbox.update(many, now: 100)
    precondition(inbox.recentTargets.map(\.key) == ["14", "0"])
    precondition(inbox.shortcutSlot(for: many[0]) == nil)
    inbox.registeredRecentSlots = [1]
    precondition(inbox.shortcutSlot(for: many[14]) == 1 && inbox.shortcutSlot(for: many[2]) == nil)
    precondition(inbox.shortcutSlot(for: many[1]) == nil && inbox.shortcutSlot(for: many[0]) == nil)
    inbox.registeredRecentSlots.insert(2)
    precondition(inbox.shortcutSlot(for: many[0]) == 2)
    precondition(inbox.detailedIDs == Set(inbox.rows.prefix(10).map(\.id)))
    precondition(inbox.detailedIDs.contains(many[14].id) && !inbox.detailedIDs.contains(many[9].id))
    inbox.update(Array(many.dropLast()))
    precondition(inbox.recentTargets.map(\.key) == ["0", "1"])
    precondition(inbox.shortcutSlot(for: many[0]) == 1 && inbox.shortcutSlot(for: many[1]) == 2)
    precondition(many[0].threadDetail == "Codex · demo")
    var withPreview = many[0]
    withPreview.preview = "Latest reply"
    precondition(withPreview.threadDetail == "Latest reply")
    precondition(ChatGroup.groups(fixture.rows, mode: .project).count == 3)
}
print("Passed Swift list and status checks")

let area = CGRect(x: 1512, y: 32, width: 2752, height: 1152)
let actual = CGRect(x: 1770, y: 48, width: 1100, height: 1000)
let saved = SavedFrame(display: "test", area: area, frame: actual)
precondition(saved.restored(in: area) == actual)
let half = CGRect(x: -1376, y: 0, width: 1376, height: 576)
precondition(saved.restored(in: half) == CGRect(x: -1247, y: 8, width: 550, height: 500))
let plan = SavedWorkspace(shelf: saved, windows: [.init(bundle: "example", pid: 123, number: 45, location: saved)])
let decoded = try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(plan))
precondition(decoded.windows[0].location == saved && decoded.shelf == saved)

let usable = CGRect(x: -1512, y: 45, width: 1512, height: 900)
let manual = CGRect(x: -1200, y: 120, width: 250, height: 480)
precondition(ShelfPlacement.frame(manual, in: usable, fit: true, dock: true) ==
             CGRect(x: -1512, y: 45, width: 250, height: 900))
precondition(ShelfPlacement.frame(manual, in: usable, fit: false, dock: false) == manual)
precondition(ShelfPlacement.isAtLeftEdge(CGPoint(x:-1511,y:80),display:usable,usable:usable))
precondition(!ShelfPlacement.isAtLeftEdge(CGPoint(x:-1501,y:80),display:usable,usable:usable))

let displaySuite = "local.chatshelf.display-tests." + UUID().uuidString
let displayDefaults = UserDefaults(suiteName: displaySuite)!
let profiles = ShelfDisplaySettings(defaults: displayDefaults)
let laptop = ShelfDisplaySettings.builtIn
let monitor = "external-display-uuid"
precondition(profiles.autoHide(on: laptop) && !profiles.autoHide(on: monitor))
displayDefaults.set(true, forKey: "shelfAutoHideLeft")
precondition(profiles.autoHide(on: monitor))
profiles.setAutoHide(false, on: monitor)
profiles.prefer(monitor)
precondition(profiles.destination(connected: [laptop], current: monitor) == laptop)
precondition(profiles.destination(connected: [laptop, monitor], current: laptop) == monitor)
let restoredProfiles = ShelfDisplaySettings(defaults: displayDefaults)
precondition(restoredProfiles.autoHide(on: laptop) && !restoredProfiles.autoHide(on: monitor))
profiles.setAutoHide(false, on: laptop)
precondition(!profiles.autoHide(on: laptop) && !profiles.autoHide(on: monitor))
precondition(profiles.destination(connected: [], current: monitor) == nil)
displayDefaults.removePersistentDomain(forName: displaySuite)
print("Passed display preference and disconnect/reconnect checks")

let usageDate = Date(timeIntervalSince1970: 10_000)
let weeklyQuota = QuotaWindow(name: "Weekly", used: 21, reset: nil)
let expiredQuota = QuotaWindow(name: "5 hours", used: 99, reset: 9_999)
let quotaReading = PlanReading(observed: 5_000, windows: [expiredQuota, weeklyQuota])
precondition(quotaReading.summaryWindow(for: .codex, at: usageDate) == weeklyQuota && quotaReading.ageLabel(at: usageDate) == "1h")
precondition(PlanReading(observed: 9_999, windows: [expiredQuota]).summaryWindow(for: .codex, at: usageDate) == nil)

precondition(weeklyQuota.remaining == 79)
precondition(weeklyQuota.resetCountdown(at: usageDate) == nil)
precondition(expiredQuota.resetCountdown(at: usageDate) == nil)
for (seconds, label) in [(12, "<1m"), (900, "15m"), (3600, "1h"), (9060, "2h 31m"), (183600, "2d 3h")] {
    let quota = QuotaWindow(name: "Test", used: 0, reset: usageDate.timeIntervalSince1970 + Double(seconds))
    precondition(quota.remaining == 100 && quota.resetCountdown(at: usageDate) == label)
}
precondition(QuotaWindow(name: "Full", used: 100, reset: nil).remaining == 0)

let weeklyGravity = QuotaWindow(name: "Group A · Weekly", used: 31, reset: 20_000, period: "weekly")
let otherWeekly = QuotaWindow(name: "Group B · Weekly", used: 9, reset: nil, period: "7d")
let sessionGravity = QuotaWindow(name: "Group A · 5 hours", used: 85, reset: nil, period: "5h")
let gravityReading = PlanReading(observed: 9990, windows: [sessionGravity, otherWeekly, weeklyGravity])
precondition(gravityReading.summaryWindow(for: .antigravity, at: usageDate) == weeklyGravity)
precondition(PlanReading(observed: 9990, windows: [sessionGravity]).summaryWindow(for: .antigravity, at: usageDate) == nil)

precondition(NewChatApp.choices(for: "@oc") == [.opencode])
precondition(NewChatApp.choices(for: "@open") == [.opencode])
let ocDirectory = "/tmp/Design + Research"
let ocURL = OpenCode.draftURL(directory: ocDirectory)!
precondition(ocURL.host == "new-session" && ocURL.absoluteString.contains("%2B"))
precondition(URLComponents(url: ocURL, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == ocDirectory)
precondition(OpenCode.terminalCommand(directory: ocDirectory, session: "ses_demo", host: "-bad", localCLI: nil) == nil)
precondition(OpenCode.terminalCommand(directory: ocDirectory, session: "ses_demo", host: nil, localCLI: "/bin/opencode")!.hasSuffix("'--session' 'ses_demo'"))

MainActor.assumeIsolated {
    let suite = "ChatShelfActivityTests-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let log = ShelfActivity(defaults: defaults)
    log.record(.openLauncher)
    precondition(!log.enabled && log.counts.isEmpty)
    log.setEnabled(true)
    let old = Calendar.current.date(byAdding: .day, value: -8, to: Date())!
    log.record(.selectChat, app: .claude, source: .shelf, now: old)
    log.record(.selectChat, app: .codex, source: .launcherNumber(2))
    log.record(.selectChat, app: .codex, source: .launcherNumber(2))
    log.record(.selectChat, app: .codex, source: .recentShortcut(2))
    log.record(.requestNewChat, app: .opencode)
    log.record(.openLauncher)
    precondition(log.counts.count == 4 && log.counts.first?.count == 2)
    let reopened = ShelfActivity(defaults: defaults)
    precondition(reopened.enabled && reopened.counts == log.counts)
    reopened.setEnabled(false)
    reopened.record(.openLauncher)
    precondition(reopened.counts == log.counts)
    reopened.clear()
    precondition(ShelfActivity(defaults: defaults).counts.isEmpty)
}
print("Passed opt-in, aggregation, retention and deletion checks")
