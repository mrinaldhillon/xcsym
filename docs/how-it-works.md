# How it works

This page explains the mental model behind `xcsym`: what the
index is, how freshness works, and why the tools prefer USRs over
symbol names.

## The index is not the plugin

Every time you build a project in Xcode, SourceKit (Apple's compiler
infrastructure) writes a full semantic index of your project to disk
under:

```
~/Library/Developer/Xcode/DerivedData/<Project>-<hash>/Index.noindex/DataStore/
```

That index already knows the difference between a class, a variable, and
a string literal. It understands Swift-specific semantics that textual
tools can't — protocol witnesses, extensions, `@objc` bridging,
overrides, conformances.

`xcsym` does not build anything and does not maintain its own
index. It **reads** Xcode's index using Apple's official
[`indexstore-db`](https://github.com/swiftlang/indexstore-db) library —
the same library SourceKit-LSP uses.

The upside: queries are sub-millisecond after the first one in a session
and match exactly what Xcode knows. The downside: if you haven't built
the project recently, the index is stale.

## Which units answer

The index is made of *units*: one per compilation of a source file. A store
keeps every unit it was given — one per platform variant and target a file
was compiled for (simulator, device, macOS), and older ones beside newer
ones — and IndexStoreDB answers from every unit it has loaded. Left alone,
an edited file answers twice, once at its stale lines, and a file that was
moved away keeps answering at a path that no longer exists.

So `xcsym` chooses the units that answer. It reads each unit's main file,
module, output file and write time (indexstore-db's `IndexStore` library),
and per main file and module registers every unit at least as new as the
source; when none is, the newest; for a source that no longer exists, none.
Units without a main file (modules, precompiled headers) always answer. The
database is opened with only those units registered.

Before each query it checks the store's unit directory and the sources, and
registers, drops or re-imports the units that changed, so units Xcode writes
while a session runs are seen at the next query. One loss is accepted: code
under `#if` that only one variant compiles is missing when that variant's
unit predates the file's last edit. It is named instead of hidden (see
[Code for another platform](#code-for-another-platform)).

## Freshness

Xcode re-indexes edited files on its own while the project is open, and on
a build, in the app or with `xcodebuild` (which writes the same store,
following the same DerivedData location). A local package's own index is
re-indexed by `swift build --build-tests` in the package, or by a language
server (sourcekit-lsp): when it starts, and while it runs, for each file its
client tells it has changed. Until then, the
index holds a file's older lines. `xcsym` never builds; it says which
files are behind, and what re-indexes each.

A file can also be current and lack a use: it was read before the symbol it
uses was declared. `find_references` and `plan_rename` therefore read the source
of the files that the index read before it knew the symbol, and name the places
where it has no symbol of that name.

**Per file, from the index's own dates.** A file is *stale* when it changed
after the newest unit that answers for it. That holds whoever changed the
file (Claude, you, a `git checkout`), and clears as soon as Xcode writes a
newer unit, with nothing to reset between sessions.

- Every answer names the stale files it mentions:

  > ⚠️  Changed since the index last read them: UserService.swift. Their
  > lines in this answer may be off until Xcode re-indexes them (on its own
  > while the project is open, or on a build in Xcode or with xcodebuild).

  For a file only a package's own index holds (its tests, in a project
  whose Xcode scheme does not build them), the note says instead: "until
  a language server or `swift build --build-tests` in that package updates
  its index". `status` marks
  those files `(package's own index)`.

- `status` lists every stale file the index answers for.
- `plan_rename` marks a range red when its file is stale
  (`file_newer_than_unit`) or when the old name no longer stands at its line
  and column (`name_not_at_range`). A row the compiler generated where the
  name is not written (a macro expansion, an implied call) is left out. A
  green range always had the old name read at it. A name that is also stored
  data is yellow at its declaration (`name_is_stored`).
- One hook prints a cheap whole-project note at the start of a session
  (`SessionStart`) and of each subagent (`SubagentStart`): what the tools are
  for, and how many Swift files are newer than the store's newest write.

**Warn, never act.** The plugin does not trigger builds on your behalf.

## Clones and worktrees

Each checkout is its own project to the index. A session answers from the
index of the project it resolved (`CLAUDE_PROJECT_DIR`, or the `projectPath`
passed): that checkout's DerivedData store and its local packages' stores.

- A session started in a git worktree uses that worktree's own index once
  Xcode (or sourcekit-lsp, for a package) has indexed it; until then it says
  no index was found. It never borrows another checkout's index, because a
  DerivedData folder records the workspace it belongs to.
- A session started at the clone's root answers about the root's files, its
  branch and lines, even while it edits a worktree, nested under the root or
  not. `blast_radius` on a file in another checkout says so; pass that
  checkout's `projectPath` to ask its own index.

## The lookup database

IndexStoreDB builds a lookup database (LMDB) from each store, under
`xcsym-db-<hash of the store's full path><readable tail>/v13/` in the
per-user temporary folder (`NSTemporaryDirectory()`, `/var/folders/…/T/`;
on macOS it does not follow a changed `TMPDIR`), or in `XCSYM_DB_DIR`
when that is set.
The hash keeps clones and worktrees of one project apart: their package
stores all end in `.build/index-build/<triple>/debug/index/store`. Each
server process works in a folder of its own, `p<pid>-<random>`, named after
its operating-system process ID, so two sessions' servers never write to one
database. When a server shuts down (Claude Code closes its input, or it gets
SIGINT or SIGTERM), it closes its databases and IndexStoreDB moves each to
`saved`. The next server takes `saved` over and imports only the units that
changed, instead of building it again from the whole store: on the audited
project, a start went from about 5–7 s to 0.8 s. Folders of processes that
are no longer running are removed by IndexStoreDB at the next open. Which
units answer is decided anew by every process, so a saved database never
answers from a unit the current one did not choose.

## What the index does not cover

Xcode indexes what its schemes build. A Swift file outside every target it
builds has no unit: a local package's test targets, which run only under
`swift test`, are the common case. Answers cannot include uses in those
files, so `xcsym` says where they are:

- `status` lists the Swift files under the project with no unit, by
  directory.
- An answer whose name also appears in such files names them, for example
  "Uses may be missing: 'Reading' also appears in 11 Swift files the index
  has no unit for: …". A word search finds the uses there.
- `plan_rename` adds the `uses_outside_index` warning, and `blast_radius`
  says its dependents and covering tests may be missing.

### Code for another platform

A file can have a current unit for one platform and only older ones for
another: a package indexed for the Mac, then edited, then indexed for the
iPhone (a language server can do this), or an app's simulator
unit older than its device one. The older units are dropped, so code under
`#if` that only the other platform compiles is missing from answers, while
the file reads as current.

`xcsym` names such a file when a dropped platform differs from every
current one in what the file's `#if` and `#elseif` lines test: `os(…)` and
`canImport(…)` the system, `targetEnvironment(…)` simulator or device,
`arch(…)` the CPU (the `arm64e` variants count as `arm64`). A file branching
only on `os(macOS)` loses nothing when an older simulator unit is dropped
beside a current device one; a file testing `targetEnvironment(simulator)`
does. Only the project's own sources are named, not files Xcode generates
into DerivedData.

- `status` lists them: "Files whose code for another platform the index has
  not read since they changed".
- An answer whose name appears in one says "Uses may be missing: 'X' also
  appears in 1 Swift file whose code for another platform (under #if) the
  index has not read since it changed: …". A word search finds the uses.
- `plan_rename` adds the `uses_outside_index` warning.

The project's files come from `git ls-files` (tracked and unignored), or a
walk that skips hidden and vendored trees and follows no links to folders:
outside a git checkout, and in a folder that the checkout around it ignores.

**A local package's own stores are read too.** A package keeps index stores
of its own under `.build`: sourcekit-lsp's background index
(`.build/index-build/…/index/store`) and `swift build`'s. Its test targets
are indexed there. With a project root known (`projectPath`, or the
DerivedData folder's `WorkspacePath`), `xcsym` reads every such store
beside Xcode's, and applies the unit rule above across all of them: per
source file and module, the units at least as new as the file answer
whichever store holds them, so one store's older unit never answers beside
another's current one. `status` names each store it read. Xcode and SwiftPM
give the same symbol IDs (USRs) for the same module, so answers merge
(measured on the audited project: 9,463 of 9,473 symbols agree; the rest are
code that changed between the two builds).

**An index that a language server keeps is read too.** The
[swift-language-server](https://github.com/mrinaldhillon/ios-dev-tools/blob/main/docs/swift-language-server.md)
plugin can keep an index of an Xcode project up to date, app targets included,
whether or not Xcode is open. `xcsym` finds it by the project's folder, through
the `state.json` in `~/Library/Application Support/ios-dev-tools/lsp/` (or
`IOS_LSP_HOME`), and only reads: it starts no program and writes nothing there.

- It is one more store under the unit rule above. Of a file's numbered entries
  there (`Old.o`, `Old~1.o`) only the one written last counts: the others can hold
  old text and still be newer than the file.
- Where Xcode has no index of the project, as in a new worktree, it answers alone.
- While the language server runs, an answer waits for the files it still has to
  read, 3 seconds at most: usually some 0.2 to 0.4 after an edit. A file not read
  by then is named as changed, and not waited for again until it changes.
- `status` names it, and says whether a language server keeps it now.

## DerivedData resolution

Finding the right `Index.noindex/DataStore` from a project path:

1. If the caller passed `indexStorePath` explicitly, use it.
2. A directory `projectPath` resolves to the `.xcworkspace` (preferred)
   or `.xcodeproj` inside it.
3. Scan Xcode's `IDECustomDerivedDataLocation`, if set, and the default
   `~/Library/Developer/Xcode/DerivedData/`. A relative custom location
   resolves, as Xcode and `xcodebuild` do, against the folder holding the
   `.xcworkspace` or `.xcodeproj`, or against a package folder itself when
   the project is a package opened without one, and holds
   an unhashed `<ProjectName>` folder; other locations hold hashed
   `<ProjectName>-*` folders. Both forms are matched.
4. Check each candidate's `info.plist` `WorkspacePath`, with symlinks
   resolved. A folder recorded for this project wins over a newer one
   recorded for another checkout (worktrees and clones share a project
   name). A folder with no record is used only if no folder matches.
   If every folder belongs to another checkout, nothing is returned
   rather than another checkout's index.
5. Among the remaining folders, pick the most recently modified.

## USR-first lookups

A USR (Unified Symbol Resolution identifier) is a string that uniquely
identifies a symbol across the whole index. Think of it like an email
address for a Swift symbol: `s:9CanaryApp11UserServiceC9fetchUser2idSSSgSS_tF`
is the USR of `UserService.fetchUser(id:)`.

Most tools in this plugin take a USR:

```
find_symbol("UserService")
    ↓ returns candidate USRs + kinds
find_references(usr: "s:...")
find_definition(usr: "s:...")
find_overrides(usr: "s:...")
find_conformances(usr: "s:...")
```

The tools' descriptions and the skill ask Claude for this two-step: `find_symbol` first for
disambiguation (if more than one `UserService` exists), then the
USR-based tool. This matters because name-based lookups can be
ambiguous — two unrelated modules might both define `User`. USR-based
lookups can't.

## Why `grep` loses

The pitch in the README shows numbers ("up to 70% fewer files to
read"). The mechanism behind those numbers:

- **`grep` returns textual matches.** "User" matches `UserService`,
  `CurrentUser`, `userID`, `"user"` in a string literal, `// user`
  in a comment, and `User` in a completely unrelated module. You
  then have to read each file to figure out which hits are real.
- **`xcsym` returns symbol occurrences.** Each result is a
  `(file, line, column, role, USR)` tuple, where `role` tells you
  whether this is a definition, call, read, write, or override.
  Claude reads ±10 lines around each occurrence, not the whole file.

The plugin's hot path is sub-millisecond because `indexstore-db` keeps
the index memory-mapped after the first read. The first query in a
session pays a ~1–5 s warm-up to open the store; every subsequent query
is essentially free.

## What the index does NOT have

- **Live edits** — SourceKit writes the index during build. Edits you
  haven't built yet are invisible. (That's why the freshness hooks
  exist.)
- **SwiftPM packages you haven't built from their own root** — if your
  project is a workspace that references a package, make sure you've
  built *the workspace scheme* so the package's sources get indexed
  into the same DataStore.
- **Platforms you haven't built for** — if your project builds for iOS
  but you ran `swift build` from the command line (which targets
  macOS), the symbols for iOS-only code paths won't be in the index.
- **Generated code that `xcodebuild` doesn't see** — tools like SwiftGen
  and Sourcery must run before the build so their output is on disk
  when SourceKit indexes.

## Further reading

- [`apple/indexstore-db`](https://github.com/swiftlang/indexstore-db) —
  the query library this plugin wraps.
- Apple's blog post on
  [the Swift symbol graph](https://www.swift.org/documentation/articles/symbol-graph.html)
  — the conceptual foundation for how SourceKit models symbols.
- [Tools reference](tools-reference.md) — what each MCP tool does,
  signature, and example responses.
