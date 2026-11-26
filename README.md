# Chat Shelf

Chat Shelf is a small, floating macOS sidebar for conversations in Codex, Claude Code in Claude Desktop, and Antigravity. It puts working chats first and shows the latest activity, unread marks, and requests for input when the source app exposes them. Select a row to open the conversation and focus its composer. The pointer stays where you left it.

## Build and run

You need macOS 14 or later, Xcode Command Line Tools with Swift 5.9 or newer and `/usr/bin/python3`, and Go 1.23.2 or newer. Build on the Mac where you plan to run the app. Go downloads the pinned LevelDB dependencies on the first build.

From the repository root, run:

```sh
./scripts/test.sh
./scripts/build.sh
open "build/Chat Shelf.app"
```

For regular use, quit Chat Shelf, move the built app into Applications, and launch it from there. The build uses a local ad-hoc signature. To focus the composer, choose **Accessibility Settings…** from the Chat Shelf menu bar item and enable the installed app. A checkmark beside that menu item means macOS recognizes the running copy. Moving or rebuilding an ad-hoc signed app can require granting access again. If you have a code-signing identity, set `CODE_SIGN_IDENTITY` when building to sign successive versions with the same identity.

## Navigation

- **Recents** brings chats from all three apps into one list. Use the three-line **Group chats** button at the top right to switch to **By app** or **By project**. Project groups stay separate across apps and hosts. **Tasks per Group** sets the initial number of chats in each expanded group and the working section (default 10). **Load more** adds up to ten at a time.
- **Save Layout** in the view menu records the shelf and the front visible main window of each running harness, Feishu, and Zen across your connected displays. Choose **Load Layout** from the same menu to restore it. Save again to replace the snapshot. Load becomes available after the first save. Layouts are stored locally, and loading is always manual. Loading uses Accessibility or the installed Raycast window manager for same-display moves.
- **Fit Screen Height** follows the usable height of the shelf’s display. Turn it off to set a custom height. **Auto-hide at Left Edge** docks the shelf to that display’s left edge. Move the pointer there to reveal it and move away to hide it. Both switches are available from the view menu and the menu bar.
- **Control–Option–Space** is the default launcher shortcut. Choose **Set Launcher Shortcut…** from the view menu or the menu bar item to record a different global shortcut. Type to search titles, apps, or projects. Use ↑ or ↓ to select a matching chat, Return to open it, and Escape to dismiss. If the shortcut is taken, Chat Shelf tries Control–Option–Command–Space. The menu bar item also opens the launcher.
- A working timer uses the source's start time when available. A trailing **+** means Chat Shelf first observed the chat working that long ago. Other rows show the time of the last recorded activity. Hover over a row for more detail.

## Data and compatibility

The default feed stays on your Mac. Chat Shelf polls local files and passes conversation metadata and excerpts to the sidebar in memory. It stores display preferences and the last focused chat in macOS user defaults. It has no analytics or account setup.

| Source | Where status comes from | Opening a chat |
| --- | --- | --- |
| Codex | The desktop app's thread, turn, and read-receipt databases under `~/.codex`. The reader currently expects `state_5.sqlite` and `thread_history_1.sqlite`. | Opens the thread with a Codex link. |
| Claude Code | Claude Desktop's Code session metadata, unread state from a memory copy of its LevelDB, and live registrations under `~/.claude/sessions`. A recent matching transcript entry can supply the pending question or approval. | Opens the session in Claude Desktop. Standalone terminal sessions without Desktop metadata do not appear. |
| Antigravity | The conversation summary database, annotations, and recent transcript excerpts under `~/.gemini/antigravity`. | Finds the conversation link through Accessibility in the open workspace window. |

You can use any subset of the apps. An empty first launch shows **No recent chats**. These readers depend on the source apps' on-disk formats and window structure. If a source app update breaks an integration, the other readers continue independently. A chat's project may need to be open in Antigravity before Chat Shelf can focus it.

### Optional SSH workspace

To include remote Antigravity chats and live status for Claude Desktop sessions associated with a remote host, put the following in `~/Library/Application Support/Chat Shelf/config.json`. Create the directory if needed and replace the example alias with one from your own SSH config.

```json
{"ssh_host": "my-devbox"}
```

The host needs Python 3.9 or later, noninteractive SSH authentication and a previously trusted host key. Chat Shelf runs the bundled `Collectors/remote.py` through SSH on each refresh. The script reads that account's session metadata and excerpts and returns them to the Mac. For Claude, use the same alias shown in the Desktop session. On disconnect, previously observed remote chats can remain visible with offline status. Remove the setting to return to local-only operation.

## Development and license

The native sidebar lives in `Sources/`, the Python readers in `Collectors/`, and the Claude unread helper in `receipts/`. The test suite uses synthetic chats and temporary databases. Use fictional titles and excerpts in issue reports, screenshots, and test fixtures.

Chat Shelf is distributed under the [MIT License](LICENSE). The Go helper includes the Go runtime, goleveldb, and snappy. Their original notices are in [Licenses](Licenses/) and are included in the built app. Chat Shelf is an independent project.
