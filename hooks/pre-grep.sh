#!/usr/bin/env bash
# xcsym: pre-grep hook (PreToolUse: Grep, and grep, rg and git grep in Bash)
#
# When Claude is about to search a project's Swift or Objective-C source for a
# symbol, name the xcsym tools that answer it, and when a word search is needed
# all the same: a rename, a deletion, a signature change.
#
# It speaks once for each session and each subagent, and again after a
# compaction, and only where the project has an index: hooks/session-start.sh
# leaves a mark for that, an empty folder, which the note uses up.
#
# And only when both hold:
#   - the search covers the project's Swift or Objective-C files: by a glob, a
#     file type, a wildcard, or a Sources or Tests folder. Not inside a file
#     already chosen, where a text search is the right tool, not as a filter on a
#     pipe (a build log), and not in a past commit, which the index does not hold;
#   - what it looks for is a symbol by its form: a declaration word with a name
#     (`func refresh`), or a name that mixes capitals and small letters
#     (`UnitReader`, `.fetchUser(`), alone or as at least half of a list. A
#     plain lowercase word can be a function or just text, and gets no note, nor
#     does an English phrase such as `let the user`.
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

# The mark. Inside a command the quotes are escaped, so this finds the fields of
# the input itself.
field() { [[ "$PAYLOAD" =~ \"$1\"[[:space:]]*:[[:space:]]*\"([A-Za-z0-9_-]+)\" ]] && printf '%s' "${BASH_REMATCH[1]}"; }
SESSION=$(field session_id) || exit 0
AGENT=$(field agent_id) || AGENT=""
MARK="${TMPDIR:-/tmp}/xcsym-reminders/$SESSION${AGENT:+.$AGENT}"
[[ -d "$MARK" ]] || exit 0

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

# The name after a declaration word in s, or "". A lowercase name is one only
# where the words around it are code: "let user =", not "let the user".
function declared(s,    before, word, name, after) {
    while (match(s, /(^|[^A-Za-z0-9_.])(func|class|struct|enum|protocol|actor|extension|typealias|associatedtype|macro|var|let|case) +[A-Za-z_][A-Za-z0-9_][A-Za-z0-9_]+/)) {
        before = substr(s, 1, RSTART)
        name = substr(s, RSTART, RLENGTH)
        after = substr(s, RSTART + RLENGTH)
        sub(/^[^A-Za-z]/, "", name)
        word = name
        sub(/ .*/, "", word); sub(/.* /, "", name)
        if (name ~ /^(func|class|struct|enum|protocol|actor|extension|var|let|case|static|final|init|some|any)$/) { s = name after; continue }
        if (after ~ /^\001/) return ""
        if (word == "func") return name
        if (word !~ /^(var|let|case)$/) { if (name ~ /[A-Z]/) return name }
        else if (before ~ /^[^A-Za-z]*((public|private|internal|fileprivate|open|package|static|final|class|override|lazy|weak|unowned|nonisolated|indirect|if|guard|while|for|else)[^A-Za-z]+)*[a-z]?$/ && (name ~ /[A-Z]/ || after ~ /^ *([:=({,<\002]|$)/)) return name
        s = after
    }
    return ""
}

# A pattern with its groups written out: "(load|save)User" is "loadUser|saveUser".
# A parenthesis that groups nothing becomes \002 or \003, so that it stays one.
function writtenOut(p,    first, last, body, rest, i, c, depth, from, to, head, tail, n, choice, all, rounds) {
    while (match(p, /\([^(]*$/)) {
        if (++rounds > 40 || length(p) > 4000) return ""
        first = RSTART
        rest = substr(p, first + 1)
        last = index(rest, ")")
        if (!last) { p = substr(p, 1, first - 1) "\002" rest; continue }
        body = substr(rest, 1, last - 1)
        rest = substr(rest, last + 1)
        if (body ~ /^\?<?[=!]/) { p = substr(p, 1, first - 1) rest; continue }
        if (body !~ /\|/ && body !~ /^\?:/ && rest !~ /^[?*+]/) {
            p = substr(p, 1, first - 1) "\002" body "\003" rest
            continue
        }
        sub(/^\?:/, "", body)
        sub(/^[?*+]/, "", rest)
        # The branch the group stands in: back to a "|" or "(" of its own level.
        depth = 0
        for (from = first - 1; from > 0; from--) {
            c = substr(p, from, 1)
            if (c == ")") depth++
            else if (depth && c == "(") depth--
            else if (!depth && c ~ /[(|]/) break
        }
        to = match(rest, /[|)]/) ? RSTART : length(rest) + 1
        head = substr(p, from + 1, first - 1 - from)
        tail = substr(rest, 1, to - 1)
        n = split(body, choice, "|")
        all = ""
        for (i = 1; i <= n; i++) all = all (i > 1 ? "|" : "") head choice[i] tail
        p = substr(p, 1, from) all substr(rest, to)
    }
    return p
}

# The symbols of a pattern joined by ", ", when they are at least half of it.
# \001 stands for characters the pattern leaves open: "\w*Reader" is no name.
function symbols(p,    n, i, part, s, name, found, shown, listed, list) {
    if (p ~ /TODO|FIXME|MARK:/) return ""
    gsub(/\\s|\[\[:(space|blank):\]\]/, " ", p)
    gsub(/\\[bB<>]/, "", p)
    gsub(/\\[wWdDS]/, "\001", p)
    gsub(/\\[][]/, " ", p)
    gsub(/\[\^[^]]*\]|\[[^]A-Za-z0-9]*\]/, " ", p)
    gsub(/\[[^]]*-[^]]*\]/, "\001", p)
    if (extended) { gsub(/\\\(/, "\002", p); gsub(/\\\)/, "\003", p) }
    gsub(/\\/, "", p)
    gsub(/ [*+?]/, " ", p)
    gsub(/\001[*+?]/, "\001", p)
    p = writtenOut(p)
    n = split(p, part, "|")
    for (i = 1; i <= n; i++) {
        s = part[i]
        gsub(/  +/, " ", s)
        sub(/^[\^ ]+/, "", s)
        if (s ~ /^@/ || s ~ /^import /) continue
        name = declared(s)
        if (name == "") {
            # A call with its first label: fetchUser(id:
            if (s ~ /^[ .]*[A-Za-z_][A-Za-z0-9_.]*\002[A-Za-z_][A-Za-z0-9_]*:/) sub(/\002.*/, "", s)
            gsub(/^[] .:<>({[\002\003-]+|[] .:<>(){}?!=,$*+\002\003[]+$/, "", s)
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
function simple(    i, x, places, tool, pattern, hasPattern, ended, takesValue, name, value) {
    for (i = 1; i <= count && (w[i] ~ /^[A-Za-z_][A-Za-z0-9_]*=/ || w[i] ~ /^(command|time|do|then|else|if|while|!)$/); i++) ;
    tool = w[i]
    sub(/.*\//, "", tool)
    if (tool == "git" && w[i + 1] == "grep") { tool = "git-grep"; i++ }
    if (tool != ENVIRON["ONLY"]) return
    takesValue = tool == "rg" ? "^-[A-Za-z]*[ABCmrEjMdT]$|^--(replace|sortr?|colors?|max-(depth|columns|filesize)|threads|encoding|engine|type-(not|add)|ignore-file|pre(-glob)?|(context|path)-separator)$" \
                              : "^-[A-Za-z]*[ABCmdD]$|^--(exclude(-dir|-from)?|label|binary-files|directories|devices|max-depth|threads)$"
    takesValue = takesValue "|^--(max-count|context|after-context|before-context)$"
    typed = swift = 0
    extended = tool == "rg"
    for (i++; i <= count; i++) {
        x = w[i]
        if (!quoted[i] && x ~ /^(&|[0-9])?[<>]/) { if (x ~ /[<>]$/) i++; continue }
        if (!ended && x == "--") { ended = 1; if (tool == "git-grep" && places) return; continue }
        if (!ended && x ~ /^-./) {
            if (x ~ /^--files$|^-[A-Za-z]*[vf]$|^--(invert-match|file)/) return
            if (x ~ /^-[A-Za-z]*[EP]|^--(extended|perl)-regexp$/) extended = 1
            if (x ~ /^-[A-Za-z]*e$|^--regexp$/) { pattern = pattern (hasPattern ? "|" : "") w[++i]; hasPattern = 1 }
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
        # git grep takes commits before the folders, or before a "--".
        if (tool == "git-grep" && !ended) {
            if (x ~ /^(HEAD|main|master|[0-9a-f]+|v?[0-9]+\.[0-9.]+.*|origin\/.*)$|[~^]|@\{/ && x !~ /^[a-f]+$/) return
            places++
        }
        if (x ~ /\*/ && isSwift(x) || !typed && isFolder(x)) folder = 1
    }
    # A folder counts only when no option names other files, wherever it stands.
    if (hasPattern && (swift || folder && !typed) && answer == "") answer = symbols(pattern)
}
function flush() {
    if (inWord) { w[++count] = word; quoted[count] = isQuoted }
    word = ""; inWord = isQuoted = 0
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
        } else if (c == "\047" || c == "\"") { if (!inWord) isQuoted = 1; quote = c; inWord = 1 }
        else if (c == "#" && !inWord) { while (i < size && substr(line, i + 1, 1) != "\n") i++ }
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
        extended = 1
        if (ENVIRON["GLOB"] != "") choose("--glob", ENVIRON["GLOB"])
        if (ENVIRON["TYPE"] != "") choose("--type", ENVIRON["TYPE"])
        if (swift || !typed && isFolder(ENVIRON["WHERE"])) answer = symbols(ENVIRON["PATTERN"])
    }
    print answer
}' 2>/dev/null </dev/null) || exit 0

[[ -z "$NAMES" ]] && exit 0
# Of two searches at the same time, one removes the mark and speaks.
rmdir "$MARK" 2>/dev/null || exit 0

# NAMES holds letters, digits, dots, underscores, commas and spaces: nothing
# that is special in JSON.
cat <<JSON
{
  "hookSpecificOutput": {
    "hookEventName": "PreToolUse",
    "additionalContext": "[xcsym] This text search looks for a symbol (${NAMES}). xcsym's find_symbol says where the project declares it, and find_references, with that usr or the name of an Apple API, who uses it, without comments, strings and namesakes; a rename, a deletion or a signature change needs both searches."
  }
}
JSON
exit 0
