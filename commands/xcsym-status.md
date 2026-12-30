---
name: status
description: Check how fresh Xcode's index is for the current project.
allowed-tools:
  - mcp__xcsym__status
  - mcp__plugin_xcsym_xcsym__status
  - Bash
  - Glob
---

Call xcsym's `status` tool with the `.xcworkspace`, or else the `.xcodeproj`, in the current
folder or one below it. Ask for the path if there is none.

Report in a few lines: the index's path, when it was last written, the files that changed since,
the files it has nothing for, and what brings it up to date, as the answer says. If there is no
index, suggest `/xcsym:setup`.
