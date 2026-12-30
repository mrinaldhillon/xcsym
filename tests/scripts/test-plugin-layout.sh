#!/usr/bin/env bash
# Checks that the files the plugin ships find each other.
#
# Claude Code puts everything in a plugin's bin/ on the PATH of its shell, so
# bin/ holds only what is meant as a command (xcsym-doctor). The launcher, which
# would be a command named `run`, and the program it fetches are in launcher/.
#   1. every path the manifest, a hook, a command or the skill names is there;
#   2. the launcher finds, links or fetches the program, in launcher/ alone:
#      the plugin's own version of it, started only with the checksum the
#      plugin names (launcher/xcsym.sha256);
#   3. the doctor looks for the program where the launcher puts it, and passes
#      a healthy app project.
#
# No network: a PATH shim stands in for curl.
#
# Usage: tests/scripts/test-plugin-layout.sh

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

PASS=0
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
ok()   { printf 'PASS: %s\n' "$1"; PASS=$((PASS + 1)); }

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT

# ── 1: what the shipped files name ───────────────────────────────────────────
# The program itself is not in the repository; the launcher puts it there.
named=$(cd "$ROOT" && grep -h -o -E '\$\{CLAUDE_PLUGIN_ROOT\}/[A-Za-z0-9._/-]+' \
    .claude-plugin/plugin.json hooks/hooks.json commands/*.md skills/*/SKILL.md | sed 's#^[^/]*/##' | sort -u)
[[ -n "$named" ]] || fail "found no path in the shipped files"
while IFS= read -r path; do
    [[ "$path" == launcher/xcsym ]] && continue
    [[ -f "$ROOT/$path" ]] || fail "a shipped file names $path, which is not there"
done <<< "$named"
server=$(plutil -extract mcpServers.xcsym.command raw -o - "$ROOT/.claude-plugin/plugin.json" 2>/dev/null) ||
    fail "plugin.json does not say how to start the server"
[[ -x "$ROOT/${server#*/}" ]] || fail "plugin.json starts $server, which is not executable"
ok "every path the shipped files name is there: $(printf '%s' "$named" | tr '\n' ' ')"

# At the root it is also this repository's own list of servers: Claude Code then
# starts the server without a plugin around it, and reports that it failed.
[[ ! -e "$ROOT/.mcp.json" ]] || fail "the server is declared in plugin.json; .mcp.json must not stand at the root"
ok 'the server is declared in plugin.json alone'

commands=$(cd "$ROOT" && git ls-files bin | tr '\n' ' ')
[[ "$commands" == "bin/xcsym-doctor " ]] || fail "bin/ is on Claude's PATH and should hold xcsym-doctor alone, has: $commands"
ok 'bin/ holds xcsym-doctor alone'

# ── 2: the launcher ──────────────────────────────────────────────────────────
# program <file> <word>: a stand-in for the server that says which one it is.
program() {
    mkdir -p "$(dirname "$1")"
    printf '#!/usr/bin/env bash\necho "%s $*"\n' "$2" > "$1"
    chmod +x "$1"
}
checksum() { shasum -a 256 "$1" | cut -d' ' -f1; }
# plugin <name>: a copy of the shipped scripts, without a program. The checksum
# it names is that of the stand-in the shim below hands out.
plugin() {
    mkdir -p "$root/$1"
    (cd "$ROOT" && git ls-files -co --exclude-standard bin launcher .claude-plugin) | while IFS= read -r f; do
        mkdir -p "$root/$1/$(dirname "$f")"
        [[ -e "$ROOT/$f" ]] && cp "$ROOT/$f" "$root/$1/$f"
    done
    checksum "$root/asset" > "$root/$1/launcher/xcsym.sha256"
    printf '%s' "$root/$1"
}
shim="$root/shim"
program "$root/asset" fetched
mkdir -p "$shim"
cat > "$shim/curl" <<SHIM
#!/usr/bin/env bash
while [[ \$# -gt 0 ]]; do [[ "\$1" == -o ]] && out="\$2"; url="\$1"; shift; done
echo "\$url" >> "$root/urls"
cp "$root/asset" "\$out"
SHIM
chmod +x "$shim/curl"
# launch <plugin>: started as Claude Code starts it, by the path in plugin.json.
launch() {
    CLAUDE_PLUGIN_ROOT="$1" PATH="$shim:$PATH" "$1/${server#*/}" --flag </dev/null 2>/dev/null
}

p=$(plugin fetch)
[[ "$(launch "$p")" == "fetched --flag" ]] || fail "the launcher did not fetch and start the program"
[[ -x "$p/launcher/xcsym" ]] || fail "the fetched program is not at launcher/xcsym"
[[ "$(ls "$p/bin")" == xcsym-doctor ]] || fail "the launcher left something in bin/: $(ls "$p/bin")"
[[ "$(ls "$p/launcher" | tr '\n' ' ')" == "run xcsym xcsym.sha256 " ]] || fail "the launcher left something behind: $(ls "$p/launcher")"
[[ "$(launch "$p")" == "fetched --flag" && "$(wc -l < "$root/urls" | tr -d ' ')" == 1 ]] || fail "the second start fetched again"
ok 'the launcher fetches the program once, into launcher/'

version=$(plutil -extract version raw -o - "$ROOT/.claude-plugin/plugin.json")
[[ "$(cat "$root/urls")" == "https://github.com/mrinaldhillon/xcsym/releases/download/v$version/xcsym" ]] ||
    fail "the launcher did not ask for the plugin's own version, $version: $(cat "$root/urls")"
ok "the launcher fetches the plugin's own version"

[[ "$(cat "$ROOT/launcher/xcsym.sha256" 2>/dev/null)" =~ ^[0-9a-f]{64}$ ]] || fail "launcher/xcsym.sha256 does not hold one SHA-256 checksum"
ok 'the plugin names the checksum of its program'

# A release replaced on GitHub, or a download cut short: another file than the
# one this version of the plugin was released with.
p=$(plugin other)
checksum "$root/shim/curl" > "$p/launcher/xcsym.sha256"
out=$(CLAUDE_PLUGIN_ROOT="$p" PATH="$shim:$PATH" "$p/${server#*/}" --flag </dev/null 2>&1) && fail "the launcher started a program with another checksum: $out"
case "$out" in *"fetched --flag"*) fail "the launcher ran a program with another checksum" ;; esac
case "$out" in *"$(checksum "$root/asset")"*) ;; *) fail "the launcher does not say which checksum it got: $out" ;; esac
[[ "$(ls "$p/launcher" | tr '\n' ' ')" == "run xcsym.sha256 " ]] || fail "the launcher kept the refused file: $(ls "$p/launcher")"
ok 'the launcher does not start a program with another checksum'

p=$(plugin source)
program "$p/service/.build/release/xcsym" built
[[ "$(launch "$p")" == "built --flag" ]] || fail "the launcher did not take the build in the checkout"
[[ -L "$p/launcher/xcsym" ]] || fail "the build is not linked at launcher/xcsym"
ok 'the launcher links a build in the checkout'

p=$(plugin override)
program "$root/mine" mine
[[ "$(XCSYM_BINARY="$root/mine" launch "$p")" == "mine --flag" ]] || fail "XCSYM_BINARY does not win"
ok 'XCSYM_BINARY wins'

# Without CLAUDE_PLUGIN_ROOT the launcher finds the plugin from its own place.
p=$(plugin alone)
out=$(env -u CLAUDE_PLUGIN_ROOT PATH="$shim:$PATH" "$p/${server#*/}" --flag </dev/null 2>/dev/null)
[[ "$out" == "fetched --flag" && -x "$p/launcher/xcsym" ]] || fail "the launcher does not find its plugin by itself"
ok 'the launcher finds its plugin without CLAUDE_PLUGIN_ROOT'

# ── 3: the doctor ────────────────────────────────────────────────────────────
doctor() { env -u CLAUDE_PLUGIN_ROOT bash "$1/bin/xcsym-doctor" 2>&1 | sed -E 's/\x1b\[[0-9;]*m//g'; }
p="$root/fetch"
case "$(doctor "$p")" in *"OK ]"*"$p/launcher/xcsym"*) ;; *) fail "the doctor does not see the program the launcher fetched" ;; esac
case "$(doctor "$(plugin none)")" in *"No xcsym binary yet"*) ;; *) fail "the doctor does not say that the program is missing" ;; esac
ok 'the doctor looks where the launcher puts the program'

# An app project as Xcode leaves it after a build: its container is in the
# default place, names the project, and holds an index newer than the source.
home="$(cd "$root" && pwd -P)/home"
app="$home/App/App.xcodeproj"
container="$home/Library/Developer/Xcode/DerivedData/App-abc"
mkdir -p "$app" "$container/Index.noindex/DataStore/v5/units"
echo 'let one = 1' > "$home/App/One.swift"
touch -t 202001010000 "$home/App/One.swift"
touch "$container/Index.noindex/DataStore/v5/units/One.o"
plutil -create xml1 "$container/info.plist"
plutil -insert WorkspacePath -string "$app" "$container/info.plist"
out=$(env -u CLAUDE_PLUGIN_ROOT HOME="$home" bash "$p/bin/xcsym-doctor" --project "$app" 2>&1)
status=$?
[[ "$status" == 0 ]] || fail "the doctor fails a healthy app project: $out"
ok 'the doctor passes a healthy app project'

printf '\nAll %d plugin-layout checks passed.\n' "$PASS"
