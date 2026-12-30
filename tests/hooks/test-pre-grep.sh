#!/usr/bin/env bash
# Regression tests for hooks/pre-grep.sh
#
# pre-grep.sh points Claude to the xcsym tools when it is about to search a
# project's Swift or Objective-C source for a symbol, and stays out of the way
# for everything else. The behavior this guards:
#   1. It speaks only when both hold: the search covers the project's Swift or
#      Objective-C files (a glob, a file type, a wildcard, or a Sources or Tests
#      folder), and what it looks for is a symbol by its form: a declaration
#      word with a name, or a name with capitals inside, alone or in a list.
#   2. A search inside a file already chosen, a filter on a pipe, a phrase, an
#      attribute, an import or a plain word produces NO output.
#   3. It reads the Grep tool's fields and, as Claude Code has no Grep tool by
#      default on macOS, the shell command of a grep, rg or git grep. For a
#      shell command it is told which of the three it was started for.
#   4. Input arrives as Claude Code delivers it: a JSON envelope on stdin with
#      the arguments under `tool_input`. Malformed or empty input is a silent
#      no-op, and the hook always exits 0, so the search is never blocked.
#   5. .h alone is NOT a signal (only .swift/.m/.mm are).
#
# Self-contained and deterministic: no filesystem or env state is read beyond
# what each case passes in.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="${SCRIPT_DIR}/../../hooks/pre-grep.sh"

PASS=0
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
ok()   { printf 'PASS: %s\n' "$1"; PASS=$((PASS + 1)); }

# run_env <tool_input_json>: wrap the Grep tool's arguments in the PreToolUse
# stdin envelope Claude Code sends.
run_env() {
    run_stdin "{\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"Grep\",\"tool_input\":$1}"
}

# run_shell <grep|rg|git-grep> <command>: the same for the Bash tool. The word
# is the argument hooks.json gives the hook for that command.
run_shell() {
    local json
    json=$(printf '%s' "$2" | python3 -I -c 'import json, sys; print(json.dumps(sys.stdin.read()))')
    run_stdin "{\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":$json}}" "$1"
}

# run_stdin <raw_payload> [argument]: deliver a raw payload on stdin.
run_stdin() {
    output=$(printf '%s' "$1" | bash "$HOOK" ${2:+"$2"} 2>&1)
    status=$?
}

# Assert the PreToolUse nudge was emitted.
assert_nudged() {
    local label="$1"
    [[ "$status" -eq 0 ]] || fail "$label: expected exit 0, got $status (output: '$output')"
    case "$output" in
        *'"hookEventName": "PreToolUse"'*) ;;
        *) fail "$label: expected PreToolUse JSON, got: '$output'" ;;
    esac
    case "$output" in
        *'additionalContext'*) ;;
        *) fail "$label: expected additionalContext in nudge, got: '$output'" ;;
    esac
    ok "$label"
}

# Assert the hook stayed silent (exit 0, no output).
assert_silent() {
    local label="$1"
    [[ "$status" -eq 0 ]] || fail "$label: expected exit 0, got $status (output: '$output')"
    [[ -z "$output" ]] || fail "$label: expected no output, got: '$output'"
    ok "$label"
}

# text: the note itself, out of the JSON.
text() {
    printf '%s' "$output" | plutil -extract hookSpecificOutput.additionalContext raw -o - - 2>/dev/null \
        || fail "the output is not valid JSON: '$output'"
}

# nudged <grep|rg|git-grep> <command> <names>: the note names these.
nudged() {
    run_shell "$1" "$2"
    assert_nudged "$2"
    case "$(text)" in *"($3)"*) ;; *) fail "$2: expected the note to name ($3), got: $(text)" ;; esac
}

# silent <grep|rg|git-grep> <command>
silent() {
    run_shell "$1" "$2"
    assert_silent "$2"
}

# ── A symbol, across the project's Swift → nudge ─────────────────────────────
nudged grep     "grep -rn 'func refresh' --include='*.swift' ." 'refresh'
nudged grep     'grep -rn "struct UnitTable" Sources' 'UnitTable'
nudged grep     'grep -rnE "(class|struct|actor)\\s+SessionStore\\b" --include=*.swift App' 'SessionStore'
nudged grep     'grep -rn "UnitReader" Packages/Core/Sources App' 'UnitReader'
nudged grep     'grep -rn "\\.fetchUser(" --include="*.swift" .' 'fetchUser'
nudged grep     'grep -n "UnitReader\\|UnitTable" Sources/Index/*.swift' 'UnitReader, UnitTable'
nudged grep     'cd /tmp/app && LC_ALL=C grep -rn -A 3 -e fetchUser --include=*.swift . 2>/dev/null | head -20' 'fetchUser'
nudged grep     'grep -rn "Session\\.current" Tests' 'Session.current'
nudged grep     'grep -rn "fetchUserWithID" --include="*.m" .' 'fetchUserWithID'
nudged grep     'grep -rn "public func remove\\|func remove(" Sources' 'remove'
nudged rg       "rg -n 'UnitReader|UnitTable|unitNames|reload' -g '*.swift' App Packages" 'UnitReader, UnitTable, unitNames'
nudged rg       'rg --type swift "extension SessionStore"' 'SessionStore'
nudged rg       'rg -tswift SessionStore' 'SessionStore'
nudged git-grep "git grep -n 'protocol Loading' -- '*.swift'" 'Loading'

run_env '{"pattern":"UnitReader","glob":"*.swift"}'
assert_nudged 'the Grep tool: a name, glob *.swift'
run_env '{"pattern":"func refresh","type":"swift"}'
assert_nudged 'the Grep tool: a declaration, type=swift'
run_env '{"pattern":"UnitReader","path":"Sources/App"}'
assert_nudged 'the Grep tool: a name in a Sources folder'
run_env '{"pattern":"fetchUser","glob":"*.mm"}'
assert_nudged 'the Grep tool: a name, glob *.mm (ObjC++)'
run_env '{"pattern":"UnitReader","glob":"*.{h,m,swift}"}'
assert_nudged 'the Grep tool: a brace list with Swift'
run_env '{"pattern":"UnitReader","glob":"*.swift,*.md"}'
assert_nudged 'the Grep tool: a list of globs with Swift'
run_env '{"pattern":"UnitReader","glob":"**/*.SWIFT"}'
assert_nudged 'the glob extension match is case-insensitive'

# ── What the note says ───────────────────────────────────────────────────────
# The index has no entries for files outside the Xcode build, so a word search
# still finds uses it misses (#9). The note must not promise "no false
# positives" or send Claude away from a word search.
run_shell grep 'grep -rn "UnitReader" Sources'
ctx=$(text)
case "$ctx" in *"no false positives"*|*"instead of"*) fail "the note overclaims the index: '$ctx'" ;; esac
case "$ctx" in
    *"before a rename, a deletion or a signature change, do both"*) ;;
    *) fail "the note does not say when a word search is also needed: '$ctx'" ;;
esac
case "$ctx" in *find_symbol*find_references*) ;; *) fail "the note does not name the tools: '$ctx'" ;; esac
# find_symbol lists the project's symbols only; find_references also takes the
# name of one of Apple's, such as TextField.
case "$ctx" in
    *"where the project declares it"*"the name of an Apple API"*) ;;
    *) fail "the note does not say which tool takes an Apple API: '$ctx'" ;;
esac
ok 'the note names the tools, and when a word search is also needed'

# ── Not a symbol → silent ────────────────────────────────────────────────────
silent grep 'grep -rn "TODO: SessionStore" --include=*.swift .'
silent grep 'grep -rn "could not be read" --include="*.swift" .'
silent grep 'grep -rn "@Test" Tests'
silent grep 'grep -rn "^import SwiftUI" --include=*.swift .'
silent grep 'grep -rn "refresh" --include=*.swift .'
silent grep 'grep -rnE "^\\s*(public |private )?(func|struct|enum) " Sources'
silent grep 'grep -rn "case .unavailable" Sources'
silent rg   "rg -n 'Session.swift' -g '*.swift' ."
silent rg   "rg --files -g '*.swift' UnitReader"

# ── Not the project's Swift → silent ─────────────────────────────────────────
silent grep 'grep -n "func refresh" Sources/Index/Queries.swift'
silent grep 'swift build 2>&1 | grep -E "UnitReader|Sources/.*\\.swift:[0-9]+: error"'
silent grep 'cat Sources/Index/Queries.swift | grep -n UnitReader'
silent grep 'grep -rn "UnitReader" docs README.md'
silent grep 'grep -rn "UnitReader" --include="*.md" Sources'
silent rg   "rg UnitReader -g '!*.swift'"
silent grep 'grep -rn "UnitReader" --include="*.h" .'
silent grep 'grep -v UnitReader Sources/*.swift'

# ── Each start answers for its own command ───────────────────────────────────
# One shell line can hold a grep and an rg; Claude Code then starts the hook for
# each, and Claude should read the note once.
silent rg   'grep -rn UnitReader Sources; rg TODO Sources'
nudged grep 'grep -rn UnitReader Sources; rg TODO Sources' 'UnitReader'
silent grep "echo 'grep -rn UnitReader Sources'"
silent grep "cat > notes.txt <<'END'
grep -rn UnitReader Sources
END"

# ── Here-documents ───────────────────────────────────────────────────────────
# Claude often runs a Python script from a here-document and searches after it.
# The script's text is no search; what follows it is read, however long it is.
nudged grep "python3 - <<'EOF'
print(\"don't grep -rn UnitTable Sources\")
EOF
grep -rn 'func refresh' Sources" 'refresh'
nudged grep "cat <<-ONE > a.txt; cat << \"TWO\" > b.txt
	it's one
	ONE
it's two
TWO
grep -rn UnitReader Sources" 'UnitReader'
nudged grep 'read -r a <<<"$line"; read -r b <<<word
grep -rn UnitReader Sources' 'UnitReader'
silent grep "python3 - <<'EOF'
subprocess.run('grep -rn UnitReader Sources')
EOF
grep -n TODO notes.txt"
silent grep "cat > search.sh <<'EOF'
grep -rn UnitReader Sources
EOF"
run_shell grep "python3 - <<'EOF'
$(printf 'print("a line of a long script")\n%.0s' {1..600})
EOF
grep -rn UnitReader Sources"
assert_nudged 'a search after a here-document of 19,000 characters'

run_env '{"pattern":"TODO"}'
assert_silent 'the Grep tool: free text'
run_env '{"pattern":"UnitReader","glob":"*.{md,json}","path":"Sources"}'
assert_silent 'the Grep tool: a brace list without Swift'
run_env '{"pattern":"UnitReader","glob":"*.ts"}'
assert_silent 'the Grep tool: a non-Swift glob'
run_env '{"pattern":"UnitReader","glob":"*.h"}'
assert_silent 'the Grep tool: a *.h glob'
run_env '{"pattern":"UnitReader","path":"Sources/App/View.swift"}'
assert_silent 'the Grep tool: one file already chosen'

# ── hooks.json starts it for each command ────────────────────────────────────
hooks="${SCRIPT_DIR}/../../hooks/hooks.json"
wired=$(python3 -I - "$hooks" <<'PY'
import json, sys
for group in json.load(open(sys.argv[1]))["hooks"]["PreToolUse"]:
    for hook in group["hooks"]:
        print(group["matcher"], hook.get("if", "-"), hook["command"].split('pre-grep.sh"')[1].strip() or "-", sep="|")
PY
)
[[ "$wired" == "Grep|-|-
Bash|Bash(grep *)|grep
Bash|Bash(rg *)|rg
Bash|Bash(git grep *)|git-grep" ]] || fail "hooks.json does not start the hook as expected: $wired"
ok 'hooks.json starts the hook for the Grep tool, grep, rg and git grep'

# ── Envelope contract ────────────────────────────────────────────────────────
# Arguments at the top level (no tool_input wrapper) are not what Claude Code
# sends; matching them would mask a broken envelope parse.
run_stdin '{"tool_name":"Grep","pattern":"UnitReader","glob":"*.swift"}'
assert_silent 'top-level args without the tool_input envelope are ignored'

# ── Malformed / empty input → silent no-op, never blocks ─────────────────────
run_stdin '{not valid json, Sources UnitReader *.swift'
assert_silent 'malformed JSON is a silent no-op'

run_stdin ''
assert_silent 'empty stdin input is a silent no-op'

printf '\nAll %d pre-grep hook checks passed.\n' "$PASS"
