# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

A Claude Code plugin that wraps Xcode's pre-built SourceKit symbol index
(`indexstore-db`) as MCP tools so Claude can do semantic Swift/ObjC symbol
lookups instead of textual `grep`. Ships an MCP server, a skill, hooks, and
two slash commands. See `README.md` for user-facing docs.

## Build & run

```sh
make build                         # release build
make build-debug                   # debug build
make test                          # run tests
make test_ci                       # tests without the external fixtures
make ci                            # the full CI, locally (scripts/ci.sh)
make release                       # release from origin's main (scripts/release.sh)
make lint                          # swiftformat --lint .
make format                        # swiftformat .
make help                          # list all targets

cd service && swift test --filter xcsymTests.example   # single test
```

The `Makefile` at the repo root is the canonical dev entrypoint and is what
`scripts/ci.sh` invokes; CI runs locally, as GitHub Actions is off for this
repository. Its `build` target wraps `scripts/build.sh`, which runs
`swift build -c release` in the `service/` directory. Re-run after
`git pull`. The binary Claude Code launches is
`service/.build/release/xcsym`.

Developer scripts live under `scripts/` (e.g. `scripts/build.sh`); they never
ship with the plugin. Distributed scripts are in `hooks/`,
`launcher/` (starts the server, and keeps its program beside it) and `bin/`.
Claude Code puts `bin/` on its shell's PATH: only `xcsym-doctor` belongs there.

## Architecture

Single Swift binary. Claude Code spawns `service/.build/release/xcsym`
through `launcher/run`, as `plugin.json` says; the binary speaks MCP over stdio using the
official [modelcontextprotocol/swift-sdk](https://github.com/modelcontextprotocol/swift-sdk).

```
Claude Code ──MCP/stdio──▶ xcsym (Swift) ──▶ IndexStoreDB
```

The source tree:

- `service/Sources/xcsym/main.swift` — starts the MCP `Server` with a
  `StdioTransport` and parks on `waitUntilFinished()`, then closes the
  databases, also when the connection failed.
- `service/Sources/xcsym/MCPServer.swift` — tool registration (schemas,
  descriptions) and the `CallTool` dispatcher that formats text output.
  All user-visible strings live here.
- `service/Sources/xcsym/RequestProcessor.swift` — an actor that caches
  `IndexQuerier` instances by store path and routes internal ops.
- `service/Sources/xcsym/Queries.swift` — the actual IndexStoreDB queries,
  fanned out over Xcode's store, any local package stores and the kept index
  (`IndexStoreSource.swift`, one database each).
- `service/Sources/xcsym/Coverage.swift` — the project's Swift files that
  have no unit (outside every built target), those mentioning a name, and the
  local packages' own index stores under their `.build`.
- `service/Sources/xcsym/ProjectFiles.swift` — the project's Swift files and
  package folders, listed once per request (`IndexQuerier.listFiles`). Every
  request pays for what this and `IndexQuerier.refresh()` do: measure a change
  there with `scripts/latency.py`.
- `service/Sources/xcsym/UnitTable.swift` — reads the store's units (main
  file, module, output file, write time) and chooses the ones that answer:
  per main file and module, every unit at least as new as the source, else
  the newest; none for a source that is gone.
- `service/Sources/xcsym/KeptIndex.swift` — the index that `ios-lsp` keeps of an
  Xcode project: found through its `state.json`, only read. Its rules are a
  contract with `ios-dev-tools` (docs/swift-language-server.md there, format 1);
  `hooks/session-start.sh` finds it the same way. `RequestProcessor.querierForStore`
  waits, 3 seconds at most, for what the keeper still has to read.
- `service/Sources/xcsym/RenamePlanner.swift` — `plan_rename`: the family of
  symbols renamed together, and a tier and reasons per range. Its helpers:
  `SourceLines.swift` (reads the source at a range) and `SwiftText.swift` (parses
  it with swift-syntax, for a label or a word; `SwiftScopes.swift` tells a use
  from a label or a local name), `StoredNames.swift` (names that
  are also data), `WrittenPlace.swift` (the column where an index row's name
  stands, shared with `find_references`),
  `UnindexedUses.swift` (uses the index leaves out), `RenameRefusal.swift`. The
  patterns it is tested on are in `docs/rename-patterns.md`; a new one goes into
  `Tests/Fixtures/RenamePatterns` first.
- `service/Sources/xcsym/DerivedData.swift` — resolves the IndexStore
  DataStore path from a project path.
- `service/Sources/xcsym/Models.swift` — internal wire types used by
  `RequestProcessor` (not MCP-visible).

When adding a tool: register it in `ToolDefinitions.all` (MCPServer.swift),
add a dispatch case in `Dispatcher.handle`, add a `handle<Op>` method on
`RequestProcessor`, add a query method on `IndexQuerier`.

### Contracts that must stay in sync

- **Text Claude reads**: the server's `instructions` (`XcsymServer`), the tools'
  descriptions (`ToolDefinitions`), the notes of the two hooks, the skill and the
  commands. Every session pays for the first three. Say a thing in one of them,
  the nearest to where it is needed, without reasons, history or other plugins'
  names. The start note alone repeats the instructions, in one sentence
  (`hooks/session-start.sh` says why).
- **Op dispatch**: each `op` string in `Request` (Models.swift) must have a
  matching case in `RequestProcessor.handle` and a corresponding MCP tool in
  `ToolDefinitions.all`.

### Concurrency

`Server.start(transport:)` spawns a detached task that handles MCP requests
concurrently. Tool handlers run in parallel tasks. `RequestProcessor` is an
actor so the `querierCache` is race-free; each `IndexQuerier` is reached
only through the actor, which keeps IndexStoreDB access serialized per store
path. Opening a querier awaits the unit reader, so the cache is checked again
after that await before a second querier is built. Every query first calls
`IndexQuerier.refresh()`, which re-reads the units when the store's unit
directory changed and registers, drops or re-imports what changed; IndexStoreDB
is opened with `listenToUnitEvents: false`, so this is the only way it sees
new units.
`RequestProcessor.shutdownAll()` (EOF, SIGINT, SIGTERM) drops the queriers so
IndexStoreDB closes each database and saves it for the next start.

### Freshness model

Xcode re-indexes edited files on its own while the project is open, and on a
build (in the app or with `xcodebuild`); a local package's own store is
re-indexed by `swift build --build-tests` or a language server. The
plugin never builds. Staleness is decided per file by the server from the
index's own dates: a file is stale when it changed after the newest unit that
answers for it (`IndexQuerier.fileState`), whoever changed it, and stops being
stale as soon as a newer unit is written. The note names what re-indexes it:
Xcode when an Xcode store (`…/Index.noindex/DataStore`) holds a unit for it,
else the package's build (`IndexQuerier.rebuiltByPackageOnly`). A file whose
code for another platform no current unit holds, and whose `#if` lines test
what differs, is named too (`UnitTable.otherPlatformGaps`,
`IndexQuerier.otherPlatformFiles`).

- Every answer names the files it mentions that are stale (`Response.staleFiles`,
  formatted by `Dispatcher.staleNote`); `status` lists every stale file.
- `plan_rename` marks ranges in stale files red (`file_newer_than_unit`), and
  any range whose line no longer holds the old name red (`name_not_at_range`).
- `hooks/session-start.sh` prints a cheap whole-project note at the start of a
  session and, with `--subagent`, of each subagent: what the tools are for, and
  how many Swift files are newer than the store's newest write. For a subagent
  it must be the `SubagentStart` JSON, as Claude Code drops plain text there.
- Where it finds an index, `hooks/session-start.sh` leaves a mark: an empty
  folder `$TMPDIR/xcsym-reminders/<session>[.<subagent>]`. `hooks/pre-grep.sh`
  speaks only where that mark is, and removes it: one reminder for each session
  and subagent, none without an index.

Hooks **warn, never act** — no automatic builds. This is deliberate.

### DerivedData resolution

`DerivedDataLocator` (Swift) resolves in this order: an explicit
`indexStorePath` wins outright; a directory `projectPath` resolves to the
`.xcworkspace`/`.xcodeproj` inside it (workspace preferred; a bundle-less
directory, e.g. a SwiftPM package, keeps its own name); it then checks for
a custom `IDECustomDerivedDataLocation` from Xcode defaults (absolute, or relative
resolved against the folder holding the bundle, or a package folder itself) plus the default
`~/Library/Developer/Xcode/DerivedData/` root, and matches both
`<ProjectName>` and `<ProjectName>-*` containers under whichever root(s)
apply. Each candidate container is verified against its `info.plist`
`WorkspacePath` — provenance beats mtime, so a container whose
`WorkspacePath` doesn't match the project is refused even if it's the most
recently modified; a mismatch-only candidate set yields no match rather than
a wrong one. `WorkspacePath` comparisons resolve symlinks on both sides,
since Xcode records real paths. `hooks/session-start.sh` and
`bin/xcsym-doctor` mirror the same logic in bash so they can warn or
diagnose before any MCP call; both discover the project from the physical
CWD (BSD `find` does not descend into a symlinked starting directory), and
neither looks above the top folder of the git repository.

## Plugin packaging

- `.claude-plugin/plugin.json` — plugin manifest (name, version, description).
  A release writes its version there and into
  `service/Sources/xcsym/Version.swift`, which the server reports
  (`scripts/set-plugin-version.sh`); `ServerProcessTests` holds them equal.
  It also writes the program's SHA-256 into `launcher/xcsym.sha256`, the only
  download `launcher/run` starts. Never change that file by hand.
  The manifest's `mcpServers` registers the server; `${CLAUDE_PLUGIN_ROOT}` makes the path
  resolve wherever Claude Code installs the plugin. Not in a `.mcp.json` at the
  root: Claude Code also reads that as this repository's own list of servers,
  starts the server without a plugin around it, and reports that it failed.
- `hooks/hooks.json` — declares the `SessionStart`, `SubagentStart` and
  `PreToolUse` hooks. Claude Code has no Grep tool by default on macOS, so the
  last also listens for `grep`, `rg` and `git grep` in Bash, one `if` rule each.
- `skills/swift-symbols/SKILL.md` — the one skill. Its frontmatter
  `description` is what Claude scans to decide whether to load it; that is the
  load-bearing trigger, not the body. The body holds only what a tool's
  description or answer cannot say; prefer fixing the tool to adding text here.
- `commands/xcsym-status.md` — `/xcsym:status` slash command.

## Conventions

- Tools are exposed under the `mcp__xcsym__*` namespace (auto-prefixed by
  Claude Code from the server key) for a project-level
  install, or `mcp__plugin_xcsym_xcsym__*` (pattern
  `mcp__plugin_<plugin>_<server>__`) for a plugin/marketplace install.
- Always do `find_symbol` → get USR → `find_references`/`find_definition`/
  `find_overrides`/`find_conformances`. Name-based lookups are for
  disambiguation; USR-based lookups are the authoritative ones.
- Keep tool text formatting in `MCPServer.swift` (the `Dispatcher` enum).
  `RequestProcessor` and `Queries` should return structured data, not
  user-facing strings.
