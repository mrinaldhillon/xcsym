# Contributing to xcsym

Thanks for your interest in contributing. This document covers the
basics for getting your changes merged.

## Prerequisites

- A Mac with Apple silicon on macOS 27.3+, with Xcode 27.3+ (Swift 6.4)
  selected. Older toolchains and Intel Macs are not supported.
- [Claude Code](https://claude.com/claude-code) for end-to-end testing
- [SwiftLint](https://github.com/realm/SwiftLint) and
  [SwiftFormat](https://github.com/nicklockwood/SwiftFormat)
  (`brew install swiftlint swiftformat`) — `make lint`, `make format` and
  `make ci` need them

## Getting started

```sh
git clone https://github.com/mrinaldhillon/xcsym.git
cd xcsym
make build-debug
make test
```

Run the Swift tests through `make test`, `make test_ci` or
`scripts/swift-test.sh [swift test arguments]`: it puts the tests' fixture
builds and index databases in one folder and removes it after the run.
Plain `swift test` leaves them in the per-user temporary folder.

`make help` lists all developer targets (`build`, `test`, `test_ci`,
`lint`, `format`, `ci`, `release`). They wrap the dev scripts under
`scripts/`.

CI runs on your Mac, not on GitHub: this repository has no GitHub Actions
workflow, because macOS runners are costly and the hosted images lack
Xcode 27.3. Run `make ci` (`scripts/ci.sh`) before opening a pull request and
paste its step summary into the description. It runs lint, the hook and
release-script tests, a release build, the Swift tests, the canary coverage
check, and the TCA and swift-log fixtures at their pinned SHAs; the complete
log path is printed last.

First-time setup sanity check:

```sh
./bin/xcsym-doctor
```

Reports pass/fail on Xcode, `libIndexStore.dylib`, `swiftc`, the cached
binary, DerivedData resolution, and freshness.

## Git workflow

Create a feature branch from `main`:

```sh
git checkout main
git pull origin main
git checkout -b feature/your-feature-name
```

Branch name prefixes are informational only — the commit messages are
what drive the release.

## Commits — Conventional Commits (required)

This repo uses [Conventional Commits](https://www.conventionalcommits.org/)
to drive [semantic-release](https://semantic-release.gitbook.io/).
**The PR title is what ends up in the release notes and determines the
version bump**, so get the prefix right.

| Prefix | Version bump | Use for |
|---|---|---|
| `feat:` | minor (x.Y.0) | a new user-visible capability |
| `fix:` | patch (x.y.Z) | a bug fix |
| `docs:` | none (unless you set `scope: release`) | docs-only changes |
| `refactor:` | none | behavior-preserving cleanup |
| `test:` | none | adding or adjusting tests |
| `chore:` / `build:` / `ci:` | none | tooling, deps, workflow |
| `feat!:` | major (X.0.0) | incompatible change |

For an incompatible change, say what breaks in the subject line. Do not put
`BREAKING CHANGE:` in the body: the release notes copy everything after it,
attribution lines such as `Co-Authored-By:` included.

Example body:

```
feat: add maxDepth parameter to blast_radius

- Exposes an optional cap on traversal depth (default 10)
- Prevents runaway queries on deep dependency graphs

Closes #42
```

First line ≤72 chars, imperative mood, no trailing period. Body
explains *why*, not *how*.

## Running tests

```sh
scripts/swift-test.sh --parallel                    # all tests
scripts/swift-test.sh --filter StalenessTests
scripts/swift-test.sh --filter IndexQuerierTests
```

Tests run against a throwaway SwiftPM canary fixture under
`service/Tests/Fixtures/CanaryApp`. Nothing in your home directory or
DerivedData is touched.

The scripts build with the dependency versions in `service/Package.resolved`
and no others, as two packages are followed by branch. To take newer ones, run
`swift package update` in `service/`, then `make ci`, and commit the file.

Coverage philosophy: **happy path + freshness edge cases**, not 100%.
One passing test per MCP tool is the confidence bar; deep exhaustive
coverage on the freshness/DerivedData contracts that are load-bearing
for correctness.

## How to add a new MCP tool

Every tool is plumbed through four places — keep them in sync. See
`.claude/CLAUDE.md` for the architectural context; this is the mechanical
checklist.

1. **Register the tool schema.**
   `service/Sources/xcsym/MCPServer.swift` — add a new `Tool` constant
   inside `ToolDefinitions`, then append it to `ToolDefinitions.all`.
   This is where the user-visible name, description, and input schema
   live.

2. **Dispatch.**
   Same file, in `Dispatcher.handle`. Add a `case` for your new
   tool name that extracts arguments, builds a `Request` with a new `op`
   (`Models.swift`) and passes it to `processor.handle`.

3. **Processor op.**
   `service/Sources/xcsym/RequestProcessor.swift` — add a `case` for the
   `op` in `handle`, and a private `handle<YourOp>` async method. Resolve the index store via
   `DerivedDataLocator` (reuse, don't reimplement), load the cached
   `IndexQuerier` via the actor, call the query, and return a typed
   result.

4. **Query method.**
   `service/Sources/xcsym/Queries.swift` — add the `IndexStoreDB`
   call and data shaping on `IndexQuerier`. Structured data out, not
   user-facing strings — formatting happens in `MCPServer.swift`.

5. **Test it.**
   `service/Tests/xcsymTests/IndexQuerierTests.swift` — one
   happy-path test against the canary fixture. If the tool needs
   symbols the fixture doesn't have yet, add them to
   `service/Tests/Fixtures/CanaryApp/Sources/CanaryApp/*.swift` and
   document the additions in comments.

6. **Document it.**
   Add an entry to `docs/tools-reference.md` and, if user-relevant,
   mention it in the README's "MCP tools" table.

Optional but usually expected:

- When and how to use the tool goes in its own description. Add to
  `skills/swift-symbols/SKILL.md` only what the description and the answer
  cannot say.
- CHANGELOG `[Unreleased]` entry.

## Pull requests

Before submitting:

1. **Build passes**: `make build`
2. **Tests pass**: `make test`
3. **Format passes**: `make lint` (or `make format` to auto-fix)
4. **CHANGELOG updated** if the change is user-visible
5. **Manual test in Claude Code** for anything that affects MCP tool
   behavior

Open the PR against `main`. The template (`/.github/pull_request_template.md`)
has a checklist. Address review feedback with new commits — don't
force-push during review. PRs squash-merge on land.

## Code style

- Follow existing patterns. Four-space indent, MARK comments for
  section dividers.
- No force-unwrapping unless the crash is intentional. Explain why in
  a comment at the unwrap site.
- Prefer clarity over cleverness.
- Document public APIs; inline comments only for *why*, not *what*.
- Run `swiftformat .` before pushing.

## Labels (maintainers)

Issue and PR labels are managed via
[`scripts/setup-labels.sh`](scripts/setup-labels.sh). Run it once to
bootstrap (or re-apply) the area labels (`freshness`, `index`,
`mcp-protocol`, `plugin`, `ci`, `dependencies`) on top of GitHub's defaults:

```sh
./scripts/setup-labels.sh
```

Idempotent — safe to re-run when adding a new area.

## Releasing (maintainers)

Releases are cut on a maintainer's Mac with `make release`
(`scripts/release.sh`; `--dry-run` previews without publishing):

1. It clones origin's `main` into a temporary directory, so the release sees
   only origin's tags and the binary is built from the released commit.
2. It runs `scripts/ci.sh` there, external fixtures included. `--skip-ci`
   leaves this out, for a small fix whose own tests have run.
3. It builds the arm64 release binary, strips the names of internal functions
   from it, signs it ad hoc, and checks that it starts and stops
   (`scripts/build-release-binary.sh`, which also runs on its own).
4. semantic-release analyzes the commits since the last tag. If any
   `feat:` / `fix:` / `feat!:` commits exist, it sets the version in
   `plugin.json` and `Version.swift`, builds the binary again with it, writes
   that binary's SHA-256 into `launcher/xcsym.sha256`, commits and tags, and
   creates the GitHub release.
5. The script uploads the binary as the release's `xcsym` asset and
   checks GitHub's digest of it against the local one. `launcher/run` fetches
   it from the release of the plugin's own version, and starts it only if its
   SHA-256 is the committed one. So if the upload fails, upload the files the
   script kept, with the command it prints: a rebuild may give another file.
   `xcsym.dSYM.zip` goes with it: the names stripped from that binary, to
   read a crash report with
   (`atos -o xcsym.dSYM/Contents/Resources/DWARF/xcsym -arch arm64 -l <load address> <address>`).

A dry run stops before the checksum is written and the files are uploaded.

To preview what the next release will contain:

```sh
git log --oneline $(git describe --tags --abbrev=0)..HEAD
```

To land a change *without* triggering a release, use `docs:`,
`chore:`, `refactor:`, `test:`, `build:`, or `ci:` prefixes.

## Questions?

- Bugs, feature requests, usage questions and early-stage ideas:
  [open an issue](https://github.com/mrinaldhillon/xcsym/issues/new/choose).
- Security vulnerabilities: see [SECURITY.md](./SECURITY.md).
