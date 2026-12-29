<img src="icon.png" width="128" alt="Git-R-Done icon">

# Git-R-Done

A tiny macOS window that lists every open pull request across your personal repos and your organizations' repos, with each PR's build status, unresolved comments, and a one-click merge button.

It sits in the bottom-right corner of your screen, either floating above other windows or behind them, your choice.

![Git-R-Done showing open PRs grouped by repo](docs/screenshot.png)

## Features

- **All your open PRs in one place.** Covers every repo owned by you or by any org you belong to, grouped by repo.
- **Build status** for the latest commit:
  - ✅ checks passed
  - ❌ checks failed
  - 🕒 checks running
  - ➖ no checks

  The name of the first failing check appears next to the PR number, for example `✗ test`.
- **Review state.** Shows whether the PR is approved, has changes requested, or still needs a review.
- **Age.** How long the PR has been open, for example `#172 · 3d`.
- **Author.** The GitHub login of whoever opened the PR, after the age: `#172 · 3d · octocat`.
- **Unresolved review threads.** An orange bubble shows the count. Click it to jump straight to the first unresolved thread.
- **Merge readiness.** A green **Merge** button appears only when GitHub reports the PR as cleanly mergeable, it isn't a draft, and every review thread is resolved. Otherwise the row says why: `draft`, `conflicts`, `blocked`, `unstable` or `checking…`.
- **Update button.** For PRs whose branch is `behind`, a blue **Update** button merges the base branch into the PR branch (`gh pr update-branch`).
- **Merge with confirmation.** Uses the repo's default merge method (merge, squash or rebase).
- **Click a PR to open it in Chrome.** Falls back to your default browser if Chrome isn't installed.
- **Deploy panel.** When a PR leaves the list, either merged here or on GitHub, its repo appears in the panel on the right. The panel follows the latest push-triggered workflow run on the branch the PR merged into, which is your CI/CD pipeline. It shows `running 2m` while the run is going, with `· 1 queued` if newer runs are waiting behind it, then `deployed 5m ago`, or the failure. A finished deploy drops off the panel an hour after it completes. Click an entry to open the run. Right-click it and choose **Stop tracking** to remove it.
- **Notifications.** You get a macOS notification when a PR's checks pass or fail, when a PR becomes ready to merge, when someone reviews a PR you wrote or are assigned to, or when a deploy finishes. Click the notification to open the PR or the run. Notifications skip hidden repos and follow the Mine toggle.
- **Mine toggle.** The **Mine** button in the header switches between all open PRs and only the ones you wrote or are assigned to.
- **Hide repos you don't care about.** Right-click a repo header or a PR and choose **Hide**. Bring them back from **Hidden Repos** in the settings. Hidden repos are remembered.
- **Floating window or menu bar.** Turn on **Show in Menu Bar** to move the app into a menu bar icon. Click the icon to open the same panel. The Dock icon and window go away, and polling, notifications and deploy tracking keep running in the background. Turn the setting off to get the floating window back.
- **System stats.** Turn on **Show System Stats** for CPU, GPU and memory percentages with two-minute charts above the PR list. A metric turns red at 80% or more. Off by default.
- **Menu bar text.** In menu bar mode, **Menu Bar Text** adds any of CPU, GPU, memory and the open PR count next to the icon. `PR 3!` means the last refresh failed, so the count may be out of date. If the menu bar is too full to show the item, open the app again to get the window.
- **Start at Login.** Off by default, and available once the app is in `/Applications`.
- **Always on Top** (window mode) switches the window between floating and normal level.
- **Auto-refresh.** The PR list refreshes every 5, 30 or 60 seconds, set under **Refresh Every** (default 30). Press ⌘R or ↻ to refresh the PRs and deploys now. The deploy panel runs on its own schedule (see below).
- **Settings** live in the **⚙ gear menu** in the header, and in the **View** menu in window mode: Show in Menu Bar, Menu Bar Text, Always on Top, Show System Stats, Start at Login, Refresh Every, Hidden Repos. In menu bar mode the gear menu also has **Quit**. All settings are remembered.

## Requirements

- macOS 14+
- Xcode Command Line Tools (`xcode-select --install`), for `swiftc`
- [GitHub CLI](https://cli.github.com/), logged in (`gh auth login`)

Git-R-Done has no token setup of its own. It shells out to `gh`, so it sees exactly what your `gh` login sees.

## Build & install

```bash
./build.sh            # builds build/Git-R-Done.app
./build.sh --install  # also copies it to /Applications
```

Run a self-test. It checks the readiness, review and stats logic and does one live fetch through `gh`:

```bash
build/Git-R-Done.app/Contents/MacOS/GitRDone --selftest
```

## How it works

It's two Swift files with no dependencies: `GitRDone.swift` is the app, and `SystemStats.swift` has the system readings and charts. Here's what it does:

1. At launch, `gh api user` and `gh api user/orgs` find your login and your orgs. Restart the app after joining a new org.
2. On each refresh, one GraphQL search, `is:pr is:open archived:false user:<you> org:<org>…`, fetches the PRs. `gh --jq` flattens the results.
   The search costs about 5 GraphQL points, so even the 5-second refresh (about 3,600 points an hour) stays under GitHub's 5,000 points an hour.
3. Clicking the comment bubble looks up the first unresolved thread's link on demand.
4. Merging runs `gh pr merge <url> --<method>`. **Update** runs `gh pr update-branch <url>`.
5. The deploy panel makes one REST call per tracked repo, `actions/runs?event=push&branch=<base>&per_page=10`, and shows the run in progress rather than a newer one queued behind it. It calls every 10 seconds while a run is in progress or within 3 minutes of a merge, otherwise every 5 minutes. REST has its own 5,000-requests-an-hour limit, separate from GraphQL.
   This is cheaper than `gh run watch`, which polls every 3 seconds by default.
6. System stats are read every 2 seconds from the kernel (CPU, memory) and IOKit (GPU), and only while a stats setting is on. Memory counts app, wired and compressed memory. With more than one GPU, the busiest is shown.

| What | When | Cost |
|---|---|---|
| PR list | every 5, 30 or 60 s (your choice) | ~5 GraphQL points |
| Deploy panel | 10 s while running, otherwise 5 min | 1 REST call per tracked repo |
| Comment link | on click | 1 GraphQL point |

## Known limits

- Shows only the first 100 open PRs.
- Right after a push, GitHub computes mergeability lazily, so a PR may show `checking…` until the next refresh.
- Orgs that restrict OAuth app access may not appear in `gh api user/orgs`.
- Merges are detected only while the app is running: a PR that vanishes from the open list between two refreshes counts as merged. That includes PRs closed without merging, which add the repo to the deploy panel too.
- The deploy panel shows the newest push-triggered run. If one merge starts several workflows, it shows the one that started last.
- Only the newest review on a PR is checked, so if two arrive between refreshes you get one notification. Reviews from bots count too.
- With **Mine** off, you also get notifications for bot PRs, such as dependency updates.
- The app is ad-hoc signed and isn't notarized. Build it locally rather than downloading a binary.

## Ideas / not yet built

- **Keyword filter:** hide every repo whose name matches a word, such as `sandbox` or `archive`.
- **Repo picker:** a checklist of repos to show, as an alternative to hiding them one at a time.

## Credits

The system stats, menu bar text, start at login and review notifications come from [macstatusbar](https://github.com/mkohn/macstatusbar) by Matthew Kohn, used with his permission.

## License

Copyright © 2026 Justin Brodley. Licensed under the [Mozilla Public License 2.0](LICENSE).

You're free to use, modify and ship this. If you distribute a modified version of these files, you must publish those changes under MPL-2.0, and you must keep the copyright and license notices.

**Please give back:** if you improve it, open a PR here. If you build something on it, a credit and a link back to this repo are appreciated.
