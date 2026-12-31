#!/usr/bin/env bash
# xcsym: session-start hook, for a session (SessionStart) and, with --subagent,
# for each subagent (SubagentStart)
#
# If a .xcodeproj / .xcworkspace lives in the current working directory, or
# Xcode has opened the package there, check the project's index freshness and
# emit a short note so Claude knows whether to trust the answers. (Per-file
# staleness is decided by the server from the index's own unit dates; this note
# is the cheap whole-project view.)
#
# The note is worded as facts. Claude Code's documentation warns that text which
# reads like system instructions can be taken for a prompt injection:
# https://code.claude.com/docs/en/hooks#add-context-for-claude
#
# Where there is an index it also leaves a mark for hooks/pre-grep.sh, which
# speaks once for each mark: an empty folder in the temporary folder, named after
# the session, or the session and the subagent.
#
# It also says in one sentence what the tools are for. The server's instructions
# (MCPServer.swift) say more, but reach a subagent only after its first tool
# call, and in a session they do less alone: in six trial sessions each, Claude
# made 21 calls of these tools with the sentence, and 10 without it (Claude Code
# 2.1.358, 2026-12-30).
#
# Exit 0 always — a missing index is informative, not fatal.

set -euo pipefail

SUBAGENT=no
if [[ "${1:-}" == "--subagent" ]]; then SUBAGENT=yes; fi

# emit <text>...: the hook's one answer. Claude Code adds plain text to a
# session, but drops it at SubagentStart, where it takes only this JSON. Escaped
# in bash itself, so that the trap below can use it when a tool is missing. A
# control character (possible in a file name) becomes a space.
emit() {
    local text="$*"
    if [[ "$SUBAGENT" == no ]]; then
        printf '%s\n' "$text"
        return 0
    fi
    text=${text//\\/\\\\}
    text=${text//\"/\\\"}
    text=${text//[[:cntrl:]]/ }
    printf '{"hookSpecificOutput": {"hookEventName": "SubagentStart", "additionalContext": "%s"}}\n' "$text"
}

# Backstop the "Exit 0 always" contract: even if a future edit introduces a
# `set -e` landmine, this hook must never return non-zero (a missing index is
# informative, not fatal). But don't vanish silently — on an abnormal abort
# (a missing core util, a future set -e trap)
# the freshness note never prints, and a silent success looks identical to "all
# clear." Emit one diagnostic line so the user knows the freshness signal is
# unreliable rather than absent-by-success, then still exit 0.
trap 'rc=$?; if [[ $rc -ne 0 ]]; then emit "[xcsym] session-start hook exited unexpectedly (code $rc); skipping freshness note — xcsym MCP tool results may be stale."; fi; exit 0' EXIT

CWD="${CLAUDE_PROJECT_DIR:-$(pwd)}"

# In a git worktree of the same repository, take that checkout: its index is its
# own. CLAUDE_PROJECT_DIR stays the folder the session started in; the `cwd` of
# the event's JSON, on standard input, is where the agent works. The folder
# keeps its place in the repository, so an agent deep in the worktree, or a
# session started in a subfolder, still finds the project.
INPUT=""
if [[ ! -t 0 ]]; then INPUT=$(cat 2>/dev/null || true); fi
input_field() { printf '%s' "$INPUT" | plutil -extract "$1" raw -o - - 2>/dev/null || true; }
AGENT_DIR=""
MARK=""
if [[ -n "$INPUT" ]]; then
    AGENT_DIR=$(input_field cwd)
    MARK=$(input_field session_id)
    if [[ "$SUBAGENT" == yes ]]; then MARK="$MARK.$(input_field agent_id)"; fi
fi
# The mark of an earlier start of this session (it was resumed, or compacted)
# goes first: the index can be gone since.
if [[ "$MARK" =~ ^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)?$ ]]; then
    MARK="${TMPDIR:-/tmp}/xcsym-reminders/$MARK"
    rmdir "$MARK" 2>/dev/null || true
else
    MARK=""
fi
if [[ -d "$AGENT_DIR" && "$AGENT_DIR" != "$CWD" ]]; then
    in_git() { git -C "$1" rev-parse --path-format=absolute "$2" 2>/dev/null || true; }
    REPOSITORY=$(in_git "$CWD" --git-common-dir)
    if [[ -n "$REPOSITORY" && "$(in_git "$AGENT_DIR" --git-common-dir)" == "$REPOSITORY" ]]; then
        CWD="$(in_git "$AGENT_DIR" --show-toplevel)/$(in_git "$CWD" --show-prefix)"
        CWD="${CWD%/}"
    fi
fi

# ── Find the nearest .xcodeproj or .xcworkspace ──────────────────────────────

# physical <path>: resolve symlinks in the directory part. find does not descend
# into a symlinked starting point, and Xcode records real paths in info.plist.
physical() {
    local dir
    if dir=$(cd -P "$(dirname "$1")" 2>/dev/null && pwd -P); then
        printf '%s/%s' "${dir%/}" "$(basename "$1")"
    else
        printf '%s' "$1"
    fi
}

# Discovery and the stale scan use the physical path.
SEARCH_DIR=$(cd -P "$CWD" 2>/dev/null && pwd -P) || SEARCH_DIR="$CWD"

find_project() {
    # Prefer .xcworkspace over .xcodeproj. CWD is searched two levels deep
    # (repo/App/App.xcodeproj); the parent only one level, so a project
    # bundle directly in it means CWD is inside that project, while a project
    # inside a sibling directory (~/dev/OtherApp/OtherApp.xcodeproj) is
    # someone else's and must not be adopted. Nor is one above the top of the
    # git repository: that folder holds other checkouts. (.git is a file in a
    # worktree.)
    local dir depth ws proj
    for dir in "$SEARCH_DIR" "$(dirname "$SEARCH_DIR")"; do
        if [[ "$dir" == "$SEARCH_DIR" ]]; then
            depth=2
        else
            depth=1
            if [[ -e "$SEARCH_DIR/.git" ]]; then break; fi
        fi
        # Exclude the auto-generated workspace nested inside a *.xcodeproj
        # bundle, otherwise PROJECT_NAME resolves to "project" on bare projects.
        ws=$(find "$dir" -maxdepth "$depth" -name "*.xcworkspace" ! -path "*/Pods/*" ! -path "*/.git/*" ! -path "*.xcodeproj/*" 2>/dev/null | head -1)
        if [[ -n "$ws" ]]; then echo "$ws"; return 0; fi
        proj=$(find "$dir" -maxdepth "$depth" -name "*.xcodeproj" ! -path "*/.git/*" 2>/dev/null | head -1)
        if [[ -n "$proj" ]]; then echo "$proj"; return 0; fi
    done
    return 1
}

PROJECT=$(find_project 2>/dev/null || true)
PROJECT_DIR=$(dirname "$PROJECT")

# Xcode also opens a package by its folder, and names its index after that.
IS_PACKAGE=no
if [[ -z "$PROJECT" && -f "$SEARCH_DIR/Package.swift" ]]; then
    IS_PACKAGE=yes
    PROJECT="$SEARCH_DIR"
    PROJECT_DIR="$SEARCH_DIR"
fi

if [[ -z "$PROJECT" ]]; then
    # No Xcode project — nothing to check.
    exit 0
fi

PROJECT_NAME=$(basename "$PROJECT" | sed 's/\.[^.]*$//')

# Scan from CWD when the project lives under it; when it was found in the
# parent, CWD is a subdirectory and the whole project root is in scope.
case "$PROJECT" in
    "$SEARCH_DIR"/*) SCAN_ROOT="$SEARCH_DIR" ;;
    *)        SCAN_ROOT="$PROJECT_DIR" ;;
esac

# ── Locate the DerivedData folder ────────────────────────────────────────────

DEFAULT_BASE="$HOME/Library/Developer/Xcode/DerivedData"

# Honor a custom DerivedData location set in Xcode preferences. It may be
# relative — Xcode resolves it against the project/workspace's directory.
CUSTOM_PATH=$(defaults read com.apple.dt.Xcode IDECustomDerivedDataLocation 2>/dev/null || true)
CUSTOM_BASE=""
if [[ -n "$CUSTOM_PATH" ]]; then
    if [[ "$CUSTOM_PATH" = /* ]]; then
        CUSTOM_BASE="$CUSTOM_PATH"
    else
        # Relative custom locations resolve against the project's directory.
        CUSTOM_BASE="$PROJECT_DIR/$CUSTOM_PATH"
    fi
fi

# Candidates: unhashed "<name>" (relative custom locations) and hashed
# "<name>-*" (default/absolute custom locations), across the custom base (if
# any) and the default base, newest first.
CANDIDATES=$(
    ls -dt \
        ${CUSTOM_BASE:+"${CUSTOM_BASE}/${PROJECT_NAME}" "${CUSTOM_BASE}/${PROJECT_NAME}-"*} \
        "${DEFAULT_BASE}/${PROJECT_NAME}" "${DEFAULT_BASE}/${PROJECT_NAME}-"* \
        2>/dev/null
) || true   # no match → ls exits non-zero; without this, set -e/pipefail
            # aborts before the "no index" guard below can print + exit 0

DATA_STORE=""
FALLBACK_STORE=""

while IFS= read -r c; do
    [[ -z "$c" ]] && continue
    [[ -d "$c/Index.noindex/DataStore" ]] || continue

    ws=$(plutil -extract WorkspacePath raw -o - "$c/info.plist" 2>/dev/null || true)

    if [[ -z "$ws" ]]; then
        if [[ -z "$FALLBACK_STORE" ]]; then
            FALLBACK_STORE="$c"
        fi
        continue
    fi

    # Bare-.xcodeproj builds record the bundle-internal workspace; strip it
    # before comparing against the project bundle path. PROJECT was found
    # under the physical SEARCH_DIR, so compare against the physical owner.
    ws_stripped=$(physical "${ws%/project.xcworkspace}")

    if [[ "$ws_stripped" == "$PROJECT" || "$(physical "$ws")" == "$PROJECT" ]]; then
        DATA_STORE="$c"
        break
    fi
    # Mismatched provenance — skip entirely, never fall back to it.
done <<< "$CANDIDATES"

if [[ -z "$DATA_STORE" ]]; then
    DATA_STORE="$FALLBACK_STORE"
fi

# kept_store: the index that a language server keeps for this project, as in
# KeptIndex.swift, or nothing. Of several, one a platform, the one written last.
kept_store() {
    local home="$HOME/Library/Application Support/ios-dev-tools/lsp" state project newest=""
    if [[ "${IOS_LSP_HOME:-}" == /* ]]; then home="$IOS_LSP_HOME"; fi
    field() { plutil -extract "$1" raw -o - "$2" 2>/dev/null || true; }
    for state in "$home"/*/state.json; do
        [[ -f "$state" && "$(field format "$state")" == 1 ]] || continue
        project=$(physical "$(field project "$state")")
        [[ "${project%/*}" == "$PROJECT_DIR" && -d "$(field indexStorePath "$state")/v5/units" ]] || continue
        # With several projects in the folder, only the one named.
        if [[ "$project" != "$PROJECT" ]] && (( $(ls -d "$PROJECT_DIR"/*.xcodeproj 2>/dev/null | wc -l) > 1 )); then continue; fi
        if [[ -z "$newest" || "$state" -nt "$newest" ]]; then newest="$state"; fi
    done
    if [[ -n "$newest" ]]; then field indexStorePath "$newest"; fi
}
KEPT_STORE=$(kept_store)

INDEX_STORES=()
if [[ -n "$DATA_STORE" && -d "$DATA_STORE/Index.noindex/DataStore" ]]; then INDEX_STORES+=("$DATA_STORE/Index.noindex/DataStore"); fi
if [[ -n "$KEPT_STORE" ]]; then INDEX_STORES+=("$KEPT_STORE"); fi

if (( ${#INDEX_STORES[@]} == 0 )); then
    # Most packages are never opened in Xcode: nothing is missing there.
    if [[ "$IS_PACKAGE" == yes ]]; then exit 0; fi
    emit "[xcsym] No Xcode index found for ${PROJECT_NAME}, which the xcsym MCP tools need." \
         "Xcode writes one while the project is open there, and on a build."
    exit 0
fi

if [[ -n "$MARK" ]]; then mkdir -p "$MARK" 2>/dev/null || true; fi

# ── Check staleness: count Swift files newer than the index's newest write ───
#
# `-newer` makes find do the mtime comparison itself. The comparison used to run
# in bash, forking a `stat` per candidate file — on a monorepo whose SPM
# checkouts hold ~35k vendored .swift files that meant ~35k forks and ~80s of
# blocking on every session start.
#
# Vendored trees are pruned rather than filtered: building in Xcode is the action
# this note asks for, and that would not refresh a dependency checkout, so those
# files are noise in the count as well as the dominant cost of producing it.
#
# The reference is NOT the DataStore root. The root's mtime is set when the store
# is created and never again — the indexer writes into v5/units and v5/records,
# bumping those directories only. Comparing against the root therefore counts
# every source file touched since the store was first created, which on an active
# repo is a permanent false "stale" alarm (measured: 111 files reported newer than
# an index that had in fact been rebuilt minutes earlier). Walk for the newest
# directory instead and use that as the reference.
#
# `-nt` is a bash mtime comparison, so this needs no `stat` and stays neutral
# between the GNU and BSD flavours the two agent surfaces resolve.

FRESH_REF="${INDEX_STORES[0]}"
while IFS= read -r d; do
    [[ -n "$d" ]] || continue
    [[ "$d" -nt "$FRESH_REF" ]] && FRESH_REF="$d"
done < <(find "${INDEX_STORES[@]}" -type d 2>/dev/null)

# own_files <root>: the files listed on standard input, without those of another
# checkout inside <root>, such as a worktree in .claude/worktrees. The list also
# holds what marks a checkout: the HEAD in a clone's .git folder, or the .git file
# of a worktree or a submodule. A submodule's files are the project's, as in
# ProjectFiles.swift; so are all files where <root> is in no repository.
own_files() {
    local top
    top=$(cd -P "$1" && pwd -P)
    while [[ -n "$top" && ! -e "$top/.git" ]]; do top="${top%/*}"; done
    ROOT="$1" TOP="$top" /usr/bin/awk '
        /\/\.git(\/HEAD)?$/ {
            mark = $0
            sub(/\/\.git(\/HEAD)?$/, "")
            if ($0 == ENVIRON["ROOT"] || ENVIRON["TOP"] == "") next
            if (mark !~ /HEAD$/ && (getline first < mark) > 0 && first ~ /\/modules\// && first !~ /\/worktrees\//) next
            other[$0] = 1
            next
        }
        { file[++count] = $0 }
        END {
            for (i = 1; i <= count; i++) {
                folder = file[i]; own = 1
                while (own && sub(/\/[^\/]*$/, "", folder)) if (folder in other) own = 0
                if (own) print file[i]
            }
        }'
}

STALE_LIST=$(
    find "$SCAN_ROOT" \( -path "*/.git/HEAD" -o -name .git -type f \) -print -o -path "*/.git/*" -prune -o \
        \( -name .build -o -name Pods -o -name node_modules \
           -o -name DerivedData \) -prune -o \
        -type f -name "*.swift" -newer "$FRESH_REF" -print 2>/dev/null |
        own_files "$SCAN_ROOT"
) || true

STALE_COUNT=0
STALE_FILES=()

while IFS= read -r f; do
    if [[ -n "$f" ]]; then
        STALE_COUNT=$((STALE_COUNT + 1))
        if (( ${#STALE_FILES[@]} < 5 )); then
            STALE_FILES+=("${f##*/}")
        fi
    fi
done <<< "$STALE_LIST"

# ── Emit context ─────────────────────────────────────────────────────────────

# Report the same reference the staleness comparison used, not the DataStore
# root — the root's mtime is frozen at creation, so displaying it next to
# "Index is current" printed a contradiction: a store rebuilt minutes ago
# announcing itself as days old.
#
# /usr/bin/stat explicitly: a GNU coreutils `stat` earlier on PATH reads
# `-f` as --file-system and prints filesystem stats instead of the date.
INDEX_DATE=$(/usr/bin/stat -f "%Sm" -t "%Y-%m-%d %H:%M" "$FRESH_REF" 2>/dev/null || echo "unknown")

# Every session and subagent pays for these words: what the tools are for, and
# what the comparison shows. The server judges each file itself, and its answers
# name what re-indexes one.
PURPOSE="[xcsym] The xcsym MCP tools answer from Xcode's index where a Swift or Objective-C symbol is declared"
PURPOSE="$PURPOSE (find_symbol) and who uses it (find_references, with its usr)."
if (( STALE_COUNT == 0 )); then
    emit "$PURPOSE Index for ${PROJECT_NAME}: no Swift file is newer than its last write (${INDEX_DATE})."
else
    NAMES_JOINED=$(printf "%s, " "${STALE_FILES[@]}" | sed 's/, $//')
    ELLIPSIS=""
    if (( STALE_COUNT > ${#STALE_FILES[@]} )); then
        ELLIPSIS=", ..."
    fi
    emit "$PURPOSE ${STALE_COUNT} Swift file(s) newer than the index for ${PROJECT_NAME}" \
         "(last written ${INDEX_DATE}): ${NAMES_JOINED}${ELLIPSIS}." \
         "An answer names each such file, and what re-indexes it."
fi

exit 0
