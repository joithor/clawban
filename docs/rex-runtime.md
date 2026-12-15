# Rex Runtime (Opt-In)

Clawban supports running coding agents (`claude`, `codex`, `agy`) directly inside [Rex](https://rex.app) terminal panes with optional [Clove](https://clove.fast) copy-on-write worktrees — alongside or instead of T3 Code.

Rex Runtime is **off by default**. When disabled, Clawban makes zero `rex`, `clove`, or extra `gh` process spawns and keeps T3 boards, `store.json`, and UI unchanged.

## Quickstart

1. **Install Clawban**: download the prebuilt `Clawban.app` from [GitHub Releases](https://github.com/sidpremkumar/clawban/releases) (or run `./scripts/install.sh` to build from source).
2. **Prerequisites**:
   - **Rex** (`api_revision >= 37`, checked via `rex version --json`) installed in `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, or `Rex Server.app`.
   - One or more coding CLIs (`claude`, `codex`, `agy`) in a trusted directory (`~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, `~/.cargo/bin`).
   - Optional: **Clove** (`>= 0.1.48`) for copy-on-write worktrees (falls back automatically to `git worktree`).
   - Optional: **GitHub CLI (`gh`)** signed in (`gh auth login`) for automatic PR discovery and PR labels.
3. **Enable Rex Runtime**: open **Settings (⌘,) → Rex Runtime → Enable Rex Runtime** (or click `"Rex detected · Enable Rex Runtime…"` in the sidebar footer on T3-absent Macs).
4. **Enable Remote Control in Rex.app**: open **Rex.app → Settings → Enable Remote Control** so `"Open in Rex"` can switch Rex sessions automatically (`session.select` + positional `block focus`).
5. **Install signed lifecycle hooks**: in **Settings → Rex Runtime → 5. Signed Lifecycle Hooks**, click **Install** for each CLI you use. This registers `Clawban.app/Contents/MacOS/clawban-rex-hook` while preserving your existing hooks and saving a `.clawban.bak` backup.
6. **Register MCP (optional)**: in **Settings → MCP**, click **Add to Codex** (`~/.codex/config.toml`) and/or **Add to Antigravity (agy)** (`~/.gemini/config/mcp_config.json`). Both refuse symlinks (`O_NOFOLLOW`) and write `0600` targets + `.clawban.bak` backups.

## Important Operational Notes

### Codex `/hooks` Trust
Codex requires explicit user approval before running newly added hooks in `~/.codex/hooks.json`. After installing Codex hooks from Settings, run `/hooks` once inside `codex` to trust Clawban's entries. Settings → Rex Runtime checks `~/.codex/config.toml` (`[hooks.state."..."]` `trusted_hash`) and shows an amber warning until trusted.

### First-Time Worktree Trust Prompt
When Claude Code or Codex opens a brand-new worktree folder for the first time, the CLI displays its own directory-trust confirmation prompt **before** loading lifecycle hooks. Because hooks do not fire pre-trust, Clawban shows the card as **`Running`** until you trust the folder once in Rex. Once trusted, subsequent permission requests and turn completions fire Tier 1 hooks immediately.

### Clove Worktrees & Cleanup
- By default, Clawban passes `--no-setup` on `clove new` and `--no-teardown` on `clove rm` so untrusted repo hooks never execute automatically. You can opt in per board in **Board Settings → Run repo Clove setup/teardown hooks**.
- **Auto-remove clean worktrees when cards move to Done** is opt-in and off by default. Clawban always skips dirty worktrees and windows with more than one pane unless you explicitly confirm recovery actions (`Delete with --keep-forks`, `Retry worktree removal`, or `Detach anyway`).
- Clawban never reads or modifies `<repo>/t3.json` for Rex boards.

### Security & Scoped MCP Auth
- Each Rex card agent, mate, and minion receives its own per-agent bearer token stored in `~/Library/Application Support/Clawban/tokens/` (mode `0600`, referenced via `CLAWBAN_TOKEN_FILE`, never passed in `rex --env` values) and persisted in `tokens/registry.json` (mode `0600`) across app restarts.
- `clawban-mcp` enforces role-based tool allowlists (`card_agent`, `minion`, `mate`, `interactive`), verifies `REX_BLOCK` binding, and fails closed if the token file is missing, empty, or a symlink.
- Clawban never auto-injects permission-bypass flags (`--dangerously-skip-permissions`, `--dangerously-bypass-approvals-and-sandbox`, `--mode=auto`, etc.).

## Trying the Staged Rex Demo

Launch the standalone Rex demo without touching your real `store.json` or live Rex server:

```sh
open -n build/DerivedData/Build/Products/Debug/Clawban.app --args -demo-rex
```

## Troubleshooting

- **"Enable Remote Control in Rex.app Settings" banner**: open Rex.app Settings and turn on Remote Control. Clawban still focuses the block inside the session and brings Rex.app forward.
- **Hooks installed, but waiting notifications don't appear**:
  - For Codex, run `/hooks` in `codex` to trust Clawban's hooks.
  - Check `~/.claude/settings.json`, `~/.codex/hooks.json`, or `~/.gemini/config/hooks.json` still reference `clawban-rex-hook`.
  - Use the ladybug **Copy debug info** button in the Mate Panel to inspect `Rex reachable`, `Telemetry tier`, `Codex hooks`, and `GitHub rate limit` (redacted, zero tokens).
- **Pane shows `Pane missing in Rex`**: the Rex window was closed externally before the agent completed. Use **Detach pane** or **Restart in Rex** in the card detail popover.
