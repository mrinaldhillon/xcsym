#!/usr/bin/env bash
# xcsym: pre-grep hook (PreToolUse: Grep, and grep, rg and git grep in Bash)
#
# When Claude is about to search a project's Swift or Objective-C source for a
# symbol, name the xcsym tools that answer it, and when a word search is needed
# all the same: a rename, a deletion, a signature change.
#
# It speaks only when both hold:
#   - the search covers the project's Swift or Objective-C files: by a glob, a
#     file type, a wildcard, or a Sources or Tests folder. Not inside a file
#     already chosen, where a text search is the right tool, and not as a filter
#     on a pipe (a build log);
#   - what it looks for is a symbol by its form: a declaration word with a name
#     (`func refresh`), or a name that mixes capitals and small letters
#     (`UnitReader`, `.fetchUser(`), alone or as at least half of a list. A
#     plain lowercase word can be a function or just text, and gets no note.
# These forms come from some 1,200 searches Claude made in Swift projects: about
# half looked for a symbol.
#
# Usage: pre-grep.sh [grep|rg|git-grep], the hook's JSON on stdin. The word says
#   which command of a shell line this start is for: hooks.json starts the hook
#   once for each, so a line with two of them gets one note for each at most.
#   Without it, the input is the Grep tool's. Claude Code has that tool on macOS
#   only when a session asks for it.
#
# Exit 0 always, and never a decision: the search goes ahead either way.

set -uo pipefail

PAYLOAD=$(cat 2>/dev/null || true)
# Most searches end here, before any program is started.
shopt -s nocasematch
case "$PAYLOAD" in *swift*|*objc*|*.m*|*sources*|*tests*) ;; *) exit 0 ;; esac
shopt -u nocasematch

# plutil ships with macOS and parses JSON without a python3 start.
json_field() {
    printf '%s' "$PAYLOAD" | plutil -extract "tool_input.$1" raw -o - - 2>/dev/null || true
}

export ONLY="${1:-}" COMMAND="" PATTERN="" GLOB="" TYPE="" WHERE=""
if [[ -n "$ONLY" ]]; then
    COMMAND=$(json_field command)
    [[ -z "$COMMAND" ]] && exit 0
else
    PATTERN=$(json_field pattern)
    [[ -z "$PATTERN" ]] && exit 0
    GLOB=$(json_field glob)
    TYPE=$(json_field type)
    WHERE=$(json_field path)
fi

# Prints the symbols the search looks for, or nothing. Values come through the
# environment: awk -v would read their backslashes.
NAMES=$(LC_ALL=C awk '
# --- what the search looks for ---------------------------------------------

# A name of capitals and small letters, or several joined by dots; not a file name.
function symbol(s,    n, i, part, mixed) {
    n = split(s, part, ".")
    if (n > 1 && part[n] ~ /^(swift|m|mm|h|md|json|ya?ml|txt|plist|sh|py)$/) return 0
    for (i = 1; i <= n; i++) {
        if (part[i] !~ /^[A-Za-z_][A-Za-z0-9_]*$/) return 0
        if (part[i] ~ /[a-z]/ && part[i] ~ /[A-Z]/) mixed = 1
    }
    return mixed
}

# The name after a declaration word in s, or "".
function declared(s,    name) {
    while (match(s, /(^|[^A-Za-z0-9_.])(func|class|struct|enum|protocol|actor|extension|typealias|associatedtype|macro|var|let|case) +[A-Za-z_][A-Za-z0-9_][A-Za-z0-9_]+/)) {
        name = substr(s, RSTART, RLENGTH)
        s = substr(s, RSTART + RLENGTH)
        sub(/.* /, "", name)
        if (name !~ /^(func|class|struct|enum|protocol|actor|extension|var|let|case|static|final|init|some|any)$/) return name
        s = name s
    }
    return ""
}

# The symbols of a pattern joined by ", ", when they are at least half of it.
function symbols(p,    n, i, part, s, name, found, shown, listed, list, group, isKeyword) {
    if (p ~ /TODO|FIXME|MARK:/) return ""
    gsub(/\\s|\[\[:(space|blank):\]\]/, " ", p)
    gsub(/\\[bB<>]/, "", p)
    # A group of lowercase words: (class|struct) counts as a declaration word,
    # (public |private )? as nothing.
    while (match(p, /\\?\((\?:)?[a-z \\|]*\\?\)[?*+]?/)) {
        group = substr(p, RSTART, RLENGTH)
        isKeyword = group ~ /func|class|struct|enum|protocol|actor|extension|typealias|var|let|case/
        p = substr(p, 1, RSTART - 1) (isKeyword ? " func " : " ") substr(p, RSTART + RLENGTH)
    }
    gsub(/\\\|/, "|", p)
    gsub(/\\/, "", p)
    gsub(/ [*+?]/, " ", p)
    n = split(p, part, "|")
    for (i = 1; i <= n; i++) {
        s = part[i]
        gsub(/  +/, " ", s)
        sub(/^[\^ ]+/, "", s)
        if (s ~ /^@/ || s ~ /^import /) continue
        name = declared(s)
        if (name == "") {
            gsub(/^[ .:<({[]+|[ .:<>(){}?!=,$*+]+$/, "", s)
            sub(/\]$/, "", s)
            if (symbol(s)) name = s
        }
        if (name == "") continue
        found++
        if (!(name in listed) && ++shown <= 3) list = list (list == "" ? "" : ", ") name
        listed[name] = 1
    }
    return found > 0 && found * 2 >= n ? list : ""
}

# --- where it looks ----------------------------------------------------------

# A file name or a glob, also a list, as *.{h,m} or *.swift,*.md.
function isSwift(s) { return tolower(s) ~ /\.(swift|mm?)([,} ]|$)|[{,](swift|mm?)[,}]/ }
function isSwiftType(s) { return tolower(s) ~ /^(swift|objc|objcpp)$/ }
function isFolder(s) { return s ~ /(^|\/)(Sources|Tests)(\/|$)/ && s !~ /\.[A-Za-z0-9]+$/ }

# choose <option> <value>: an option that says which files are searched.
function choose(option, value) {
    if (value ~ /^!/) return
    typed = 1
    if (option ~ /^(-t|--type)$/ ? isSwiftType(value) : isSwift(value)) swift = 1
}

# --- the shell command -------------------------------------------------------

# The words w[1...count] of one simple command.
function simple(    i, x, tool, pattern, hasPattern, ended, takesValue, name, value) {
    for (i = 1; i <= count && (w[i] ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || w[i] ~ /^(command|time|do|then|else|if|while|!)$/); i++) ;
    tool = w[i]
    sub(/.*\//, "", tool)
    if (tool == "git" && w[i + 1] == "grep") { tool = "git-grep"; i++ }
    if (tool != ENVIRON["ONLY"]) return
    takesValue = tool == "rg" ? "^-[A-Za-z]*[ABCmrEjM]$|^--(max-count|replace|context|after-context|before-context|sort)$" \
                              : "^-[A-Za-z]*[ABCmd]$|^--(max-count|context|after-context|before-context)$"
    typed = swift = 0
    for (i++; i <= count; i++) {
        x = w[i]
        if (x ~ /^(&|[0-9])?[<>]/) { if (x ~ /[<>]$/) i++; continue }
        if (!ended && x == "--") { ended = 1; continue }
        if (!ended && x ~ /^-./) {
            if (x ~ /^--files$|^-[A-Za-z]*[vf]$|^--(invert-match|file)/) return
            if (x ~ /^-[A-Za-z]*e$|^--regexp$/) { pattern = w[++i]; hasPattern = 1 }
            else if (x ~ /^(-g|-t|--glob|--iglob|--type|--include)$/) { choose(x, w[++i]) }
            else if (x ~ /^--(glob|iglob|type|include)=/) {
                name = value = x
                sub(/=.*/, "", name); sub(/^[^=]*=/, "", value)
                choose(name, value)
            }
            else if (tool == "rg" && x ~ /^-[gt]./) choose(substr(x, 1, 2), substr(x, 3))
            else if (x ~ takesValue) i++
            continue
        }
        if (!hasPattern) { pattern = x; hasPattern = 1; continue }
        if (x ~ /\*/ && isSwift(x) || !typed && isFolder(x)) folder = 1
    }
    # A folder counts only when no option names other files, wherever it stands.
    if (hasPattern && (swift || folder && !typed) && answer == "") answer = symbols(pattern)
}
function flush() {
    if (inWord) w[++count] = word
    word = ""; inWord = 0
}
function endCommand() {
    flush()
    folder = 0
    if (count) simple()
    count = 0
}
# The shell line without the text of its here-documents, which is a script or a
# file. Claude Code starts no hook for a search written in there.
function withoutHereDocuments(s,    n, line, i, j, rest, end, kept) {
    n = split(s, line, "\n")
    for (i = 1; i <= n; i++) {
        rest = line[i]
        kept = kept rest "\n"
        gsub(/<<</, " ", rest)
        while (match(rest, /<<-?[ \t]*["\047\\]?[A-Za-z_][A-Za-z0-9_]*/)) {
            end = substr(rest, RSTART, RLENGTH)
            rest = substr(rest, RSTART + RLENGTH)
            sub(/^[^A-Za-z_]*/, "", end)
            for (j = i + 1; j <= n && line[j] !~ ("^\t*" end "[ \t]*$"); j++) ;
            if (j <= n) i = j
        }
    }
    return kept
}
# Splits a shell line into simple commands: quotes, backslashes, separators.
function shell(line,    i, c, d, quote, size) {
    line = withoutHereDocuments(line)
    size = length(line)
    # Longer than any search.
    if (size > 8000) return
    for (i = 1; i <= size; i++) {
        c = substr(line, i, 1); d = substr(line, i + 1, 1)
        if (quote == "\047") {
            if (c == quote) quote = ""; else word = word c
        } else if (quote == "\"") {
            if (c == quote) quote = ""
            else if (c == "\\" && d ~ /["\\$`]/) { word = word d; i++ }
            else word = word c
        } else if (c == "\047" || c == "\"") { quote = c; inWord = 1 }
        else if (c == "\\") { if (d != "\n") { word = word d; inWord = 1 } i++ }
        else if (c == " " || c == "\t") flush()
        else if (c == "&" && (d == ">" || word ~ />$/)) { word = word c; inWord = 1 }
        else if (c ~ /[|&;()\n`]/) endCommand()
        else { word = word c; inWord = 1 }
    }
    endCommand()
}

BEGIN {
    if (ENVIRON["ONLY"] != "") shell(ENVIRON["COMMAND"])
    else {
        if (ENVIRON["GLOB"] != "") choose("--glob", ENVIRON["GLOB"])
        if (ENVIRON["TYPE"] != "") choose("--type", ENVIRON["TYPE"])
        if (swift || !typed && isFolder(ENVIRON["WHERE"])) answer = symbols(ENVIRON["PATTERN"])
    }
    print answer
}' 2>/dev/null </dev/null) || exit 0

[[ -z "$NAMES" ]] && exit 0

# NAMES holds letters, digits, dots, underscores, commas and spaces: nothing
# that is special in JSON.
cat <<JSON
{
  "hookSpecificOutput": {
    "hookEventName": "PreToolUse",
    "additionalContext": "[xcsym] This text search looks for a symbol (${NAMES}). The xcsym MCP tools answer that from Xcode's index: find_symbol says where the project declares it; find_references, with that usr or the name of an Apple API, says who uses it, without comments, strings and other symbols of the same name. The answer names any file the index has nothing for; before a rename, a deletion or a signature change, do both."
  }
}
JSON
exit 0
