# Contributing to omarchy-signal

Thank you for your interest in omarchy-signal. Before opening an issue or pull
request, please read this policy so nobody wastes time.

## Maintenance expectations

This project is solo-maintained in spare time on a **best-effort** basis. There
is no SLA, guaranteed response timeline, or commercial support.

## What we accept: bug fixes only (issue first)

External pull requests are **only accepted for confirmed bug fixes**:

1. Search existing [Issues](https://github.com/iamteedoh/omarchy-signal/issues)
   and [Discussions](https://github.com/iamteedoh/omarchy-signal/discussions)
   first.
2. Open a [Bug Report](https://github.com/iamteedoh/omarchy-signal/issues/new?template=bug_report.yml)
   with clear reproduction steps and redacted environment details.
3. **Wait for the maintainer to confirm the bug** (adds the `confirmed` or
   `accepted` label) before writing code.
4. Reference the confirmed issue in your pull request body using a GitHub closing
   keyword (for example, `Fixes #123`).

**Unsolicited pull requests** — including feature PRs, speculative refactors,
or PRs that do not link an open `confirmed` or `accepted` issue — **are closed
automatically without review**.

## Feature requests (GitHub Discussions only)

Do not open GitHub Issues or pull requests for feature requests.

- Propose new features and enhancements in
  [GitHub Discussions (Ideas)](https://github.com/iamteedoh/omarchy-signal/discussions/categories/ideas).
- Ask usage questions in
  [GitHub Discussions (Q&A)](https://github.com/iamteedoh/omarchy-signal/discussions/categories/q-a).
- If the maintainer decides to adopt an idea, it will be promoted to a tracked
  issue. External feature PRs are only considered if an issue is explicitly
  labeled `accepted`.

## Forking is welcomed and encouraged

This project is free software under the [GNU General Public License v3.0](LICENSE).
If you need a feature that is out of scope here, **please fork the repository
and customize it for your workflow**.

- **No support for forks:** Bugs, questions, or build issues from modified forks
  cannot be supported in this repository.
- **Distinguish your fork:** In line with GPLv3 §7(b)/(c) and good open-source
  etiquette, rename or clearly distinguish modified forks so users do not
  confuse them with official releases or report fork bugs upstream.

## AI-assisted contributions

You are 100% responsible for every line of code you submit, regardless of what
tools helped write it.

- **Mandatory disclosure:** Complete the **AI Assistance Disclosure** section in
  the pull request template honestly.
- **Strict quality bar:** You must understand every line changed, keep the diff
  minimal and strictly scoped to the confirmed issue, and locally run and verify
  the full validation suite below before opening a PR.
- **Zero tolerance for unverified AI output:** Speculative, bloated, unverified,
  or hallucinated AI-generated PRs will be closed immediately without review,
  and repeat offenders may be blocked from the repository.
- **Clean git history:** Do not include AI co-author trailers or attribution
  boilerplate in commit messages or PR titles.

## Prerequisites

- Omarchy 4.x (Quattro) for anything that touches the shell plugin
- Python 3.11 or newer (the tests run on 3.12 in CI)
- Node.js 20 or newer (tests for `Model.js`)
- Lua 5.1 or newer, or LuaJIT (tests for `config/bindings.lua`)
- `qrencode` and ImageMagick (used by a few tests)
- gitleaks 8.30.1 or newer

`signal-cli` is **not** needed to run the test suite: the integration tests
drive the bridge with `tests/python/fake_signal_cli.py`.

## Set up from a clean clone

```bash
git clone https://github.com/iamteedoh/omarchy-signal.git
cd omarchy-signal
make test
```

To try a change on your own desktop, `./install.sh --no-bind --no-menu`
copies the checkout into `~/.config/omarchy/plugins/iamteedoh.signal` and
restarts the bridge and the shell. Do not symlink a checkout into the
plugins directory; every save would reload the shell.

Never commit secrets, tokens, phone numbers, message history, your
`signal-cli` data directory, or values specific to your own machine.

## Run the validation suite

Run the same checks that protect `main`:

```bash
make python        # unit + integration tests against the fake signal-cli
make qml           # node tests for Model.js
make lua           # Hyprland keybinding handlers in config/bindings.lua
make bash          # static checks: syntax, systemd unit, manifest, QML hygiene
make qmlcheck      # loads Service.qml in a throwaway Quickshell (needs Omarchy)
make security      # the adversarial subset
make secrets       # gitleaks over the full Git history, as CI runs it
```

Anything visual (the terminal client, the popups, the chat window) should be
checked on a real Omarchy desktop before it is called done; `scripts/demo-env.sh`
gives you a bridge with fictional contacts so you never test against your own
account.

Pictures for the README come from the same demo and never from your screen:
`make screenshots` renders the popups, the chat window and the bar panel
offscreen, and `make tui-screenshots` photographs the terminal client in a
private nested Hyprland. Look at every picture before committing it.

## Project layout

- `manifest.json`, `Service.qml`, `BarWidget.qml`, `ChatList.qml`,
  `ConversationView.qml`, `ToastCard.qml`, `Avatar.qml`, `KeyCap.qml`,
  `Bridge.qml`, `Hub.js`, `Model.js`, `Emoji.js`: the Quickshell plugin
  (`Bridge.qml` is its socket connection to the bridge; `Emoji.js` is generated
  by `scripts/gen_emoji_js.py`)
- `bin/omarchy-signal`, `lib/omarchy_signal/`: CLI, terminal client and the
  bridge daemon (`bridge.py`, `rpc.py`, `protocol.py`, `store.py`, `sanitize.py`),
  plus the updater (`update.py`, `sync.py`)
- `systemd/`: the user service unit; `config/`: the keybindings the installer adds
- `install.sh`, `uninstall.sh`, `scripts/`: installer, post-update hook, demo,
  screenshot (`demo-shots.sh`, `demo-tui-shots.sh`, `demo/`) and generator scripts
- `tests/`: Python, node and bash suites
- `docs/`: status notes and the generated `config.example.toml`
- `.github/workflows/`: validation and source-only release automation

## Pull request process

1. Confirm there is an open issue labeled `confirmed` or `accepted`.
2. Create a focused branch from `main`.
3. Make the smallest complete fix, add or update focused tests, and update docs
   only where relevant.
4. Run the full validation suite locally and record your verification in the PR.
5. Use a [Conventional Commit](https://www.conventionalcommits.org/) PR title
   (`fix:`, `docs:`, `test:`, `refactor:`, `ci:`, `chore:`). The PR title
   becomes the squash commit subject and drives `release-please`.
6. Complete every section of `.github/pull_request_template.md`, including
   `Fixes #<issue>` and the AI Assistance Disclosure.
7. Include `SPDX-License-Identifier: GPL-3.0-or-later` within the first 8 lines
   of any newly added source file.
8. Wait for CI checks to pass (external fork CI runs require maintainer
   approval).

### A pull request that does more than one thing

Because every merge is a squash, the PR title is the only commit that reaches
`main`, so a PR normally contributes exactly **one** line to the release notes,
however much it contains.

When a PR carries several distinct changes, list them in an override block in
the **PR body** and release-please will use those lines instead of the title:

```
BEGIN_COMMIT_OVERRIDE
fix: keep the installer from truncating bindings.lua
fix: keep the installer from corrupting the Omarchy menu
test: run the installer end to end against a sandbox HOME
END_COMMIT_OVERRIDE
```

Each line is an ordinary Conventional Commit and lands in its own section. The
block only works with a squash merge, which is what this repository does.

**The opening marker must appear exactly once in the body.** release-please takes
the *first* occurrence as the start of the block, so a PR that also mentions the
marker in prose (while explaining this very mechanism, say) makes it swallow
the prose in between and try to parse list bullets as commits. Describe it as
"the override block" rather than spelling the marker a second time.

That failure is silent: release-please still exits 0 and the release proceeds.
The symptoms are a changelog that is thinner than the work that landed, and a
line in the release-please run log reading:

```
commit could not be parsed: <sha> <the PR title>
error message: Error: unexpected token ' ' at 1:2, valid tokens [(, !, :]
```

followed by a `Considering: N commits` count lower than expected.

To repair it, edit the merged PR's body so the marker appears once, then re-run
the workflow:

```
gh run rerun "$(gh run list --workflow=release-please.yml --limit 1 --json databaseId -q '.[0].databaseId')"
```

This works on an already-merged PR as long as the release PR has not been merged
yet, and it is how the v0.4.2 notes were corrected.

## Releases

release-please watches `main`. After a releasable commit lands it opens (or
updates) a PR titled `chore(main): release X.Y.Z` that bumps `version` in
`manifest.json`, updates `CHANGELOG.md` and `.release-please-manifest.json`.
Merging that PR creates the `vX.Y.Z` tag and the GitHub Release.

`changelog-sections` in `release-please-config.json` decides what appears in the
notes. Release-please hides most types by default (only `feat`, `fix`, `perf`
and `revert` would show), so every type this project uses is listed there
explicitly with `hidden: false`. Only `chore` stays hidden, because
release-please's own `chore(main): release X.Y.Z` commits would otherwise appear
in the notes.

One consequence is deliberate: release-please treats a visible type as
*releasable*, so a `docs:`-only or `ci:`-only PR can open a release PR and bump
the patch version. There is no way to show a type in the notes without making it
releasable, and complete notes are worth the occasional extra patch release.

GitHub does not run workflows on pull requests opened by the Actions token,
so a fresh release PR shows no checks and the protected branch refuses it.
Close and reopen it (`gh pr close N && gh pr reopen N`); CI then runs and the
PR becomes mergeable. Nothing is built or uploaded: users install from the
repository with `omarchy plugin add`, which clones the current `main`.

## Security vulnerabilities

**Do not open public issues or pull requests for security vulnerabilities.**
Follow [SECURITY.md](SECURITY.md) to report vulnerabilities privately.

## License (inbound = outbound)

By submitting a pull request, patch, or other contribution to this repository,
you confirm that you have the right to contribute the work and agree that your
contributions are licensed under the project's
[GNU General Public License v3.0](LICENSE) (inbound = outbound, no CLA
required).
