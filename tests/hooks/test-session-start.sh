#!/usr/bin/env bash
# Regression tests for hooks/session-start.sh
#
# Guards issue #9 (the hook aborted with exit 1 and no output on projects with a
# bare *.xcodeproj and no standalone *.xcworkspace) and locks in the surrounding
# behavior the fix depends on:
#   1. find must skip the bundle-internal MyApp.xcodeproj/project.xcworkspace,
#      so PROJECT_NAME resolves to "MyApp", not "project".
#   2. the empty DerivedData glob must not trip `set -e`/pipefail before the
#      "no index found" guard can print and exit 0.
#   3. the trap backstop must force exit 0 even on an abnormal abort, while
#      still emitting a diagnostic line (so a broken freshness signal is visible
#      rather than silently absent).
#   + the standalone-.xcworkspace, parent-dir, current-index, and stale-file
#     branches the fix must not regress.
#
# Self-contained and deterministic: HOME and PATH are pinned per-case so no
# assertion depends on the developer's real DerivedData or Xcode preferences.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="${SCRIPT_DIR}/../../hooks/session-start.sh"

PASS=0
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
ok()   { printf 'PASS: %s\n' "$1"; PASS=$((PASS + 1)); }

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT

# A PATH shim whose `defaults` always reports "no custom DerivedData location",
# so DERIVED_DATA_BASE deterministically falls back to $HOME/Library/... and the
# tests never read (or depend on) the developer's real Xcode preferences.
SHIM="$root/shim"
mkdir -p "$SHIM"
cat > "$SHIM/defaults" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$SHIM/defaults"

# run_hook <project_dir> [home] [path]
# Runs the hook with HOME pinned into the sandbox and the shim ahead of PATH,
# capturing stdout+stderr into $output and the exit code into $status. No
# `set -e` toggling needed — errexit is off in this harness, so a non-zero hook
# exit just lands in $status instead of aborting the test.
run_hook() {
    local proj_dir="$1" home="${2:-$root/home}" path="${3:-$SHIM:$PATH}"
    mkdir -p "$home"
    output=$(CLAUDE_PROJECT_DIR="$proj_dir" HOME="$home" IOS_LSP_HOME="" PATH="$path" bash "$HOOK" 2>&1 </dev/null)
    status=$?
}

# run_subagent <project_dir> [home] [path] [cwd]
# Runs the hook as Claude Code does when a subagent starts: the option, and the
# event's JSON on standard input. Claude Code reads standard output alone, so
# standard error stays out of $output. $event and $text are the two fields it
# takes from the answer; both are empty when the answer is not JSON.
run_subagent() {
    local proj_dir="$1" home="${2:-$root/home}" path="${3:-$SHIM:$PATH}" cwd="${4:-$1}"
    mkdir -p "$home"
    output=$(printf '{"cwd": "%s", "agent_type": "Plan", "hook_event_name": "SubagentStart"}' "$cwd" |
        CLAUDE_PROJECT_DIR="$proj_dir" HOME="$home" PATH="$path" bash "$HOOK" --subagent 2>/dev/null)
    status=$?
    event=$(printf '%s' "$output" | plutil -extract hookSpecificOutput.hookEventName raw -o - - 2>/dev/null) || event=""
    text=$(printf '%s' "$output" | plutil -extract hookSpecificOutput.additionalContext raw -o - - 2>/dev/null) || text=""
}

# ── Case 1: bare .xcodeproj — issue #9, both root causes ─────────────────────
# A bundle-internal project.xcworkspace and no standalone workspace. Asserting
# the "No Xcode index found for Foo" string proves BOTH fixes: the name resolved
# to "Foo" (not "project"), AND control reached the no-index guard past the
# empty `ls ... || true` glob without `set -e` aborting first.
p1="$root/case1/Foo"
mkdir -p "$p1/Foo.xcodeproj/project.xcworkspace"
run_hook "$p1"
[[ "$status" -eq 0 ]] || fail "case1: expected exit 0, got $status (output: '$output')"
case "$output" in
    *"No Xcode index found for Foo"*) ;;
    *) fail "case1: expected 'No Xcode index found for Foo', got: '$output'" ;;
esac
case "$output" in
    *"for project"*) fail "case1: PROJECT_NAME wrongly resolved to 'project': '$output'" ;;
esac
ok 'bare .xcodeproj resolves to "Foo" and reaches the no-index guard (exit 0)'

# ── Case 2: standalone .xcworkspace must NOT be excluded ──────────────────────
# The fix added `! -path "*.xcodeproj/*"` to the workspace find. Confirm a real
# top-level Bar.xcworkspace (the CocoaPods/SPM layout) is still selected even
# when a sibling .xcodeproj bundle is present — i.e. the exclusion is not
# over-broad.
p2="$root/case2/Bar"
mkdir -p "$p2/Bar.xcworkspace"
mkdir -p "$p2/Bar.xcodeproj/project.xcworkspace"
run_hook "$p2"
[[ "$status" -eq 0 ]] || fail "case2: expected exit 0, got $status (output: '$output')"
case "$output" in
    *"for Bar"*) ;;
    *) fail "case2: standalone .xcworkspace should resolve to 'Bar', got: '$output'" ;;
esac
ok 'standalone .xcworkspace still selected → "Bar" (exclusion not over-broad)'

# ── Case 3: project located one level up from CWD ────────────────────────────
# find_project also searches dirname(CWD). Run from a Sources/ subdir and expect
# the parent's Baz.xcodeproj to be found.
p3="$root/case3/Baz"
mkdir -p "$p3/Baz.xcodeproj/project.xcworkspace" "$p3/Sources"
run_hook "$p3/Sources"
[[ "$status" -eq 0 ]] || fail "case3: expected exit 0, got $status (output: '$output')"
case "$output" in
    *"for Baz"*) ;;
    *) fail "case3: project one level up should resolve to 'Baz', got: '$output'" ;;
esac
ok 'project one level up from CWD → "Baz"'

# ── Case 4: trap backstop fires on an abnormal abort ─────────────────────────
# Shim `sed` to fail; under set -e/pipefail the project-name pipeline aborts
# the script mid-stream. The trap must still force exit 0 AND emit its
# diagnostic, rather than vanishing silently.
BROKEN="$root/broken"
mkdir -p "$BROKEN"
cat > "$BROKEN/sed" <<'EOF'
#!/usr/bin/env bash
exit 3
EOF
chmod +x "$BROKEN/sed"
p4="$root/case4/Qux"
mkdir -p "$p4/Qux.xcodeproj/project.xcworkspace"
run_hook "$p4" "$root/home" "$BROKEN:$SHIM:$PATH"
[[ "$status" -eq 0 ]] || fail "case4: trap must force exit 0 on abnormal abort, got $status (output: '$output')"
case "$output" in
    *"exited unexpectedly"*) ;;
    *) fail "case4: expected trap diagnostic on abort, got: '$output'" ;;
esac
ok 'trap backstop forces exit 0 and emits a diagnostic on abnormal abort'

# ── Case 5: populated index, no newer sources → "current" branch ─────────────
home5="$root/home5"
p5="$root/case5/Cur"
mkdir -p "$p5/Cur.xcodeproj/project.xcworkspace"
mkdir -p "$home5/Library/Developer/Xcode/DerivedData/Cur-abc123/Index.noindex/DataStore"
run_hook "$p5" "$home5"
[[ "$status" -eq 0 ]] || fail "case5: expected exit 0, got $status (output: '$output')"
case "$output" in
    *"Index for Cur: no Swift file is newer than its last write"*) ;;
    *) fail "case5: expected 'Index for Cur: no Swift file is newer …', got: '$output'" ;;
esac
ok 'populated index with no newer sources → "Index is current"'

# ── Case 5b: frozen root, fresh nested write → "current" ─────────────────────
# The regression case, and the one the other fixtures cannot catch: cases 6/7
# backdate a DataStore with NO subdirectories, so the freshness reference
# degenerates to the root and old and new code agree. Here the root is frozen at
# 2000 (as a real store's root is, forever) while v5/units carries the actual
# last write, with a source file dated in between. Reading the root alone counts
# that source as newer and cries stale on a current index — which is exactly what
# shipped. Expect "Index is current".
home5b="$root/home5b"
p5b="$root/case5b/Frozen"
ds5b="$home5b/Library/Developer/Xcode/DerivedData/Frozen-abc/Index.noindex/DataStore"
mkdir -p "$p5b/Frozen.xcodeproj/project.xcworkspace" "$ds5b/v5/units"
: > "$p5b/Mine.swift"
touch -t 201001010000 "$p5b/Mine.swift"   # newer than the root, older than units
touch -t 200001010000 "$ds5b"             # frozen root, stamped AFTER mkdir bumped it
run_hook "$p5b" "$home5b"
[[ "$status" -eq 0 ]] || fail "case5b: expected exit 0, got $status (output: '$output')"
case "$output" in
    *"Index for Frozen: no Swift file is newer than its last write"*) ;;
    *) fail "case5b: root-mtime regression — expected 'Index for Frozen: no Swift file is newer …', got: '$output'" ;;
esac
ok 'frozen store root with a fresh nested write reads as current, not stale'

# ── Case 6: stale index → count + ellipsis truncation (>5 files) ─────────────
home6="$root/home6"
p6="$root/case6/Stale"
ds6="$home6/Library/Developer/Xcode/DerivedData/Stale-xyz/Index.noindex/DataStore"
mkdir -p "$p6/Stale.xcodeproj/project.xcworkspace" "$ds6"
touch -t 200001010000 "$ds6"             # backdate the index so sources count as newer
for i in 1 2 3 4 5 6 7; do : > "$p6/File$i.swift"; done
run_hook "$p6" "$home6"
[[ "$status" -eq 0 ]] || fail "case6: expected exit 0, got $status (output: '$output')"
case "$output" in
    *"7 Swift file(s) newer than the index for Stale"*) ;;
    *) fail "case6: expected stale count of 7 for Stale, got: '$output'" ;;
esac
case "$output" in
    *", ..."*) ;;
    *) fail "case6: expected ', ...' ellipsis when >5 files are stale, got: '$output'" ;;
esac
ok 'stale index reports count and truncates the file list with ellipsis'
# Every session and subagent pays for this text. What re-indexes a file stands in
# each answer that names the file.
case "$output" in
    *'swift build'*|*xcodebuild*) fail "case6: the note repeats what the answers say, got: '$output'" ;;
    *"An answer names each such file, and what re-indexes it"*) ;;
    *) fail "case6: expected the note to say that the answers name such files, got: '$output'" ;;
esac
(( $(wc -w <<< "$output") <= 70 )) || fail "case6: the note is $(wc -w <<< "$output") words long"
ok 'stale note leaves what re-indexes a file to the answers'

# ── Case 7: vendored dependency trees must be pruned ─────────────────────────
# SPM checkouts under .build (and Pods/node_modules) are not the user's code and
# are not what "build in Xcode" would refresh, so counting them is both noise and
# — at ~35k files on a real monorepo — the dominant cost of this hook. Only the
# first-party file may be counted.
home7="$root/home7"
p7="$root/case7/Pruned"
ds7="$home7/Library/Developer/Xcode/DerivedData/Pruned-xyz/Index.noindex/DataStore"
mkdir -p "$p7/Pruned.xcodeproj/project.xcworkspace" "$ds7"
mkdir -p "$p7/.build/checkouts/grdb/Sources" "$p7/Pods/Alamofire" "$p7/node_modules/pkg"
touch -t 200001010000 "$ds7"             # backdate the index so sources count as newer
: > "$p7/Mine.swift"
: > "$p7/.build/checkouts/grdb/Sources/Vendored.swift"
: > "$p7/Pods/Alamofire/Vendored.swift"
: > "$p7/node_modules/pkg/Vendored.swift"
run_hook "$p7" "$home7"
[[ "$status" -eq 0 ]] || fail "case7: expected exit 0, got $status (output: '$output')"
case "$output" in
    *"1 Swift file(s) newer than the index for Pruned"*) ;;
    *) fail "case7: expected exactly 1 stale file (vendored trees pruned), got: '$output'" ;;
esac
case "$output" in
    *Vendored.swift*) fail "case7: vendored file leaked into the stale list: '$output'" ;;
esac
ok 'vendored trees (.build/Pods/node_modules) are pruned from the stale scan'

# ── Case 8: relative custom DerivedData location + unhashed container ────────
# IDECustomDerivedDataLocation can be relative ("DerivedData"), resolved by
# Xcode against the project/workspace's directory, and the resulting
# container is named exactly "<ProjectName>" (no hash suffix).
SHIM8="$root/shim8"
mkdir -p "$SHIM8"
cat > "$SHIM8/defaults" <<'EOF'
#!/usr/bin/env bash
echo "DerivedData"
exit 0
EOF
chmod +x "$SHIM8/defaults"

p8="$root/case8/Handled"
mkdir -p "$p8/Handled.xcworkspace"
ds8="$p8/DerivedData/Handled/Index.noindex/DataStore"
mkdir -p "$ds8"
cat > "$p8/DerivedData/Handled/info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>WorkspacePath</key><string>${p8}/Handled.xcworkspace</string></dict></plist>
EOF
run_hook "$p8" "$root/home8" "$SHIM8:$SHIM:$PATH"
[[ "$status" -eq 0 ]] || fail "case8: expected exit 0, got $status (output: '$output')"
case "$output" in
    *"Index for Handled: no Swift file is newer than its last write"*) ;;
    *) fail "case8: expected 'Index for Handled: no Swift file is newer …', got: '$output'" ;;
esac
ok 'relative custom DerivedData location resolves to the unhashed container'

# ── Case 9: WorkspacePath provenance beats newest-mtime ──────────────────────
# A newer, wrong-provenance container in the default base must not shadow the
# correct (but older-mtime) container found via the relative custom location.
SHIM9="$SHIM8"

p9="$root/case9/Prov"
mkdir -p "$p9/Prov.xcworkspace"
home9="$root/home9"

# Right container: relative custom base, correct WorkspacePath, FRESH DataStore.
ds9_right="$p9/DerivedData/Prov/Index.noindex/DataStore"
mkdir -p "$ds9_right"
cat > "$p9/DerivedData/Prov/info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>WorkspacePath</key><string>${p9}/Prov.xcworkspace</string></dict></plist>
EOF

# Wrong container: default base, mismatching WorkspacePath, BACKDATED DataStore,
# but a NEWER directory mtime than the right container so a pure-mtime pick
# would choose it in error.
ds9_wrong_dir="$home9/Library/Developer/Xcode/DerivedData/Prov-otherhash"
ds9_wrong="$ds9_wrong_dir/Index.noindex/DataStore"
mkdir -p "$ds9_wrong"
cat > "$ds9_wrong_dir/info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>WorkspacePath</key><string>/some/other/Other.xcworkspace</string></dict></plist>
EOF
touch -t 200001010000 "$ds9_wrong"
touch "$ds9_wrong_dir"   # newer directory mtime than the right container

# A source file newer than the wrong (backdated) store but older than the
# right (fresh) store — proves the correct container was actually used.
touch -t 201001010000 "$p9/F.swift"

run_hook "$p9" "$home9" "$SHIM9:$SHIM:$PATH"
[[ "$status" -eq 0 ]] || fail "case9: expected exit 0, got $status (output: '$output')"
case "$output" in
    *"Index for Prov: no Swift file is newer than its last write"*) ;;
    *) fail "case9: expected 'Index for Prov: no Swift file is newer …' (provenance must beat mtime), got: '$output'" ;;
esac
ok 'WorkspacePath provenance selects the correct container over a newer-mtime mismatch'

# ── Case 10: a sibling repo's project must not be adopted ─────────────────────
# Running from a non-Xcode repo that sits next to an Xcode repo (~/dev/tool next
# to ~/dev/App/App.xcodeproj) must stay silent; otherwise the hook counts this
# repo's sources against the sibling's index and reports a bogus stale count.
home10="$root/home10"
ds10="$home10/Library/Developer/Xcode/DerivedData/Sib-xyz/Index.noindex/DataStore"
mkdir -p "$root/case10/Sib/Sib.xcodeproj/project.xcworkspace" "$root/case10/tool" "$ds10"
touch -t 200001010000 "$ds10"
: > "$root/case10/tool/Unrelated.swift"
run_hook "$root/case10/tool" "$home10"
[[ "$status" -eq 0 ]] || fail "case10: expected exit 0, got $status (output: '$output')"
[[ -z "$output" ]] || fail "case10: sibling repo's project must not be adopted, got: '$output'"
ok "a sibling directory's project is not adopted"

# ── Case 11: project in the parent → scan the project root, not just CWD ──────
# From App/Sources, a stale file elsewhere in App/ is still stale for App's index.
home11="$root/home11"
p11="$root/case11/Up"
ds11="$home11/Library/Developer/Xcode/DerivedData/Up-xyz/Index.noindex/DataStore"
mkdir -p "$p11/Up.xcodeproj/project.xcworkspace" "$p11/Sources" "$p11/Tests" "$ds11"
touch -t 200001010000 "$ds11"
: > "$p11/Tests/OutsideCwd.swift"
run_hook "$p11/Sources" "$home11"
[[ "$status" -eq 0 ]] || fail "case11: expected exit 0, got $status (output: '$output')"
case "$output" in
    *"1 Swift file(s) newer than the index for Up"*OutsideCwd.swift*) ;;
    *) fail "case11: expected stale scan rooted at the project dir, got: '$output'" ;;
esac
ok 'project found in the parent → stale scan covers the whole project root'

# write_owner <derived_data_folder> <workspace_path>: Xcode's info.plist record.
write_owner() {
    plutil -create xml1 "$1/info.plist"
    plutil -insert WorkspacePath -string "$2" "$1/info.plist"
}

# ── Case 12: symlinked CWD + worktrees sharing a name → this checkout's folder ─
# The other checkout's folder is newer; recency alone would pick it. Run via a
# symlink to the project dir, since Xcode records the real path. (Ported from
# upstream c19bc1d.)
home12="$root/home12"
dd12="$home12/Library/Developer/Xcode/DerivedData"
p12="$root/case12/Wt"
mkdir -p "$p12/Wt.xcodeproj/project.xcworkspace" \
         "$dd12/Wt-mine/Index.noindex/DataStore" "$dd12/Wt-other/Index.noindex/DataStore"
ln -s "$p12" "$root/case12/link"
write_owner "$dd12/Wt-mine" "$(cd -P "$p12" && pwd -P)/Wt.xcodeproj"
write_owner "$dd12/Wt-other" "$root/case12/Wt.worktree/Wt.xcodeproj"
touch -t 200001010000 "$dd12/Wt-mine/Index.noindex/DataStore" "$dd12/Wt-mine"
touch -t 200101010000 "$dd12/Wt-other/Index.noindex/DataStore"
run_hook "$root/case12/link" "$home12"
[[ "$status" -eq 0 ]] || fail "case12: expected exit 0, got $status (output: '$output')"
case "$output" in
    *"Index for Wt: "*"(2000-01-01"*) ;;
    *) fail "case12: expected this checkout's index (written 2000-01-01), got: '$output'" ;;
esac
ok "symlinked CWD: the same-named DerivedData folder whose WorkspacePath matches wins"

# ── Case 13: only another checkout's folder exists → no index, not its index ──
home13="$root/home13"
dd13="$home13/Library/Developer/Xcode/DerivedData"
p13="$root/case13/Wt"
mkdir -p "$p13/Wt.xcodeproj/project.xcworkspace" "$dd13/Wt-other/Index.noindex/DataStore"
write_owner "$dd13/Wt-other" "$root/case13/Wt.worktree/Wt.xcodeproj"
run_hook "$p13" "$home13"
[[ "$status" -eq 0 ]] || fail "case13: expected exit 0, got $status (output: '$output')"
case "$output" in
    *"No Xcode index found for Wt"*) ;;
    *) fail "case13: another checkout's index must not be used, got: '$output'" ;;
esac
ok "a DerivedData folder owned by another checkout is never used"

# ── Case 15: the mark for the search hook ────────────────────────────────────
# hooks/pre-grep.sh speaks once for each session and subagent, where there is an
# index. This hook knows both, and leaves an empty folder named after the
# session, or the session and the subagent. It writes nothing else.
t15="$root/tmp15"; mkdir -p "$t15"
start15() { # <project> <home> <JSON> [--subagent]
    output=$(printf '%s' "$3" | TMPDIR="$t15" CLAUDE_PROJECT_DIR="$1" HOME="$2" PATH="$SHIM:$PATH" bash "$HOOK" ${4:+"$4"} 2>&1)
    status=$?
    [[ "$status" -eq 0 ]] || fail "case15: expected exit 0, got $status"
    marks=$(cd "$t15" && find . -mindepth 2 | sort | tr '\n' ' ')
}
start15 "$p5" "$home5" '{"session_id":"s-1","source":"startup"}'
[[ "$marks" == "./xcsym-reminders/s-1 " ]] || fail "case15: expected a mark for the session, got: '$marks'"
start15 "$p5" "$home5" '{"session_id":"s-1","agent_id":"a1"}' --subagent
[[ "$marks" == "./xcsym-reminders/s-1 ./xcsym-reminders/s-1.a1 " ]] || fail "case15: expected a mark for the subagent, got: '$marks'"
start15 "$p1" "$root/home" '{"session_id":"s-1","source":"compact"}'
[[ "$marks" == "./xcsym-reminders/s-1.a1 " ]] || fail "case15: expected no mark without an index, got: '$marks'"
start15 "$p5" "$home5" '{"session_id":"../../s-2"}'
[[ "$marks" == "./xcsym-reminders/s-1.a1 " && ! -e "$root/s-2" ]] || fail "case15: used an id that is a path: '$marks'"
rm -rf "$t15"; mkdir -p "$t15"
start15 "$p5" "$home5" ''
[[ -z "$marks" ]] || fail "case15: expected no mark without a session, got: '$marks'"
ok 'the hook marks each session and subagent that has an index, and nothing else'

# ── Case 14: the note's wording ──────────────────────────────────────────────
# No branch may name tools "xcsym_*" (no tool has that prefix), call the index
# "current" from one mtime comparison, or say a build in Xcode is needed (Xcode
# re-indexes on its own while the project is open) (#9).
for c in 1 5 6; do
    case "$c" in
        1) run_hook "$p1" ;;
        5) run_hook "$p5" "$home5" ;;
        6) run_hook "$p6" "$home6" ;;
    esac
    case "$output" in
        *"xcsym_"*|*"Index is current"*|*"Build in Xcode"*)
            fail "case14: note from case $c uses retired wording: '$output'" ;;
    esac
done
case "$output" in
    *"local package's tests"*) fail "case14: still says a local package's tests are not indexed: '$output'" ;;
esac
ok 'no note says "xcsym_*", "Index is current" or "Build in Xcode"'

# ── Case 16: the note says first what the tools are for ───────────────────────
# Without an index the tools have no answer, so that note sends nobody to them.
for c in 5 6; do
    case "$c" in
        5) run_hook "$p5" "$home5" ;;
        6) run_hook "$p6" "$home6" ;;
    esac
    case "$output" in
        "[xcsym] The xcsym MCP tools answer from Xcode's index where a Swift or Objective-C symbol is declared (find_symbol) and who uses it (find_references, with its usr). "*) ;;
        *) fail "case16: the note from case $c does not start with what the tools are for: '$output'" ;;
    esac
done
run_hook "$p1"
case "$output" in
    *find_symbol*) fail "case16: sends the reader to tools that have no index: '$output'" ;;
    *"No Xcode index found for Foo"*"the xcsym MCP tools"*) ;;
    *) fail "case16: the no-index note does not say which tools need one: '$output'" ;;
esac
ok 'the note says first what the tools are for'

# ── Case 17: a subagent gets the same text, as JSON ───────────────────────────
# Claude Code drops plain text printed at SubagentStart.
home17="$root/home17"
p17="$root/case17/Quote"
ds17="$home17/Library/Developer/Xcode/DerivedData/Quote-xyz/Index.noindex/DataStore"
mkdir -p "$p17/Quote.xcodeproj/project.xcworkspace" "$ds17"
touch -t 200001010000 "$ds17"
: > "$p17/A \"quoted\" back\\slash é.swift"
for c in 1 5 6 17; do
    case "$c" in
        1) args=("$p1" "$root/home") ;;
        5) args=("$p5" "$home5") ;;
        6) args=("$p6" "$home6") ;;
        17) args=("$p17" "$home17") ;;
    esac
    run_hook "${args[@]}"
    plain="$output"
    run_subagent "${args[@]}"
    [[ "$status" -eq 0 ]] || fail "case17: expected exit 0 for case $c, got $status"
    [[ "$event" == SubagentStart ]] || fail "case17: case $c is not JSON for SubagentStart: '$output'"
    [[ -n "$text" && "$text" == "$plain" ]] || fail "case17: case $c differs from the plain note:
  plain: '$plain'
  JSON:  '$text'"
done
case "$text" in
    *'A "quoted" back\slash é.swift'*) ;;
    *) fail "case17: the file name did not survive: '$text'" ;;
esac
ok 'a subagent gets the same text as JSON, also with a quote and a backslash in a file name'

run_subagent "$p4" "$root/home" "$BROKEN:$SHIM:$PATH"
[[ "$status" -eq 0 ]] || fail "case17: trap must force exit 0, got $status"
case "$event:$text" in
    SubagentStart:*"exited unexpectedly"*) ;;
    *) fail "case17: the diagnostic on an abort is not JSON: '$output'" ;;
esac
ok 'the diagnostic on an abnormal abort is JSON for a subagent too'

run_subagent "$root/case10/tool" "$home10"
[[ "$status" -eq 0 && -z "$output" ]] || fail "case17: expected silence without a project, got $status: '$output'"
ok 'a subagent gets nothing where there is no Xcode project'

# ── Case 18: an agent in a git worktree is told about that worktree's index ───
# CLAUDE_PROJECT_DIR stays the folder the session started in; the input's `cwd`
# is the worktree. The session here started in a subfolder of the repository.
home18="$root/home18"
dd18="$home18/Library/Developer/Xcode/DerivedData"
repo18="$root/case18/repo"
tree18="$repo18/.claude/worktrees/agent-1"
mkdir -p "$repo18/ios/Tree.xcodeproj/project.xcworkspace" "$repo18/ios/Sources/Deep" \
         "$dd18/Tree-main/Index.noindex/DataStore" "$dd18/Tree-worktree/Index.noindex/DataStore"
: > "$repo18/ios/Tree.xcodeproj/project.pbxproj"
: > "$repo18/ios/Sources/Deep/.keep"
(
    export HOME="$home18" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
    cd "$repo18" && git init -q && git add ios &&
        git -c user.name=test -c user.email=test@example.invalid commit -q -m start &&
        git worktree add -q "$tree18" -b agent-1
) >/dev/null 2>&1 || fail "case18: could not make the worktree"
write_owner "$dd18/Tree-main" "$(cd -P "$repo18" && pwd -P)/ios/Tree.xcodeproj"
write_owner "$dd18/Tree-worktree" "$(cd -P "$tree18" && pwd -P)/ios/Tree.xcodeproj"
touch -t 200001010000 "$dd18/Tree-main/Index.noindex/DataStore"
touch -t 200101010000 "$dd18/Tree-worktree/Index.noindex/DataStore"

expect18() { # <cwd> <date of the index expected> <what>
    run_subagent "$repo18/ios" "$home18" "$SHIM:$PATH" "$1"
    case "$text" in
        *"Index for Tree: "*"($2"*) ;;
        *) fail "case18: $3: expected the index written $2, got: '$output'" ;;
    esac
}
expect18 "$tree18" 2001-01-01 "agent at the worktree's root"
expect18 "$tree18/ios/Sources/Deep" 2001-01-01 "agent deep in the worktree"
expect18 "$repo18/ios" 2000-01-01 "agent in the session's folder"
expect18 "$repo18/ios/Sources/Deep" 2000-01-01 "agent deep in the session's checkout"
expect18 "$root" 2000-01-01 "agent outside the repository"
ok "a subagent in a git worktree is told about that worktree's index"

# ── Case 20: nothing above the repository is the project ──────────────────────
# A workspace beside the repository, in the folder that holds all checkouts, is
# not the project of a session at the repository's top.
home20="$root/home20"
mkdir -p "$root/case20/Other.xcworkspace" "$root/case20/tool/.git" "$root/case20/tool/Sources" \
         "$home20/Library/Developer/Xcode/DerivedData/Other-abc/Index.noindex/DataStore"
run_hook "$root/case20/tool" "$home20"
[[ "$status" -eq 0 && -z "$output" ]] || fail "case20: took the workspace above the repository: '$output'"
ok "a workspace above the repository's top folder is not the project"

# ── Case 21: a package that Xcode opened by its folder ────────────────────────
# Xcode names the DerivedData folder after the package's folder and records that
# folder. A package it never opened has no index, and gets no note: that is the
# ordinary state of a package.
home21="$root/home21"
p21="$(cd -P "$root" && pwd -P)/case21/MyKit"
dd21="$home21/Library/Developer/Xcode/DerivedData/MyKit-abc"
mkdir -p "$p21/Sources"
: > "$p21/Package.swift"
run_hook "$p21" "$home21"
[[ "$status" -eq 0 && -z "$output" ]] || fail "case21: expected silence for a package without an index, got: '$output'"
mkdir -p "$dd21/Index.noindex/DataStore"
write_owner "$dd21" "$p21"
run_hook "$p21" "$home21"
case "$output" in
    *"Index for MyKit: no Swift file is newer"*) ;;
    *) fail "case21: expected the note for the package's index, got: '$output'" ;;
esac
: > "$p21/Sources/New.swift"
touch -t 200001010000 "$dd21/Index.noindex/DataStore"
run_hook "$p21" "$home21"
case "$output" in
    *"2 Swift file(s) newer than the index for MyKit"*) ;;
    *) fail "case21: expected the package's own files counted, got: '$output'" ;;
esac
ok 'a package opened in Xcode gets the note, one never opened does not'

# ── Case 22: another checkout inside the project is not the project ───────────
# Claude Code puts its worktrees in .claude/worktrees. A clone or a worktree has a
# .git of its own; so has a submodule, whose files are the project's.
home22="$root/home22"
p22="$root/case22/Outer"
ds22="$home22/Library/Developer/Xcode/DerivedData/Outer-abc/Index.noindex/DataStore"
tree22="$p22/.claude/worktrees/one"
mkdir -p "$p22/Outer.xcodeproj/project.xcworkspace" "$p22/.git" "$ds22" "$tree22/Sources" "$p22/clone/.git" "$p22/Vendored"
: > "$p22/clone/.git/HEAD"
printf 'gitdir: %s/.git/worktrees/one\n' "$p22" > "$tree22/.git"
printf 'gitdir: ../.git/modules/Vendored\n' > "$p22/Vendored/.git"
: > "$p22/Mine.swift"; : > "$p22/Vendored/Part.swift"
: > "$tree22/Sources/Copy.swift"; : > "$p22/clone/Other.swift"
touch -t 200001010000 "$ds22"
run_hook "$p22" "$home22"
case "$output" in
    *"2 Swift file(s) newer than the index for Outer"*) ;;
    *) fail "case22: expected the project's own two files counted, got: '$output'" ;;
esac
case "$output" in
    *Copy.swift*|*Other.swift*) fail "case22: named a file of another checkout: '$output'" ;;
esac
doctor=$(HOME="$home22" PATH="$SHIM:$PATH" bash "${SCRIPT_DIR}/../../bin/xcsym-doctor" --project "$p22/Outer.xcodeproj" 2>&1)
case "$doctor" in
    *"2 Swift file(s) newer than the index."*) ;;
    *) fail "case22: expected the doctor to count the same two files, got: '$doctor'" ;;
esac
ok 'a clone or a worktree inside the project is not counted, a submodule is, also by the doctor'

# ── Case 23: a folder in no repository that holds the project's repositories ──
# There a folder with a .git of its own is a part of the project, not another
# checkout of it.
home23="$root/home23"
p23="$root/case23/Outer"
ds23="$home23/Library/Developer/Xcode/DerivedData/Outer-abc/Index.noindex/DataStore"
mkdir -p "$p23/Outer.xcworkspace" "$p23/Kit/.git" "$ds23"
: > "$p23/Kit/.git/HEAD"; : > "$p23/Kit/Part.swift"
touch -t 200001010000 "$ds23"
run_hook "$p23" "$home23"
case "$output" in
    *"1 Swift file(s) newer than the index for Outer"*"Part.swift"*) ;;
    *) fail "case23: expected the file of the repository inside counted, got: '$output'" ;;
esac
doctor=$(HOME="$home23" PATH="$SHIM:$PATH" bash "${SCRIPT_DIR}/../../bin/xcsym-doctor" --project "$p23/Outer.xcworkspace" 2>&1)
case "$doctor" in
    *"1 Swift file(s) newer than the index."*) ;;
    *) fail "case23: expected the doctor to count the same file, got: '$doctor'" ;;
esac
ok 'in a folder that is in no repository, the files of repositories inside it are counted'

# ── Case 24: an index that a language server keeps (KeptIndex.swift) ──────────
# It counts beside Xcode's, and alone where Xcode has none.
home24="$root/home24"
p24="$(cd -P "$root" && pwd -P)/case24/Kept"
kept24="$home24/Library/Application Support/ios-dev-tools/lsp/Kept-1-iphone"
ds24="$home24/Library/Developer/Xcode/DerivedData/Kept-abc/Index.noindex/DataStore"
mkdir -p "$p24/Kept.xcodeproj" "$kept24/index-store/v5/units" "$ds24"
: > "$p24/Part.swift"
touch -t 200001010000 "$ds24"
touch -t 200101010000 "$p24/Part.swift"
state24() {
    printf '{"format": %s, "project": "%s", "indexStorePath": "%s", "owed": {}}' "$1" "$2" "$kept24/index-store" > "$kept24/state.json"
}
state24 1 "$p24/Kept.xcodeproj"
doctor24() {
    doctor=$(HOME="$home24" PATH="$SHIM:$PATH" IOS_LSP_HOME="" bash "${SCRIPT_DIR}/../../bin/xcsym-doctor" --project "$p24/Kept.xcodeproj" 2>&1)
}
run_hook "$p24" "$home24"
case "$output" in
    *"no Swift file is newer"*) ;;
    *) fail "case24: expected the kept index's last write to count, got: '$output'" ;;
esac
doctor24
case "$doctor" in
    *"$ds24"*"$kept24/index-store"*"No Swift files newer than the index."*) ;;
    *) fail "case24: expected the doctor to name both indexes and count by the newest, got: '$doctor'" ;;
esac
rm -r "$home24/Library/Developer"
doctor24
case "$doctor" in
    *"No DerivedData"*) fail "case24: the doctor failed where the kept index does alone: '$doctor'" ;;
    *"$kept24/index-store"*"No Swift files newer than the index."*) ;;
    *) fail "case24: expected the doctor to do with the kept index alone, got: '$doctor'" ;;
esac
run_hook "$p24" "$home24"
case "$output" in
    *"no Swift file is newer"*) ;;
    *) fail "case24: expected the kept index to do without one of Xcode's, got: '$output'" ;;
esac
for other in "2 $p24/Kept.xcodeproj" "1 $p24/Elsewhere/Kept.xcodeproj"; do
    state24 "${other%% *}" "${other#* }"
    run_hook "$p24" "$home24"
    case "$output" in
        *"No Xcode index found for Kept"*) ;;
        *) fail "case24: used a state of another format or project ($other): '$output'" ;;
    esac
    doctor24
    case "$doctor" in
        *"No DerivedData folder for 'Kept'"*) ;;
        *) fail "case24: the doctor used a state of another format or project ($other): '$doctor'" ;;
    esac
done
ok 'an index kept by a language server counts, beside one of Xcode or alone, also for the doctor'

# ── Case 19: the plugin registers both starts ─────────────────────────────────
HOOKS_JSON="${SCRIPT_DIR}/../../hooks/hooks.json"
command_of() { plutil -extract "hooks.$1.0.hooks.0.command" raw -o - "$HOOKS_JSON" 2>/dev/null; }
case "$(command_of SessionStart)" in
    *'/hooks/session-start.sh"') ;;
    *) fail "case19: SessionStart does not run the hook in plain text" ;;
esac
case "$(command_of SubagentStart)" in
    *'/hooks/session-start.sh" --subagent') ;;
    *) fail "case19: SubagentStart does not run the hook with --subagent" ;;
esac
ok 'hooks.json runs the note at both starts'

printf '\nAll %d session-start hook checks passed.\n' "$PASS"
