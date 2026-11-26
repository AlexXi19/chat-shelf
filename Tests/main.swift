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
    precondition(ChatGroup.groups(fixture.rows, mode: .project).count == 3)
}
print("Passed Swift list and status checks")
