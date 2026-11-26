import Foundation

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
    let search = LauncherSelection()
    var named = fixture.rows[0]
    named.preview = "Unrelated transcript"
    let titleMatch = Chat(app: "Codex", key: "unicode", title: "Café 字幕", project: "Demo",
                          status: "Idle", host: nil, time: 1)
    let projectMatch = Chat(app: "Codex", key: "project", title: "Design", project: "Café",
                            status: "Working", host: nil, time: 2)
    search.updateSource([projectMatch, named, titleMatch])
    search.beginSearch()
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
    selection.reset(inbox.rows)
    selection.step(1, in: inbox.rows)
    let selectedID = selection.id
    inbox.update(fixture.rows, now: 421)
    precondition(selectedID == inbox.rows[1].id)
    selection.step(-1, in: inbox.rows)
    precondition(selection.id == inbox.rows[0].id)
    precondition(workingTime(inbox.rows[0], at: Date(timeIntervalSince1970: 421)) == "Working · 2m+")
    var exact = fixture.rows[1]
    exact.workingSince = 60
    inbox.update([exact], now: 420)
    precondition(workingTime(inbox.rows[0], at: Date(timeIntervalSince1970: 420)) == "Working · 6m")
    let many: [Chat] = (0..<15).map { (index: Int) -> Chat in
        Chat(app: "Codex", key: String(index), title: "Chat", project: "/workspace/demo",
             status: index == 14 ? "Working" : "Idle", host: nil, time: Double(20-index))
    }
    inbox.update(many, now: 100)
    precondition(inbox.detailedIDs == Set(inbox.rows.prefix(10).map(\.id)))
    precondition(inbox.detailedIDs.contains(many[14].id) && !inbox.detailedIDs.contains(many[9].id))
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
