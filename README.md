# xcsym

Semantic Swift/ObjC symbol lookups for Claude Code, powered by Xcode's
on-disk SourceKit index.

[![license: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](./LICENSE)
[![Claude Code](https://img.shields.io/badge/Claude%20Code-plugin-8A63D2)](https://claude.com/claude-code)

A [Claude Code](https://claude.com/claude-code) plugin that lets Claude
query Xcode's existing symbol index instead of falling back to `grep`.
References, overrides, conformances, and refactor impact analysis on
Swift/ObjC code go through `indexstore-db`, the library SourceKit-LSP uses,
and symbols are identified by USR.

It reads the index Xcode writes to DerivedData, local packages' own index
stores, and [an index that a language server keeps](docs/how-it-works.md#an-index-that-a-language-server-keeps)
(the swift-language-server plugin's). It starts no daemon, keeps no second
copy of your source, and runs no builds on your behalf. It warns when the
index is stale rather than acting.

## Where it comes from

xcsym is heavily based on
[claude-xcindex](https://github.com/drewalth/claude-xcindex) by Andrew Althage,
and continues from a fork of it. Its history up to that fork, and seven later
commits of his, are in this repository under his name.

It is maintained by one person for their own daily use. Its floor is the
current Xcode, and it changes as its owner meets a need or a fault while using
it. Anyone is welcome to use it as it is.

## Requirements

- A Mac with Apple silicon on macOS 27.3 or later. The released binary is
  arm64 only.
- Xcode 27.3 or later (Swift 6.4), selected with `xcode-select`. Projects are
  read from the index it writes for the iOS 27.3 and macOS 27.3 SDKs; older
  Xcode versions are not supported.
- [Claude Code](https://claude.com/claude-code).
- An Xcode project (`.xcodeproj` / `.xcworkspace`), or a package, with an
  index: Xcode writes one while the project is open there and on a build, and a
  [language server can keep one](docs/how-it-works.md#an-index-that-a-language-server-keeps)
  where Xcode has none.

## Install

```
claude plugin marketplace add mrinaldhillon/xcsym
claude plugin install xcsym@xcsym
```

First run downloads the `xcsym` binary of the same version from its GitHub
release, checks it against the checksum the plugin was released with, and
caches it under the plugin directory — no `npm install`, no manual build.

Then, in a Swift project:

```
/xcsym:setup
```

This confirms the binary is ready, locates your Xcode project, and — with
your confirmation — runs `xcodebuild` per scheme so the index is populated.
Skip it if you build in Xcode yourself.

Verify with `/plugin` and `/xcsym:status`. If anything looks off, see
[Troubleshooting](#troubleshooting).

<details>
<summary>Install from a local clone</summary>

Useful for pinning to a specific commit or hacking on the plugin:

```sh
git clone https://github.com/mrinaldhillon/xcsym.git
cd xcsym/service && swift build -c release
```

Then in Claude Code:

```
/plugin marketplace add /absolute/path/to/xcsym
/plugin install xcsym@xcsym
```

The launcher detects the from-source build at
`service/.build/release/xcsym` and symlinks it instead of downloading.
</details>

## Usage

The skill triggers automatically based on what you ask — no special syntax.

- "Where is `UserService` used?"
- "What calls `fetchUser`?"
- "What depends on `NetworkClient.swift`?"
- "What will break if I change `AuthManager`?"
- "Rename `fetchUser` to `loadUser` across the codebase."
- "What tests cover `ModelData.swift`?"

```
You: Find all callers of fetchUser.
Claude: [mcp__plugin_xcsym_xcsym__find_symbol
         → mcp__plugin_xcsym_xcsym__find_references]
        → 6 call sites across 4 files. Reads the lines around each.
```

`/xcsym:status` checks index freshness and reports which files changed since
the index last read them.

### Tips

- **Keep the index current.** Answers name the files that changed after the
  index last read them; [how it works](docs/how-it-works.md#freshness) says
  what brings it up to date.
- **Lead with the symbol.** "Where is `X` used" beats "find usages of the
  thing that fetches users" — name lookups disambiguate, USR lookups are
  authoritative.
- **Use it before a rename.** The answer covers every override and
  implementation, and says which uses the index cannot see. Build afterwards.

## MCP tools

Exposed under `mcp__plugin_xcsym_xcsym__*` (pattern
`mcp__plugin_<plugin>_<server>__`). Signatures and examples in
[docs/tools-reference.md](docs/tools-reference.md),
and the Swift patterns `plan_rename` is tested on in
[docs/rename-patterns.md](docs/rename-patterns.md).

| Tool | Purpose |
|---|---|
| `find_symbol` | Name → candidate USRs with kind and defining file. |
| `find_references` | Occurrences with file, line, column, role: by `usr` for one symbol, or by name grouped by symbol. |
| `find_definition` | The canonical definition site. |
| `find_overrides` | Every override or implementation of a method, at every level, and what it overrides itself. |
| `find_conformances` | Types declared to conform to a protocol, or to one that refines it. |
| `blast_radius` | Minimal set of files affected by editing a file. |
| `status` | The index stores read, when last written, the files changed since, and the Swift files with no index. |
| `plan_rename` | Semantic rename plan tiered by confidence — see [docs/tools-reference.md](docs/tools-reference.md#tiers) for tier definitions. |

## Skill & hooks

- **`swift-symbols`** — how to read the index's answers and what they leave out, for finding uses, planning a refactor, renaming, changing a signature or deleting code.
- **Server instructions** — what the tools answer and which to call first. Claude Code gives them to a session at its start, before any tool's description.
- **`SessionStart` and `SubagentStart` hooks** — say in one sentence what the tools are for, and how fresh the index is, to the session and to each subagent before its first step. An agent in a git worktree is told about that worktree's index. They say nothing where there is no Xcode project, or in a Swift package that Xcode never opened.
- **`PreToolUse` hook** (Grep, and `grep`, `rg` and `git grep` in the shell) — when a search covers the project's Swift or Objective-C files and looks for a symbol (`func refresh`, `UnitReader`, `.fetchUser(`), it names the tools that answer it, and when a word search is needed all the same. It speaks once for each session and each subagent, and only where the project has an index. Searches for text, inside one file, on a pipe or in a past commit get no note. It never blocks a search.

## Troubleshooting

Run `xcsym-doctor`: Claude Code puts the plugin's `bin/` on its shell's PATH,
so ask Claude to run it, or run `./bin/xcsym-doctor` in a checkout. It checks
the platform, Xcode, `libIndexStore`, `swiftc`, the binary and the freshness of
the index. Symptoms, fixes and what the doctor does not see are in
[docs/troubleshooting.md](docs/troubleshooting.md).

## Development

```sh
make build-debug    # debug build
make test           # run tests (expects external fixtures checked out)
make test_ci        # run tests without the external fixtures
make test-hooks     # bash regression tests for the hooks
make ci             # the full CI, run locally (scripts/ci.sh)
make release        # cut a release from origin's main (scripts/release.sh)
make help           # list all dev targets
```

`make test` runs the external-fixture coverage suites (TCA, swift-log), which
need those repos checked out under `~/Library/Caches/xcsym/`. Where they are
absent the suites **fail by design** — a silent skip would register as a
passing test with zero assertions. Either run `make test_ci`
(sets `XCSYM_ALLOW_FIXTURE_SKIP=1` and skips them), run `make ci`, which
fetches them at their pinned SHAs, or
fetch the fixtures first: `scripts/fetch-fixture.sh tca` and
`scripts/fetch-fixture.sh swift-log`.

```
xcsym/
├── .claude-plugin/plugin.json     # plugin manifest, with the MCP server's entry
├── launcher/run                   # starts the server; fetches its program once
├── bin/xcsym-doctor               # diagnostic, a command in Claude's shell
├── service/                       # Swift MCP server
├── skills/swift-symbols/          # how to read the index, and what it leaves out
├── commands/                      # /xcsym:setup, /xcsym:status
├── hooks/                         # session-start.sh, pre-grep.sh
├── scripts/                       # developer scripts: build, fixtures, release
└── Makefile                       # dev task runner (build, test, lint, format)
```

PRs welcome — see [CONTRIBUTING.md](./CONTRIBUTING.md). Please open an
issue to discuss architectural changes first.

---

## Architecture

```
Claude Code
    ↓ (MCP over stdio)
xcsym plugin
├── Skill           — how to read the index, and what it leaves out
├── Hooks           — freshness warnings + name the tool when a search looks for a symbol
├── Slash commands  — /xcsym:setup, /xcsym:status
└── Swift binary    — MCP server, queries IndexStoreDB
    ↓ (reads)
Index stores: Xcode's (DerivedData), local packages' (.build), a kept one
    ↑ (written by)
Xcode, SwiftPM and language servers
```

One native Swift binary, speaking MCP directly via Anthropic's
[Swift SDK](https://github.com/modelcontextprotocol/swift-sdk). No Node
runtime, no intermediate process. The mental model (which index answers,
freshness, DerivedData resolution, USR-first lookups) is in
[docs/how-it-works.md](docs/how-it-works.md).

## Complementary tools

This plugin focuses on **semantic queries** over an index on disk.
It is not a language server and does not build, test, or run your
project. Pair it with:

### Anthropic's [`swift-lsp`](https://claude.com/plugins/swift-lsp)

Live LSP features (completion, diagnostics, hover) backed by
SourceKit-LSP. Different layer: `swift-lsp` is an editor-UI integration
(no MCP tools the agent can call); `xcsym` exposes semantic queries to
the agent loop. They don't overlap.

| | `swift-lsp` | `xcsym` |
|---|---|---|
| Backend | SourceKit-LSP server | `indexstore-db` reader |
| Source of truth | live Swift source | index stores on disk |
| Requires Xcode build? | No | No where a language server keeps the index; else one Xcode wrote |
| Diagnostics & completion | Yes | No |
| Hover / jump-to-definition | Yes | Definition only |
| Agent-callable MCP tools | No (editor-UI only) | 8 tools |
| Overrides / conformances / blast-radius | Not first-class | Yes |
| Works on Linux | Yes | No (macOS only) |
| Freshness model | always live | answers name stale files |

### Build & test orchestration

- Apple's [`mcpbridge`](https://developer.apple.com/documentation/xcode) (ships with Xcode 26.3+) for build, test, preview, docs.
- [`XcodeBuildMCP`](https://github.com/cameroncooke/XcodeBuildMCP) for older Xcode versions.

## Prior art

- [`apple/indexstore-db`](https://github.com/swiftlang/indexstore-db) — the query library this plugin wraps.
- [`block/xcode-index-mcp`](https://github.com/block/xcode-index-mcp) — closest prior art, Python + Swift MCP server for Goose/Cursor.
- [`michaelversus/SwiftFindRefs`](https://github.com/michaelversus/SwiftFindRefs) — CLI with the same core query.

## Privacy

Runs entirely on your local machine. No telemetry, no analytics, no
tracking. The only network request is to GitHub to download the prebuilt
binary on first run. All queries run locally against index stores on
your disk.

## License

MIT — see [LICENSE](./LICENSE).
