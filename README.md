# DevSweep

A small macOS menu bar app that gets disk space back from the things coding agents and dev tools leave behind, without touching work you haven't saved.

If you use Codex, Claude Code, Cursor or other agents that work in their own git worktrees, your disk fills up fast. Each worktree is a full checkout with its own `node_modules`, build output and Xcode DerivedData, and nobody removes them when the work is merged. iOS work adds simulators, previews and archives on top.

DevSweep finds all of this, checks each item and sorts it into three groups:

- **Safe:** every check passed. Selected for you.
- **Review:** probably fine, but look first. Never selected for you.
- **Keep:** in use, recently changed or holding unsaved work. Can't be cleaned.

Nothing is deleted without your click unless you [choose otherwise](#asking-before-deleting).

## Install

Requires macOS 14 or later, and Xcode or the Command Line Tools to build it.

```sh
git clone https://github.com/booma-stephan/devsweep.git
cd devsweep
scripts/build-app.sh --install   # builds and copies DevSweep.app to ~/Applications
open ~/Applications/DevSweep.app
```

Turn on **Open at login** in Settings to keep it running in the background.

For pull request status, install the [GitHub CLI](https://cli.github.com) and run `gh auth login`. Without it, worktrees are judged by whether their commits are on the remote, which is more cautious.

**To update,** quit DevSweep from its menu, then run this in the `devsweep` folder:

```sh
git pull
scripts/build-app.sh --install
open ~/Applications/DevSweep.app
```

## Try it without cleaning anything

```sh
swift run DevSweep --scan
```

prints what a scan finds and exits. It never deletes anything.

## What it looks at

| Group | What | Rule |
|---|---|---|
| Agent worktrees | Worktrees in `~/.codex/worktrees`, `~/.cursor/worktrees`, `.claude/worktrees` and any other worktree of your repositories | See [How it decides a worktree is safe](#how-it-decides-a-worktree-is-safe) |
| Build caches | Xcode DerivedData, Xcode builds and clones in `/tmp`, `.next` and `.turbo` folders | Not in use, not changed recently |
| Build output in checkouts | Xcode build folders, SwiftPM `.build`, `.next` and `.turbo` inside your repositories and their worktrees, including in `.cache` | See [Build output in kept worktrees](#build-output-in-kept-worktrees) |
| Simulators and Xcode | Idle and unavailable simulators, older simulator runtimes, SwiftUI preview simulators, archives, old device symbols | Simulators, runtimes and archives always need your review |
| Package caches | npm, npx, uv, Yarn, CocoaPods, Homebrew, old Playwright browsers, pnpm store prune | The tool isn't running |
| System | Time Machine local snapshots, swap, old macOS installers | Swap is advice only: restart to free it |

## Which folders it scans

You don't have to tell DevSweep where your code is. It looks at what your tools already know:

- projects you've opened in **Claude Code** (`~/.claude.json`, or `$CLAUDE_CONFIG_DIR`)
- folders you've opened in **VS Code, Cursor, Windsurf or VSCodium**
- the **Codex** worktree folder (`$CODEX_HOME/worktrees`, normally `~/.codex/worktrees`) and **Cursor**'s `~/.cursor/worktrees`
- common names like `~/Code`, `~/Developer` and `~/Projects`, if they exist

It scans the parent folder of each project, so sibling repositories are found too. App data in `~/Library`, hidden folders and the home folder itself are never scanned as code folders. Worktrees are found through git, wherever they live, including Claude Code's `.claude/worktrees` and folders in `/tmp`.

On first launch DevSweep shows how many folders it found. In **Settings → Folders** you can turn folders off, add your own with **Add Folder…**, or turn automatic discovery off and list folders by hand. To see the list in a terminal:

```sh
swift run DevSweep --folders
```

## How it decides a worktree is safe

A worktree is **kept** if any of these is true:

- a running process has its working directory inside it (a shell, dev server, agent or `xcodebuild`)
- it has uncommitted changes or untracked files
- something in it changed in the last 3 days (you can change this)
- it's locked with `git worktree lock`
- its pull request is still open

It goes to **review** instead of safe if it holds gitignored files that look like secrets or data (`.env*`, keys, certificates, local databases), because `git worktree remove` deletes ignored files without asking.

It also goes to **review** when a Codex or Claude Code session from somewhere else, active in the last 3 days (or your "keep" setting, if longer), mentions files inside it. Agents sometimes borrow a toolchain or package cache from another worktree, and a process check can't see that.

It's **safe** when its PR was merged or closed and the worktree's HEAD is the PR's head commit (this works with squash merges), or, when there's no PR, when every commit is already on the remote.

Anything in between is listed for **review** and not selected.

Worktrees are removed with `git worktree remove`, never `--force`, so git itself refuses to remove one with changes. The branch and its commits stay in the repository.

## Build output in kept worktrees

A worktree that has to stay can still give back its build folders. DevSweep offers one as **safe** when all of these are true:

- it looks like Xcode, SwiftPM, `.next` or `.turbo` output, or a folder of downloaded Swift packages (`-clonedSourcePackagesDirPath`, `--scratch-path`) without local changes
- git ignores it and tracks nothing in it
- nothing is using it, and it wasn't built in the last day
- the worktree isn't locked
- it holds no `.xcarchive` or `.ipa`

The source around it isn't touched, uncommitted changes included. Other large files in `.cache` are listed so you know about them, but DevSweep never deletes them.

## Simulators and Xcode

- **Simulators** that are shut down and unused for 3 days (the same setting as for worktrees) go to **review**. Cleaning one erases it: its apps, sign-ins and test data are deleted, and the simulator itself stays.
- **Simulator runtimes** go to **review**, except the newest for each platform and any a running simulator uses, which are kept.
- **Preview simulators** are **safe** when Xcode is closed and they weren't used in the last day.
- **Unavailable simulators**, whose runtime is gone, are **safe**. They can't start any more, so they're deleted.
- **Archives** older than 3 days go to **review**. You need them to read crash reports from that build.

## What it never deletes

**Always protected:** system folders, passwords and keys (`~/.ssh`, `~/.aws`, Keychains and similar), mail, messages, app data, and Codex and Claude Code session logs. There is no setting to turn this off.

**Protected until you allow them:** Desktop, Documents, Downloads, Pictures, Movies, Music and iCloud Drive. If you keep code in one of these, allow it in **Settings → Safety**.

**Your own:** add any folder with **Protect Folder…**.

Protection covers everything inside a folder, and any folder that contains it. DevSweep follows symlinks before checking, and checks again right before every deletion.

## Asking before deleting

Choose in **Settings → Safety**:

- **Always ask me** (the default): nothing is deleted without your click.
- **Ask the first time, then clean automatically:** when you clean something, the confirmation lists the kinds that are new. Leave the box ticked, and DevSweep cleans that kind by itself after later scheduled scans, if the item passes every check.

Approval for worktrees and build output counts for one project only. You can take back any approval in Settings. Simulators, simulator runtimes, archives, macOS installers and anything marked for review are never cleaned automatically. Time Machine snapshots aren't either, unless you turn on **Release Time Machine local snapshots after every clean**.

## Connect Claude Code

A build can fill the disk long before the next scheduled scan, so Claude Code can check with DevSweep first. Open **Settings → Agents** and click **Connect**, or run:

```sh
~/Applications/DevSweep.app/Contents/MacOS/DevSweep connect claude
```

This installs a small plugin through Claude Code's own plugin commands. It applies to new sessions. You can also install it from inside Claude Code, but it does nothing without the app:

```
/plugin install devsweep --marketplace booma-stephan/devsweep
```

What it does:

- **When a session starts** and space is below your warning level, it tells Claude how much is free.
- **Before a heavy command** (`xcodebuild`, `swift build`, new worktrees and simulators, clones, Docker builds, package installs) it checks free space:
  - Below 20 GB, it cleans items you approved, largest first, until there's enough. Then the command runs. This happens at most every 10 minutes.
  - Below 5 GB, if cleaning didn't help, it stops the command and asks Claude to tell you.

You can change both limits. Other commands aren't checked.

The plugin can only trigger cleaning you already approved under [Asking before deleting](#asking-before-deleting). With **Always ask me**, it cleans nothing. DevSweep's commands can't approve anything. `DevSweep clean --confirm` doesn't need an approval, because naming the folder is the approval. An agent that may run terminal commands can run it too, but it only deletes build output that passes every check. If DevSweep is missing, crashes or takes too long, the command runs as usual.

**Disconnect** in Settings, or `disconnect claude`, removes the plugin again.

### Commands

| Command | What it does |
|---|---|
| `DevSweep status` | Shows free space, the last scan's totals and what's approved |
| `DevSweep ensure --free 30` | Cleans approved items until 30 GB are free. Exits with 1 if that isn't reached |
| `DevSweep clean FOLDER...` | Checks the build folders you name. With `--confirm`, deletes the ones that are **safe** |
| `DevSweep connect claude`, `disconnect claude` | Adds or removes the Claude Code plugin |

## Where it deletes from

Worktrees are removed through git, and simulators, runtimes, Homebrew and pnpm through their own tools. Everything else is deleted only from an explicit list of places: projects in Xcode DerivedData, single OS versions in Xcode DeviceSupport, single Xcode archives, recognised build folders inside a git checkout, the npm/npx/uv/Yarn/CocoaPods caches, old Playwright browser builds, top-level folders in `/tmp`, single Claude Code session folders in `/tmp`, `.next`/`.turbo` folders inside your code folders, and `/Applications/Install macOS*.app`. Any other path is refused.

Claude Code's temporary files are listed per session, so an active session doesn't hold on to the others. They always go to **review**, because a session can be resumed.

Temp folders that contain git clones are kept or sent to review when the clone has uncommitted changes, stashes, commits on any branch that aren't on a remote, worktrees elsewhere, or ignored secrets.

## Background behaviour

- Shows available space the way Finder does (free space plus what macOS can purge on request), refreshed every minute. Notifies you when it drops below 30 GB (you can change this).
- Scans once a day (or every 6 hours, weekly, never).
- After a scheduled scan it tells you when more than 5 GB can be cleaned. It only cleans by itself what you approved, see [Asking before deleting](#asking-before-deleting).
- Time Machine local snapshots keep deleted files on disk, so freed space may not show up right away. Select the **Time Machine local snapshots** item (or turn on the setting) to release them.
- If Time Machine hasn't completed a backup in the last 14 days, DevSweep warns you, leaves its local snapshots unselected and never releases them by itself. They may be the only way to get a deleted file back.
- Every item is checked again right before it's cleaned. Anything that changed or came into use since the scan is skipped.

## Privacy

Everything runs on your Mac. DevSweep has no analytics and no network code of its own. The only network access is `gh pr list` for your own repositories, through your own GitHub CLI login.

Folder discovery reads only folder paths: the keys of `projects` in `~/.claude.json` and the `folder` entry of each editor `workspace.json`. Nothing else in those files is read, and the discovered list isn't stored. To see whether a session uses another worktree, DevSweep searches recent Codex and Claude Code session logs for worktree paths. It also reads the dates of your Time Machine backups. None of this is stored or sent.

DevSweep keeps a list of what it cleaned or skipped while cleaning, with paths, in `~/Library/Logs/DevSweep/history.jsonl` on your Mac. You can delete it any time. The totals of the last scan are kept in its preferences.

The Claude Code plugin passes the command Claude is about to run to DevSweep on your Mac. It isn't stored or sent.

Your settings, including the folders you added, turned off or protected and the kinds you approved, are kept in the app's own preferences.

## Known limits

- Sizes come from `du`. pnpm hard-links `node_modules` into its store, so removing a worktree can free less than the size shown.
- The session check covers Codex and Claude Code, not Cursor or other agents. It finds written-out paths. It misses relative paths (`../other/.cache`), and a session that only looked at a worktree also sends it to review.
- The check before heavy commands recognises common tools by name. A script that starts a build isn't noticed, and a command Claude runs isn't limited in how much it writes.
- DevSweep can't know you plan to return to a merged worktree. The 3-day rule and the review list are there for that.
- A folder of Swift packages that was copied from another checkout can still read its git data from there. Deleting the original means the copy has to be downloaded again too.
- It doesn't recognise every build tool. Rust `target` folders and Gradle output, for example, aren't listed as build output.

## Development

```sh
swift test --parallel
```

The rules live in `Sources/DevSweepCore` the app and its commands in `Sources/DevSweep`, and the Claude Code plugin in `agent-plugins/claude`. A new kind of item should start as **review**, and a check that fails must never make an item **safe**.

## License

MIT
