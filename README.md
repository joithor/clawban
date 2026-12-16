<p align="center">
  <img src="Sources/Clawban/Assets.xcassets/AppIcon.appiconset/icon_256x256@2x.png" width="128" alt="Clawban app icon">
</p>

<h1 align="center">Clawban</h1>

A native macOS kanban app (SwiftUI) for running a fleet of coding agents. Claw + kanban. Inspired by [Yardmaster](https://github.com/ApostPap/yardmaster).

![A Clawban board linked to Linear and T3 Code, with agents running, waiting for input and opening PRs](docs/screenshots/board.jpg)

## How it works

▶ [40-second video](https://github.com/sidpremkumar/clawban/blob/main/docs/how-it-works.mp4)

Every card can get an **agent**: a [T3 Code](https://t3.codes) thread in its own git worktree, prompted with the card's notes. Clawban watches the threads and PRs and moves the card for you.

Each board also has two long-lived T3 threads that coordinate it:

- **Mate**: the thread you chat with, in the board's mate panel (⌥⌘M). As in first mate: you're the captain.
- **Minion**: runs the board day to day. It gets every agent event, starts and steers agents, and keeps the canvas current.

<p align="center"><img src="docs/overview.png" width="900" alt="You talk to the mate. The mate gives direction to the minion. The minion runs one agent per card. Clawban sits underneath, with the board, MCP and a local API."></p>

Both threads drive Clawban through its MCP server (`clawban-mcp`, bundled in the app), so everything they do shows up on the board.

### The Inbox

The minion never talks to you. When it needs a decision, an action, or has something worth knowing, it files an **Inbox item** with a sketch, the options and its pick. The mate triages the Inbox, then you see what's left.

<p align="center"><img src="docs/inbox.png" width="900" alt="Agent event goes to the minion, which files an Inbox item. The mate settles, holds or leaves it open. You are notified about open items. Your answer goes back to the minion."></p>

- **Settled** by the mate: FYIs, and small reversible picks your standing instructions cover.
- **Held** ("with mate"): taken to you in chat, or parked. Out of the count and the notifications.
- **Open**: money, merges, production, anything irreversible, and every action only you can do. You get a notification if it's still open a few minutes later.

Pick the models in Settings → Models: a default, and one each for mates, minions and card agents. A board can override them in Board Settings. Left on Automatic, Clawban uses the T3 project's default model, then the one last used there.

When an agent asks you a question, the mate asks it in its chat as a picker and passes your answer on. Approvals and secrets you answer yourself with the card's Answer button. Neither the mate nor the minion ever answers for you.

### A card's life

<p align="center"><img src="docs/card-lifecycle.png" width="900" alt="To Do, then In Progress when an agent starts, In Review when a PR opens, Done when it merges and the thread is settled."></p>

Turn **Auto-move with agent** off on a card to keep it where you put it, for work with more steps after the first PR merges. Settling a thread files it away in T3; Clawban does it when a card reaches Done.

### From your phone

The mate's thread is a T3 thread, so you can open it on any device T3 reaches ([T3 Connect](https://github.com/pingdotgg/t3code/blob/main/docs/user/remote-access.md), LAN, Tailscale). Say "show me the board" and it posts a page with what needs you, every column, and links to agents and PRs. The page is a snapshot; ask again for a fresh one. This Mac has to be awake with T3 Code and Clawban running.

## What's in the app

- **Personal boards** stay on this Mac.
- **Linear boards** mirror a team or project, both ways: create, edit, move, delete (archives in Linear). A full pass runs every 60 s and 1.5 s after a local edit. Cards with unpushed edits are never overwritten; otherwise the newer `updatedAt` wins. Card and column order stay local.
- **Suggested mates**: pinned to the bottom of the sidebar, lists active Linear projects you're a member or the lead of that have no board yet. Click one to make its board and start its mate; × hides it, and the header folds the list.
- **Completed boards** (right-click a board > Complete Board…) move to a Completed section at the bottom of the sidebar, folded until you open it. Reopening puts a board back where it was.
- **Edit on the board**: hover a card for its status menu and a pencil that edits the title in place (Return saves, Esc cancels). Column headers and the sidebar's boards have the same pencil for their names. Card edits sync to Linear; board names are Clawban's own, and a Linear board's column names come from Linear.
- **Local-only cards** on a Linear board (Create Linear ticket off) never sync.
- **New T3 Session** (⌘N): a chat-style composer. `/` lists the project's Claude skills. Switch to **Board** at the top to make a new board instead. **Import T3 Session** (⇧⌘T) adds a thread you started in T3 as a hands-off card.
- **Hands-off cards**: the mate and minion stay out of them. You get macOS notifications instead.
- **Pull requests**: every agent PR with review state, checks, merge queue and line counts. Optional auto-labels per board.
- **Find** (⌘K) any agent by title, Linear id, board or PR. **Menu bar**: quick-add a card, see who's running or waiting.
- **Zoom** (⌘= and ⌘-), board icons, a canvas per board for status pages.

| Shortcut | |
|---|---|
| ⌘N / ⌥⌘N / ⇧⌘N | New T3 session or board / card / board |
| ⇧⌘I / ⇧⌘T | Import Linear issue / T3 session |
| ⌥⌘M | Mate panel |
| ⌘K | Find an agent |

## Screenshots

![The card panel open beside the board](docs/screenshots/card-panel.jpg)

<img src="docs/screenshots/pull-requests.jpg" width="523" alt="The board's pull request panel">

Screenshots use the demo board: `open Clawban.app --args -demo`.

## Setup

1. **Install**: Download the latest prebuilt `Clawban.app` from [GitHub Releases](https://github.com/sidpremkumar/clawban/releases) (recommended), or build from source with `./scripts/install.sh` (needs Xcode and `brew install xcodegen`; falls back to ad-hoc signing if the release signing identity isn't installed).
2. **Linear**: Settings (⌘,) → **Sign in with Linear**. It signs in through Linear's MCP server (mcp.linear.app) in your browser, so there's no API key to create. Its tokens only work on the MCP server, so a signed-in Clawban talks to Linear through the server's tools. They have no archive tool, so deleting a card moves its issue to Canceled. States come without Linear's colors or exact order, so columns follow the state types (Triage → Backlog → Todo → started → Done → Canceled). A personal API key still works ("Use a personal API key instead") and uses the GraphQL API with none of those limits. Both are saved in `~/Library/Application Support/Clawban/secrets.json` (mode 0600), so they survive updates whatever they are signed with; a key saved in the Keychain by an older version is moved there on first use.
3. **T3 Code**: keep it running. Clawban uses its CLI (`~/.t3/bin/t3`) and reads its state database read-only. To settle threads, connect in Settings → T3 Code (a limited loopback session; the token lives in `~/Library/Application Support/Clawban/t3-token`).
4. **Rex Runtime (optional)**: run Claude Code, Codex, or Antigravity (`agy`) directly in [Rex](https://rex.app) terminal panes with optional [Clove](https://clove.fast) copy-on-write worktrees. Off by default with zero impact on T3 boards. Enable in **Settings → Rex Runtime** — see [docs/rex-runtime.md](docs/rex-runtime.md) for Remote Control, signed hooks, Codex `/hooks` trust, and troubleshooting.

Data lives in `~/Library/Application Support/Clawban/store.json`. Updates come through Sparkle.

## MCP

The bridge forwards each call to the running app over `127.0.0.1` (port and per-launch token in `mcp.json`, mode 0600) and starts the app if needed. Tools cover boards, cards, agents (`read`, `send`, `settle`, `detach`), the Inbox, canvases, PR labels and opening the app. Settings → MCP registers the bridge with Claude Code / T3 Code and (when Rex Runtime is enabled) safely updates `~/.codex/config.toml` and `~/.gemini/config/mcp_config.json` with `0600` atomic backups.

Tool results carry links that open the app: `clawban://board/<id>`, `clawban://board/<id>/mate`, `clawban://board/<id>/inbox` and `clawban://card/<id>`.

## Development

```sh
xcodegen generate
xcodebuild -project Clawban.xcodeproj -scheme Clawban test \
  -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=""
open -n build/DerivedData/Build/Products/Debug/Clawban.app --args -demo      # staged T3 demo board
open -n build/DerivedData/Build/Products/Debug/Clawban.app --args -demo-rex  # staged Rex demo board
```

Where things live:

- `Models/`: data model and `AppStore`.
- `Services/LinearSync.swift`: sync. `AgentMonitor.swift`: starts threads, polls status, moves cards. `MateNotifications.swift`: which events the minion hears about.
- `Services/MateSession.swift`, `MateUpdates.swift`: the mate and minion instructions, and how existing threads get updates.
- `Services/InboxActions.swift`: Inbox digests, notifications, holds.
- `Services/MCPTools.swift`, `LocalAPIServer.swift`, `Sources/ClawbanMCP/`: MCP tools and the stdio bridge.
- `Services/PullRequests.swift`: PR polling. `Views/`: SwiftUI.

Merging to `main` publishes a release once CI passes (self-hosted runner on the build Mac); see [docs/releasing.md](docs/releasing.md).

The diagrams are in `docs/*.excalidraw`; open them on [excalidraw.com](https://excalidraw.com).
