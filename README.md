# Chat Shelf

Chat Shelf is a small, floating macOS sidebar for conversations in Codex, Claude Code in Claude Desktop, Antigravity, and OpenCode. It puts working chats first and shows the latest activity, unread marks, and requests for input when the source app exposes them. Select a row to open the conversation and focus its composer. The pointer stays where you left it.

<img src="docs/images/shelf.png" width="365" alt="Chat Shelf with two working chats, an unread reply, and recent conversations from three apps.">

## Install on macOS

[Download Chat Shelf for Mac](https://github.com/AlexXi19/chat-shelf/releases/latest). Choose the universal ZIP for Apple silicon or Intel, unzip it, and move **Chat Shelf.app** to Applications. Requires macOS 14 or later and the Python 3 supplied by Xcode or Apple’s Command Line Tools. If you need the command line tools, run `xcode-select --install`.

The public build is ad-hoc signed and unnotarized. macOS may ask you to approve the first launch in **System Settings → Privacy & Security**. The release includes a SHA-256 checksum so you can verify the download.

Open the speech-bubble icon in the menu bar to show the shelf or launcher. Global shortcuts are off until you enable them. To let Chat Shelf focus a chat’s message box, choose **Accessibility Settings…** in that menu and enable the installed app.

## Build from source

You need macOS 14 or later, Xcode Command Line Tools with Swift 5.9 or newer and `/usr/bin/python3`, and Go 1.23.2 or newer. Build on the Mac where you plan to run the app. Go downloads the pinned LevelDB dependencies on the first build.

From the repository root, run:

```sh
./scripts/test.sh
./scripts/build.sh
open "build/Chat Shelf.app"
```

For regular use, quit Chat Shelf, move the built app into Applications, and launch it from there. By default the build uses an ad-hoc signature. To focus the composer, choose **Accessibility Settings…** from the Chat Shelf menu bar item and enable the installed app. A checkmark beside that menu item means macOS recognizes the running copy. Moving or rebuilding an ad-hoc signed app can require granting access again. If you have a code-signing identity, set `CODE_SIGN_IDENTITY` when building to sign successive versions with the same identity. A local installation may also keep an app-specific signer in `~/Library/Application Support/Chat Shelf/signing` containing `rcodesign`, `key.pem`, and `cert.pem`. The build pins that certificate and the bundle ID. An explicit `CODE_SIGN_IDENTITY` takes precedence.

## Navigation

- **Recents** brings chats from your connected apps into one list. Use the three-line **Group chats** button at the top right to switch to **By app** or **By project**. Project groups stay separate across apps and hosts. **Tasks per Group** sets the initial number of chats in each expanded group and the working section (default 10). **Load more** adds up to ten at a time.
- **Save Layout** in the view menu records the shelf and the front visible main window of each running harness, Feishu, and Zen across your connected displays. Choose **Load Layout** from the same menu to restore it. Save again to replace the snapshot. Load becomes available after the first save. Layouts are stored locally, and loading is always manual. Loading uses Accessibility or the installed Raycast window manager for same-display moves.
- Choose **Settings (gear) → Shelf Width** for a preset or drag a side edge for a custom width. The shelf remembers its frame. The scrollbar fades after scrolling stops. The shelf follows new activity while at the top and holds your reading position when you scroll down. Starting a new chat from the launcher returns the shelf to the top.
- **Fit Screen Height** follows the usable height of the shelf’s display. Turn it off to set a custom height. **Auto-hide at Left Edge** docks the shelf to that display’s left edge. Move the pointer there to reveal it and move away to hide it. Choose **Settings → Display Behavior** to set visibility for each display. The built-in display defaults to auto-hide. Disconnecting the preferred display moves the shelf to an available screen, and reconnecting it brings the shelf back. The menu bar’s auto-hide switch applies to the shelf’s current display.
- **Global shortcuts are off on a fresh install.** Open the launcher from the shelf gear or menu bar. Choose **Set Launcher Shortcut…** to record a combination such as Control–Space. The same dialog lets you remove it. Under **Recent Chat Shortcuts**, enable Command–Shift–1 and Command–Shift–2 individually to open the first or second chat in Recents. A keycap appears beside a chat when its shortcut is registered.
- **Find a chat** by typing its title, app, or project in the launcher. The launcher search field uses the English input source. Use ↑ or ↓ to select, Return to open, and Escape to dismiss. While the launcher is open, Control–1 through Control–9 activate the matching numbered chat, app, or workspace in the current results. Matching sidebar rows also show those Control shortcuts while the launcher is open, alongside any enabled Command–Shift shortcuts.
- **Start a chat** with `/new` or type `@` to autocomplete an app. Press Tab to choose a project, then Return to open the native composer for typing or pasting an image. App and workspace choices are ordered by their latest chat activity or selection in Chat Shelf. The shelf remembers selections across restarts and tracks each SSH workspace separately from its local copy. Results show the machine beside each project. Type `@local` or `@remote` to narrow the list. For example, `@codex @remote @demo` finds a project saved in Codex’s SSH connections, even before it has a chat. For SSH, Chat Shelf opens a new Codex composer and uses its location and project controls through macOS Accessibility. `@agy @local @demo` selects a local Antigravity project. Remote Antigravity launch uses the project sidebar in the corresponding open SSH workspace.
- A working timer uses the source's start time when available. A trailing **+** means Chat Shelf first observed the chat working that long ago. Other rows show the time of the last recorded activity. Hover over a row for more detail.

Type `@oc` or `@opencode` to start OpenCode. Select a project on this Mac to open a desktop draft, or an SSH project to start OpenCode in Terminal on that machine. CLI-only local installations can use Terminal as well.

The launcher shows the machine and path for each matching workspace.

<img src="docs/images/launcher.png" width="520" alt="The Codex launcher lists the storefront workspace on this Mac and on an SSH host, with keyboard controls below.">


## Data and compatibility

The default feed stays on your Mac. Chat Shelf checks for changes to local status files about every 300 milliseconds, with a full refresh every six seconds as a fallback. It passes conversation metadata and excerpts to the sidebar in memory. It stores display preferences and the last focused chat in macOS user defaults. It has no analytics or account setup.

| Source | Where status comes from | Opening a chat |
| --- | --- | --- |
| Codex | The desktop app's thread, turn, and read-receipt databases under `~/.codex`. The reader currently expects `state_5.sqlite` and `thread_history_1.sqlite`. | Opens the thread with a Codex link. During an active turn, a question badge and preview identify structured async questions until Codex records the matching answer or the turn ends. A UI-only skip can leave the badge visible for the rest of that turn. |
| Claude Code | Claude Desktop's Code session metadata, unread state from a memory copy of its LevelDB, and live registrations under `~/.claude/sessions`. A recent matching transcript entry can supply the pending question or approval. | Opens the session in Claude Desktop. Standalone terminal sessions without Desktop metadata do not appear. |
| Antigravity | The conversation summary database, annotations, and recent transcript excerpts under `~/.gemini/antigravity`. | Opens the exact conversation link in the workspace sidebar. Selecting a chat leaves Antigravity’s sidebar expanded. |
| OpenCode | Local and configured SSH session databases. Reads both legacy and v2 history and merges migrated messages by ID. The v2 records supply activity and read timestamps. | Opens a matching desktop tab or uses OpenCode’s session search and verifies the session ID. As a fallback, Terminal runs OpenCode with the exact session ID on the selected machine. |

You can use any subset of the apps. An empty first launch shows **No recent chats**. These readers depend on the source apps' on-disk formats and window structure. If a source app update breaks an integration, the other readers continue independently. A chat's project may need to be open in Antigravity before Chat Shelf can focus it.

### Local activity

Open **Activity…** from the shelf gear or menu bar and turn on **Record on this Mac**. The seven-day chart counts chat selections, with breakdowns by app and by click or shortcut. Launcher opens and new-chat requests have their own totals. A selection counts once when you choose the chat, even if its app fails to open.

Recording is off by default. Daily counts stay in the app’s preferences on this Mac. Turning recording off pauses it, and **Clear history…** erases the counts. Chat titles, messages, search queries, and workspace paths are never recorded in activity history.

### Plan usage

The toolbar shows a remaining percentage beside each app icon. Antigravity uses the lowest remaining seven-day allowance across its model groups. Codex and Claude use their most constrained current window. Hover over a percentage for the window, reset countdown, and age of older readings. Click for all reported limits and their reset times. A dash means the selected window has no current reading.

Chat Shelf checks once a minute on this Mac. Codex usage comes from rate-limit events in recent local sessions, Claude usage from Claude Desktop’s saved plan history, and Antigravity usage from the running local app’s quota service. Claude can show an older reading until Desktop records another sample.

OpenCode contributes its recorded input, output, reasoning, and cached tokens to the weekly breakdown. When OpenCode Desktop reports a Go allowance or Console budget, its remaining percentage also appears in the toolbar.

The **7d** figure in the same toolbar counts recorded tokens over the last 168 hours, including cached input. Click it for the exact total, per-app counts, cache share, and refresh time. Chat Shelf refreshes this figure every ten minutes and reuses unchanged files. It merges matching records from this Mac and the configured SSH host. A ≥ prefix marks partial coverage. For the token breakdown, the SSH reader sends only file signatures, hashed record IDs, timestamps, and counters.

### Optional SSH workspace

To include remote OpenCode and Antigravity chats and live status for Claude Desktop sessions associated with a remote host, put the following in `~/Library/Application Support/Chat Shelf/config.json`. Create the directory if needed and replace the example alias with one from your own SSH config.

```json
{"ssh_host": "my-devbox"}
```

The host needs Python 3.9 or later, noninteractive SSH authentication and a previously trusted host key. Chat Shelf runs the bundled `Collectors/remote.py` through SSH in the background. The remote reader waits for a status-file change or a six-second timeout before returning a snapshot. The script reads that account's session metadata and excerpts and returns them to the Mac. For Claude, use the same alias shown in the Desktop session. On disconnect, previously observed remote chats can remain visible with offline status. Remove the setting to return to local-only operation.

## Development and license

To produce a universal release ZIP and checksum in `build/`, run `./scripts/package.sh` on a Mac with the build tools above.

The native sidebar lives in `Sources/`, the Python readers in `Collectors/`, and the Claude unread helper in `receipts/`. The test suite uses synthetic chats and temporary databases. Use fictional titles and excerpts in issue reports, screenshots, and test fixtures.

Chat Shelf is distributed under the [MIT License](LICENSE). The Go helper includes the Go runtime, goleveldb, and snappy. Their original notices are in [Licenses](Licenses/) and are included in the built app. Chat Shelf is an independent project.
