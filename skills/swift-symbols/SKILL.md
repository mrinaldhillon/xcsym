---
name: swift-symbols
description: How to read Xcode's symbol index for Swift and Objective-C with the xcsym tools, and what it leaves out. Use before renaming a symbol, changing a signature, deleting code as unused, or planning a Swift refactor, and to find who uses a symbol or what a file affects.
---

# Reading an answer

- When `find_symbol` gives several symbols, pick by type and module, or ask.
- `find_references` on a method leaves out the calls made through its overrides, or through
  the implementations of a protocol's requirement. `find_overrides` gives the USR of each.
- No answer does not mean no use. The index holds nothing for a comment, a string, a branch
  of `#if` that was not compiled, or a file in no target.

# Before a rename, a signature change or a deletion

1. `find_overrides` gives every symbol that has to change together. One that the project does
   not declare is the SDK's or a dependency's: the name or signature has to stay.
2. `find_references` for each of those USRs.
3. Search the old name as a whole word over the Swift and Objective-C sources, for what the
   index leaves out.
4. For a rename, `plan_rename` does steps 1 and 2 in one call. Read every place that is not
   green, and its reasons, before editing.
5. Edit, then build and run the covering tests, which `blast_radius` names. Search the old
   name once more, and report every place it still stands.

`@objc` names, string selectors, `Codable` keys and persisted names are read outside the
compiler: a rename can build and still break them. Name any you find, and keep the old name
for stored data (a raw value, a coding key).
