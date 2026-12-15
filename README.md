<img src="docs/icon.png" width="96" align="right" alt="">

# Diffboard

A small native macOS app that shows, at a glance, **what changed in every git checkout and worktree
on your machine, and which Claude Code session changed it**.

When several Claude Code sessions work in parallel, some in their own worktree, some in the same
main checkout, it gets hard to tell what is pending where. Diffboard puts it all in one window:
every repo, every worktree, every session, the change tree like IntelliJ's commit view, the diff,
and an editor with autosave.

![Sessions grouped by folder, the change tree of a worktree and a diff](docs/screenshots/sessions.png)

## Features

- **Worktrees view**: every repo found under your code folders, with all its worktrees (Claude's
  `.claude/worktrees/*`, Codex's, any `git worktree`). Each one shows its uncommitted changes and
  its commits ahead of `origin/main`, with the Claude sessions that run in it.
- **Sessions view**: your Claude Code sessions grouped by folder (or by status), one line each, with
  what they left pending. Click one to see its files; ↗ (or ⏎) opens it in the Claude app.
- **Who changed what**: in a checkout shared by several sessions, each changed file shows the
  sessions that edited it, read from the Claude Code transcripts. Selecting a session in `main`
  shows only its files.
- **Change tree**: Staged, Changes, Unversioned files, and *Committed*: what a branch adds to
  `origin/main`, or what `main` has not pushed yet.
- **All files**: browse the whole repo, files ignored by git included (dimmed), and edit any of them.
- **Diff and editor**: syntax-highlighted diff, or the whole file in an editor with line numbers and
  IntelliJ-style autosave, and find / replace (⌘F) with every match highlighted. A file a session changes on disk reloads by itself; nothing you type is
  ever overwritten.
- **Go to file** (⌘P): fuzzy search across the selected worktree.
- **`diffboard://` links**: a link opens a file in the editor, ready to type in, so a Claude session
  that wants you to edit a file can just hand you one (see below).
- Native, light and fast: SwiftUI, no dependencies, a 2.5 MB app that refreshes the worktree you
  look at every 3 seconds.

![Worktrees of two repos, each file tagged with the sessions that edited it](docs/screenshots/worktrees.png)

![All files of a repo, ignored files dimmed, and the editor](docs/screenshots/editor.png)

## Install

**[Download Diffboard.dmg](https://github.com/amelki/diffboard/releases/latest/download/Diffboard.dmg)**,
open it and drag Diffboard to Applications. Universal (Apple Silicon and Intel), signed and
notarized; needs macOS 14 or later. More on [neuronik.io/diffboard](https://neuronik.io/diffboard).

To build it yourself instead, you need the Xcode command line tools (Swift 5.10+):

```bash
git clone https://github.com/amelki/diffboard.git
cd diffboard
./build.sh --install   # builds Diffboard.app, copies it to ~/Applications and opens it
```

`./build.sh` alone leaves the app in `build/Diffboard.app`.

## Open a file from a link

```
diffboard://open?path=/absolute/path/to/file[&line=N]
```

The path may start with `~` (spaces as `%20`); `line` puts the caret on that line. A file inside one
of your repositories opens in the main window, selected in *All files*, in the editor. Any other file
(`~/.claude/CLAUDE.md`, a config file…) opens in a small editor window of its own. Both autosave.
From a terminal: `open "diffboard://open?path=~/.claude/CLAUDE.md"`.

To have Claude Code sessions hand you these links, add something like this to `~/.claude/CLAUDE.md`:

```markdown
When you want me to edit or review a local file, give me a clickable Diffboard link instead of
asking me to open it: [CLAUDE.md](diffboard://open?path=/abs/path/CLAUDE.md&line=12). Absolute
path (or ~), spaces as %20, line optional. If I ask you to open it, run `open "<that link>"`.
```

## How it finds things

- **Repositories**: git repos up to 3 levels under your code folders. By default the ones that
  exist among `~/Code`, `~/Developer`, `~/Projects`, `~/src`, `~/dev`, `~/GitHub`, `~/repos` and
  `~/workspace`; change them in Settings (⌘,). Right-click a repo to hide it.
- **Worktrees**: `git worktree list` for each repo.
- **Claude sessions**: the session files the Claude desktop app keeps for its Code tab
  (`~/Library/Application Support/Claude/claude-code-sessions`), and the Claude Code transcripts
  (`~/.claude/projects`) for which files each session edited. Without Claude, Diffboard is simply a
  git changes viewer.
- **Session status**: read from an emoji at the start of the session title, if you use that
  convention: ⏳ in progress, ⚠️ blocked, 🚀 waiting for the build, 📤 waiting for a reply,
  🖥️ monitoring, ⏸️ paused, 🗂️ exploration, ✅ done.

Diffboard writes nothing but the files you edit. Git runs with `GIT_OPTIONAL_LOCKS=0`, so it never
takes the index lock of a checkout where a session is committing.

Since it runs git on its own in every repo it finds, it does not let a repo's `.git/config` start
programs: fsmonitor and hooks are switched off and diffs run without external tools or textconv
filters. Diffs are cut at 4 MB while they are read, files over 3 MB are not opened in the editor,
and a file that is a symlink leading out of its repo is read-only.

> The Claude session files, the transcripts and the `claude://` link that opens a session are not
> public, documented formats. They work with the current Claude desktop app and may change.
> Diffboard is not affiliated with Anthropic.

## Shortcuts

| Keys | Action |
| --- | --- |
| ↑ ↓ | Move in the lists |
| ⏎ | Open the selected session in Claude; in the change tree, switch Diff / File |
| ⌘1 / ⌘2 | Diff / File |
| ⌘P | Go to file |
| ⌘S | Save now (autosave does it anyway) |
| ⌘F / ⌥⌘F | Find / Find and replace in the open file |
| ⌘G / ⇧⌘G | Next / previous match |
| ⌘E | Find the selected text |
| ⌘R | Refresh everything |

## Configuration

Settings (⌘,) holds the scanned folders and the hidden repos. Environment variables override the
locations, for tests or demos:

| Variable | Default |
| --- | --- |
| `DIFFBOARD_SCAN_ROOTS` | the folders above (colon-separated) |
| `DIFFBOARD_CLAUDE_SESSIONS_DIR` | `~/Library/Application Support/Claude/claude-code-sessions` |
| `DIFFBOARD_CLAUDE_PROJECTS_DIR` | `~/.claude/projects` |
| `DIFFBOARD_CACHE_DIR` | `~/Library/Caches/Diffboard` |

## Development

```bash
swift build                               # debug build
.build/debug/Diffboard --dump             # prints the repos, worktrees and sessions it sees
.build/debug/Diffboard --test-editor      # autosave, reload and conflict checks
.build/debug/Diffboard --test-syntax      # every highlighted language
.build/debug/Diffboard --test-security    # a hostile repo: no command run, no huge read, no write outside
scripts/demo/make-demo.sh ~/diffboard-demo   # fake repos and sessions (the screenshots)
scripts/demo/run-demo.sh ~/diffboard-demo
scripts/release.sh 0.2.0                  # signed, notarized DMG + GitHub release (Developer ID needed)
```

## License

MIT
