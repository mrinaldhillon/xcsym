---
name: setup
description: Set up xcsym for the current project. Checks the program, the Xcode project and its index, and builds the project if you agree.
allowed-tools:
  - Bash
  - Glob
  - Read
  - AskUserQuestion
  - mcp__xcsym__status
  - mcp__plugin_xcsym_xcsym__status
---

Set up xcsym for the project in the current folder. Ask before any `xcodebuild build`.

1. **Program.** If `${CLAUDE_PLUGIN_ROOT}/launcher/xcsym` is missing or not executable, run
   `${CLAUDE_PLUGIN_ROOT}/launcher/run </dev/null` once, which fetches it and exits. If that
   fails, offer `swift build -c release` in the folder of
   `${CLAUDE_PLUGIN_ROOT}/service/Package.swift`, then run the launcher again. Without a
   program, stop and say what is missing.
2. **Project and index.** Run `${CLAUDE_PLUGIN_ROOT}/bin/xcsym-doctor` and report the project,
   the index and its date, the files newer than it, and any failed check. If it finds no
   project, stop. For another project, pass `--project <path>`.
3. **Build.** Only when the index is missing or older than some files, or when asked. The
   doctor does not see an index a language server keeps: where it finds none, call `status` with
   the project's path first, and do not build for a missing index if it answers. Let the
   user choose first: build all schemes now, which can take minutes, or build in Xcode.
   - `xcodebuild -list`, with `-project` or `-workspace`, gives the schemes. Skip those that
     end in "Tests".
   - The first of `SUPPORTED_PLATFORMS` in `xcodebuild -showBuildSettings -scheme <scheme>`
     gives the destination: `generic/platform=` and `macOS`, `iOS Simulator`,
     `watchOS Simulator` or `tvOS Simulator`. Skip a scheme for another platform, and say so.
   - `xcodebuild build -scheme <scheme> -destination <destination> -quiet` for each. If one
     fails, stop, name it and show the last 20 lines.
4. **Try it.** Call xcsym's `status` tool with the project's path, and report the index's path
   and date. Right after a build the index may not be written yet: try once more.
