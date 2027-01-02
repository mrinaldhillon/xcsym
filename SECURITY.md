# Security Policy

## Supported versions

Only the latest released version of `xcsym` receives fixes. Check
the [releases page](https://github.com/mrinaldhillon/xcsym/releases)
for the current version.

## Reporting a vulnerability

Please **do not put the details of a security report in a public GitHub issue**.

Prefer [GitHub's private vulnerability reporting](https://github.com/mrinaldhillon/xcsym/security/advisories/new)
for this repository. If that's unavailable to you, open an issue that says only
that you have a security report, with no details of it, and the maintainer will
arrange a private way to send them.

Expected response: acknowledgement within 7 days, triage within 14 days.
If the finding is confirmed, coordinated disclosure is preferred — a fix
will be released before public details are published.

## Scope

`xcsym` is a local-only MCP plugin. It:

- Reads index stores: Xcode's under `DerivedData/`, local packages' own under
  their `.build/`, and one a language server keeps, found through
  `~/Library/Application Support/ios-dev-tools/lsp/` (or `IOS_LSP_HOME`).
- Reads the project's source files.
- Writes its lookup databases to the per-user temporary folder (or
  `XCSYM_DB_DIR`), and its hooks leave marks in `$TMPDIR`.
- Downloads the release binary of its own version from GitHub on first use,
  starts it only if its SHA-256 is the one that version was released with
  (`launcher/xcsym.sha256`), and caches it under the plugin directory.
- Speaks MCP over stdio to the Claude Code CLI.

The plugin does not collect, transmit, or store any personal data or
telemetry. The only outbound network request is to `github.com` for the
binary download.

Reports of particular interest:

- Path traversal or unsanitized shell invocation in the launcher
  (`launcher/run`) or hooks (`hooks/*.sh`).
- Binary download integrity — the launcher starting another file than the
  one its version was released with.
- Any way the plugin could be induced to read or write files other than those
  above and its own directory.
- Prompt injection via index contents that would cause the MCP server to
  return attacker-controlled output.

Out of scope:

- Bugs in `indexstore-db`, `swift-sdk`, or Xcode itself — please report
  those upstream.
- Denial-of-service from malformed local inputs that require local
  filesystem access to trigger.
