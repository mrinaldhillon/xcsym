# Troubleshooting

If something's not working, **run the diagnostic first**:

```sh
xcsym-doctor
```

Claude Code puts the plugin's `bin/` on its shell's PATH, so ask Claude to run
it; in a checkout it is `./bin/xcsym-doctor`. It checks Xcode,
`libIndexStore.dylib`, `swiftc`, the cached binary, your
project's DerivedData, and index freshness — each line prints `OK` or
`FAIL` with a remediation hint. You can also pass `--project /path/to/Foo.xcodeproj`
to point at a specific project instead of auto-detecting from the current
directory.

The doctor looks only at Xcode's index under DerivedData, not at local
packages' stores or an [index that a language server
keeps](how-it-works.md#an-index-that-a-language-server-keeps). Where only a
kept index exists, as in a new worktree, it reports a failure while the tools answer.

If the doctor is green but Claude still isn't using the tools, check
`/plugin` and `/xcsym:status` in a Claude Code session to confirm the
MCP server is registered.

---

## "No Xcode index found for `<project>`."

The note at the start of a session says this when Xcode has no index of the
project and no language server keeps one. A tool then answers `No DerivedData
folder found for '<Project>' under …`.

**Fix:** open the project in Xcode and build it (Cmd+B). Or, if you
prefer command-line, run `/xcsym:setup` in Claude Code and it will
build each scheme with `xcodebuild` after confirming with you.

Once a build completes, `~/Library/Developer/Xcode/DerivedData/<Project>-*/Index.noindex/DataStore`
will exist and `xcsym` can read it. A [language server can also keep an
index](how-it-works.md#an-index-that-a-language-server-keeps) without Xcode.

## "N Swift file(s) newer than the index."

Expected if you've been editing. Answers name the files that changed after the
index last read them, and `status` lists them; the rest of the index stays
authoritative.

**Fix:** keep the project open in Xcode, or build; for a file only a local
package's own index holds, marked `(package's own index)`, run
`swift build --build-tests` in the package. [How it
works](how-it-works.md#freshness) says what else re-indexes a file.

## Tools don't appear in Claude Code

1. Run `/plugin` — `xcsym` should be listed. If it isn't,
   install it: `/plugin marketplace add mrinaldhillon/xcsym`, then
   `/plugin install xcsym@xcsym`.
2. If it's listed but the `mcp__plugin_xcsym_xcsym__*` tools are not present,
   the launcher couldn't resolve the Swift binary. Check:
   - `launcher/xcsym` exists and is executable, **or**
   - `service/.build/release/xcsym` exists (from-source build), **or**
   - A matching asset exists at
     <https://github.com/mrinaldhillon/xcsym/releases>.
3. As a fallback, run `/xcsym:setup` — it will rebuild from source if
   the binary is missing.

## Custom DerivedData location

Xcode stores a custom path in `IDECustomDerivedDataLocation`. The plugin
reads this preference automatically, so no configuration is needed.

If it's still not found, run `/xcsym:status` and it will report the
exact path it looked in.

## A function in the source is not found

The compiler leaves out of the index what is declared inside a function: a
nested function, a local variable. No name finds those; a word search does.

The index stores a function with its argument labels (`fetchUser(id:)`). Its
bare name (`fetchUser`) finds it whatever the labels, but the beginning of a
name (`fetch`) finds nothing. An Objective-C method is named by its selector
(`save:completion:`); the first part of a selector (`save`) does not find it.

## `find_conformances` shows no results for a Swift protocol

It finds conforming types through the requirements they implement, so a
protocol with no requirements has none found. A word search for the protocol's
name finds the declarations that name it.

## Install from source on a fresh machine

```sh
git clone https://github.com/mrinaldhillon/xcsym.git
cd xcsym
make build
./bin/xcsym-doctor             # confirm environment is ready
# Then in Claude Code:
/plugin marketplace add /absolute/path/to/xcsym
/plugin install xcsym@xcsym
```

## Still stuck

Open an [issue](https://github.com/mrinaldhillon/xcsym/issues/new/choose).
The bug-report template asks for the fields that diagnose most
problems — please include the full `xcsym-doctor` output.
