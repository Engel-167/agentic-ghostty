# Agentic Ghostty

A personal fork of [Ghostty](https://github.com/ghostty-org/ghostty) (based on
`v1.4.0`, branch `agentic`) that adds a workspace around the terminal for
working with coding agents (Claude Code, Antigravity CLI, Codex, Gemini CLI,
OpenCode, Aider…).

The terminal core (VT parser, renderer, font stack, image protocols) is
untouched. Everything new lives in the GTK app runtime under
`src/apprt/gtk/agentic/`, plus a small number of hooks in upstream files so the
fork stays rebaseable.

> This fork is **not** intended to be upstreamed. Ghostty's
> [AI_POLICY.md](AI_POLICY.md) applies to outside contributions.

## Look and feel

The workspace UI follows the design language of Warp and Terax: neutral
chrome derived from your terminal theme (`background`/`foreground`), hairline
borders, dense type, monospace for paths and numbers, and Octicons-based
symbolic icons (`src/apprt/gtk/agentic/icons`, MIT, see `LICENSE-octicons`).
Styles live in `src/apprt/gtk/agentic/style.css` (served as `agentic.css`).

- **Panel layout**: in a small window the sidebar and the review/browser
  pane float over the terminal, so it isn't narrowed (narrowing re-wraps
  wide output such as fastfetch). When the window is maximized, fullscreen
  or at least 1200px wide they dock beside it. Switches live as you resize
  (`agentic-panel-layout`, `agentic-dock-min-width`).
- **Sidebar**: project header (repo, branch, `+adds −dels`), pages, and a
  bottom activity bar with badges.
- **Vertical tabs**: the Agents page lists every tab, Warp-style: an agent
  avatar with a status badge (working / needs input / done / exited), the
  branch and folder, and elapsed time. While the sidebar is open the
  horizontal tab bar is hidden (`agentic-vertical-tabs`).
- **Composer**: "Ask Claude Code to…" with an agent picker and a worktree
  toggle.
- **Profile**: your GitHub avatar in the top-right corner of the header bar.
  Click it for a popover with your stats for the current project.
- **Status bar**: cwd breadcrumbs, branch and diff stats, agent counts,
  today's spend, and review/browser pane toggles.

## Features

| Area | What it does |
| --- | --- |
| **Sidebar** | Toggleable left sidebar (headerbar button, *Agentic* menu, command palette or a keybind) with pages: Agents, Files, Changes, GitHub, Usage. Follows the working directory of the focused terminal. |
| **Agents** | One-click launchers for agent CLIs found on `$PATH` (each opens in its own tab, titled and marked). Optional *run in a new git worktree* for parallel agents. Live list of agent tabs (launched here, or detected by their title, e.g. `agy`, `claude` or Claude Code's ◐/✳ markers) with status: working (spinner on the tab), needs input (bell or OSC 9/777 notification; badge + tab indicator until you look at it), idle, exited. "Working" comes from the agent's title marker when it has one (Claude Code: ◐/◑ busy, ✳ idle), otherwise from an OSC 9;4 progress report or the TUI's status line ("esc to interrupt" / "esc to cancel", e.g. Antigravity CLI, Gemini CLI, Codex). Click to jump. Worktree list with terminal / agent / diff-vs-base / remove actions. |
| **Files** | Lazy file tree of the project root (git root of the focused terminal's cwd). Activate a file to preview it in the side pane; *Open in editor* opens `$EDITOR` in a split; *Insert path* types the path into the terminal (handy for `@file` mentions). Fuzzy file search (`git ls-files`), right-click menu, hidden-file toggle. |
| **Review pane** | Diffs with a line-number gutter, file headers and hunk bands; file previews with line numbers. **Ask agent** pastes a question about what is shown (with the file as context) into the selected or most recent agent tab, or starts one. |
| **Changes** | `git status` view with staged/unstaged files, per-file and whole-tree diff review with colouring, stage / unstage / discard (untracked files go to the trash), commit box with an AI-generated message (`claude -p`, or `agy -p` when only the Antigravity CLI is installed), push. Refreshes live while visible. |
| **GitHub** | Uses the `gh` CLI (OAuth via `gh auth login --web`). Shows auth state, PRs and issues of the current repo, checks of the current branch. Actions: view PR diff in the review pane, ask an agent to review it, checkout, open in the built-in browser, create PR, fix failing checks or an issue with an agent in a new worktree. |
| **Browser pane** | Built-in WebKitGTK 6 browser on the right side, with a dev-server picker (listening localhost ports), loaded on demand with `dlopen` so Ghostty still starts without WebKit installed. Optionally opens `localhost` links clicked in the terminal (dev servers started by agents). |
| **Profile** | Header-bar avatar (from `gh api user`, cached in `~/.cache/ghostty/agentic/avatar`). Its popover shows your GitHub identity and your contributions to the current project: commits, lines added/removed, files touched, a 26-week contribution grid with streak, first/last commit and share of all commits (local git, matched on your git email and GitHub noreply address, honours `.mailmap`), the codebase size and top languages (`git grep -c`), your PRs/merged/issues/reviews in the GitHub repo and your GitHub contributions over the last year (one GraphQL call). Works offline/without `gh` with the local stats only. |
| **Usage** | Token usage and estimated cost for Claude Code (from `~/.claude/projects/**/*.jsonl`): today, current 5h block, last 7 days, this month, per model and per project, estimated at API list prices. |

## Building

Requirements (Arch / CachyOS package names): `gtk4 libadwaita blueprint-compiler
webkitgtk-6.0` (browser, optional at runtime), `git`, `github-cli` (GitHub page,
optional). Zig `0.17.0` (`mise use zig@0.17.0`).

```sh
zig build -Doptimize=ReleaseFast -fsys=fontconfig -fsys=freetype -fsys=harfbuzz
./zig-out/bin/ghostty
```

Keep the `-fsys` flags: without them Ghostty bundles its own font libraries,
which clash with the system ones GTK uses and crash at startup when the
versions differ.

## Configuration

All options go in the normal Ghostty config file.

```ini
# Show the agentic sidebar when a window opens
agentic-sidebar = true
# Open links clicked in the terminal in the built-in browser:
#   never | localhost | always
agentic-browser-links = localhost
# Hide the horizontal tab bar while the sidebar (with its tab list) is open
agentic-vertical-tabs = true
# Sidebar and side pane: auto (float over the terminal in small windows,
# dock when maximized/fullscreen or wide enough) | overlay | dock
agentic-panel-layout = auto
# Narrowest window (px) that docks them in auto mode
agentic-dock-min-width = 1200
# Restyle the window chrome to blend with the terminal colors
agentic-chrome = true
# Extra agent launchers (repeatable): name=command
agent = Claude=claude
agent = Claude (yolo)=claude --dangerously-skip-permissions
```

Everything is reachable from the headerbar buttons, the main menu's *Agentic*
submenu and the command palette. No keybinds are bound by default (to avoid
clashing with Ghostty's own defaults, e.g. `ctrl+shift+o` is *split right*);
bind the `agentic:<command>` action yourself:

```ini
keybind = ctrl+shift+b=agentic:sidebar
keybind = ctrl+alt+a=agentic:new-agent
keybind = ctrl+alt+g=agentic:changes
keybind = ctrl+alt+w=agentic:browser
```

| Command | Effect |
| --- | --- |
| `sidebar` | toggle the sidebar |
| `agents` / `files` / `changes` / `github` / `usage` | show that sidebar page |
| `browser` / `review` | toggle the browser / review pane |
| `pane` | toggle the right pane |
| `new-agent` | launch the default (first) agent in a new tab |
| `refresh` | re-read git state |

## Developer notes

- Tests: `zig build test -Dtest-filter=agentic`.
- Visual testing without a screenshot tool: set `AGENTIC_SNAPSHOT=/tmp/shot`
  (and optionally `AGENTIC_SNAPSHOT_STEPS="changes;@reviewall;usage;@profile"`,
  `AGENTIC_SNAPSHOT_QUIT=1`); the first window runs each step and renders
  itself to `/tmp/shot-<n>-<step>.png`. See `src/apprt/gtk/agentic/snapshot.zig`.
- Snapshot steps `@size=WxH`, `@maximize`, `@unmaximize` resize the
  window (panel layout testing); `@profile` opens the profile popover (rendered to a
  separate `-popover.png`).
- Fork fix outside the GTK runtime: `src/termio/Exec.zig` copies `-c` shell
  commands into the exec arena (upstream referenced memory freed right after
  surface init, so `command`-override tabs could exec garbage).

## Fork maintenance

### Repository layout

| Remote | Repository | Role |
| --- | --- | --- |
| `origin` | `Engel-167/agentic-ghostty` (GitHub fork) | where this fork is pushed |
| `upstream` | `ghostty-org/ghostty` | the original project, fetch only |

| Branch | Contents | Rule |
| --- | --- | --- |
| `main` | exact mirror of `upstream/main` | never commit here; update with `scripts/agentic/sync-upstream.sh --mirror` or GitHub's *Sync fork* |
| `agentic` (default) | an upstream release + the agentic layer | everything you run and build on |
| `feat/*` | work in progress | branch off `agentic`, merge back into it |
| `sync/*` | temporary upstream integrations | created by the sync script, fast-forwarded into `agentic`, then deleted |

### Keeping the fork thin

Upstream merges stay easy as long as the fork mostly *adds* files:

1. New code goes in fork-owned paths: `src/apprt/gtk/agentic/` (Zig, CSS,
   icons), `scripts/agentic/`, `AGENTIC.md`. These never conflict.
2. Upstream files only get small hooks, each marked with an `agentic:`
   comment: a field, a call into `agentic/`, a template slot, a config
   option. Put logic in `agentic/` and call it from a one-line hook.
3. Config options are prefixed `agentic-`, keybind actions use
   `agentic:<command>`.
4. Fixes to upstream bugs are separate commits with upstream's subject
   style (e.g. `termio: …`), so they can be dropped cleanly once upstream
   fixes them.

`scripts/agentic/sync-upstream.sh --hooks` lists the upstream files the fork
touches (the only places conflicts can happen). Today:
`window.blp`, `window.zig`, `application.zig`, `surface.zig`, `Surface.zig`,
`Config.zig`, `action.zig`, `Binding.zig`, `command.zig`, `ghostty.h`,
`gtk.zig`, `gresource.zig`, `SharedDeps.zig`, `Exec.zig`.

### Pulling in upstream

The fork follows upstream **releases** by default (stable, and what
Ghostty's own packages ship); pass `main` to track development instead.

```sh
scripts/agentic/sync-upstream.sh          # latest release tag, e.g. v1.4.1
scripts/agentic/sync-upstream.sh main     # or upstream main
```

The script fetches `upstream`, merges the ref into a new `sync/<ref>`
branch cut from `agentic`, then builds and runs the agentic tests. If it
passes, try the build and fast-forward:

```sh
git switch agentic && git merge --ff-only sync/v1.4.1 && git push origin agentic
```

On conflicts it stops and lists the files: keep upstream's version and
re-apply the marked `agentic:` hooks, then `git commit --no-edit` and
`scripts/agentic/sync-upstream.sh --verify`. `git rerere` is enabled, so a
conflict you resolved once is resolved automatically the next time.

Merges, not rebases: `agentic` is published, so its history is never
rewritten. Check `minimum_zig_version` in `build.zig.zon` after a sync;
upstream occasionally moves to a newer Zig (`mise use zig@<version>`).

### Cherry-picking a single upstream fix

When a fix lands on upstream `main` that you want before the next release:

```sh
git fetch upstream && git cherry-pick -x <sha>
```

`-x` records the origin, and the later release merge recognises the change.

### CI

Upstream's workflows need upstream's runners and secrets, so their jobs only
queue here: put `[skip ci]` in commit messages when pushing.

`.github/workflows/agentic-package.yml` is the fork's own. It builds the Arch
package from `scripts/agentic/arch/PKGBUILD`, runs the agentic tests and
publishes a release. It uses no artifacts or caches, so it takes up no Actions
storage. Bump `pkgrel` (or `pkgver` after a sync) first, then:

```sh
gh workflow run agentic-package.yml -R Engel-167/agentic-ghostty
```

Ghostty refuses to build a commit tagged with anything but `vX.Y.Z`. To build
a released commit locally, pass `-Dversion-string=1.4.0-agentic`.
