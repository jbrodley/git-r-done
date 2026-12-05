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
- **Unresolved review threads.** An orange bubble with the count.
- **Merge readiness.** A green **Merge** button appears only when GitHub reports the PR as cleanly mergeable, it isn't a draft, and every review thread is resolved. Otherwise the row says why: `draft`, `conflicts`, `behind`, `blocked`, `unstable` or `checking…`.
- **Merge with confirmation.** Uses the repo's default merge method (merge, squash or rebase).
- **Click a PR to open it in Chrome.** Falls back to your default browser if Chrome isn't installed.
- **Mine toggle.** The **Mine** button in the header switches between all open PRs and only the ones you wrote or are assigned to.
- **Hide repos you don't care about.** Right-click a repo header or a PR and choose **Hide**. Bring them back from **View → Hidden Repos**. Hidden repos are remembered.
- **View → Always on Top** switches between floating and normal window level. The setting is remembered.
- **Auto-refresh** every 5, 30 or 60 seconds, set in **View → Refresh Every** (default 30). Press ⌘R to refresh now.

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

Run a self-test. It checks the readiness logic and does one live fetch through `gh`:

```bash
build/Git-R-Done.app/Contents/MacOS/GitRDone --selftest
```

## How it works

It's one SwiftUI file (`GitRDone.swift`) with no dependencies. Here's what it does:

1. At launch, `gh api user` and `gh api user/orgs` find your login and your orgs. Restart the app after joining a new org.
2. On each refresh, one GraphQL search, `is:pr is:open archived:false user:<you> org:<org>…`, fetches the PRs. `gh --jq` flattens the results.
   The search costs about 3 GraphQL points, so even the 5-second refresh (about 2,160 points an hour) stays under GitHub's 5,000 points an hour.
3. Clicking the comment bubble looks up the first unresolved thread's link on demand.
4. Merging runs `gh pr merge <url> --<method>`.

## Known limits

- Shows only the first 100 open PRs.
- Right after a push, GitHub computes mergeability lazily, so a PR may show `checking…` until the next refresh.
- Orgs that restrict OAuth app access may not appear in `gh api user/orgs`.
- The app is ad-hoc signed and isn't notarized. Build it locally rather than downloading a binary.

## Ideas / not yet built

- **Keyword filter:** hide every repo whose name matches a word, such as `sandbox` or `archive`.
- **Repo picker:** a checklist of repos to show, as an alternative to hiding them one at a time.
- **Update branch button** for PRs that show `behind`.

## License

Copyright © 2026 Justin Brodley. Licensed under the [Mozilla Public License 2.0](LICENSE).

You're free to use, modify and ship this. If you distribute a modified version of these files, you must publish those changes under MPL-2.0, and you must keep the copyright and license notices.

**Please give back:** if you improve it, open a PR here. If you build something on it, a credit and a link back to this repo are appreciated.
