#!/usr/bin/env bash
# release.sh: cut an xcsym release from origin's main, on this Mac.
#
# GitHub Actions is turned off for this repository (see scripts/ci.sh), so the
# release runs here. It works in a fresh clone of origin, for two reasons:
#   - the binary is built from exactly the commit that gets released;
#   - semantic-release ranks the next version against the tags it can see, and
#     a working clone can also hold another repository's tags (those of
#     drewalth/claude-xcindex, which this project continues from). A release
#     ranked against those once rewrote plugin.json's version backwards. A
#     fresh clone of origin holds only origin's tags.
#
# Steps:
#   1. preconditions: gh signed in, npx on PATH, Apple silicon, Xcode 27.3+
#   2. clone origin's main into a temporary directory
#   3. scripts/ci.sh in the clone, external fixtures included; not with
#      --skip-ci, for a small fix whose own tests have run
#   4. scripts/build-release-binary.sh: the arm64 binary, stripped and signed ad
#      hoc, and its debug names; both hold no path of this Mac's user
#   5. semantic-release (pinned versions): picks the version from the
#      Conventional Commits since the last tag, writes it into plugin.json and
#      Version.swift (scripts/set-plugin-version.sh), repeats step 4 with it,
#      writes the program's checksum into launcher/xcsym.sha256, commits, tags,
#      pushes, and creates the GitHub release
#   6. when a version was published: upload `xcsym` (the file launcher/run
#      downloads) and `xcsym.dSYM.zip` (to read crash reports with), and check
#      that GitHub's digests match the local ones and the released checksum
#
# If step 6 fails, the release is out without its program, and new installs
# cannot start. The clone is then kept, with the built files, and the command
# that uploads them is printed. Upload those: launcher/run starts only the file
# whose checksum was released, and a rebuild may not give the same file.
#
# Usage:
#   scripts/release.sh             release, if the commits call for one
#   scripts/release.sh --dry-run   steps 1-4, then semantic-release --dry-run
#   scripts/release.sh --skip-ci   leave out step 3
#   scripts/release.sh --keep      keep the temporary clone (its path is printed)
#
# Output: one line per step. A failing step prints its full output. The last
# line names the complete log.
# Exit: 0 on success (released, or nothing to release), 1 on a failure,
# 2 on bad usage.

# bash reads a script as it runs it, so an edit during a release changes what is
# still to run (1.1.0 went out without its program that way). A block it reads
# to the end first: this one closes on the last line.
{

set -euo pipefail

REPO="mrinaldhillon/xcsym"
MIN_VERSION="27.3"
TMP="${TMPDIR:-/tmp}"
DRY_RUN=no
SKIP_CI=no
KEEP=no

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=yes; shift ;;
        --skip-ci) SKIP_CI=yes; shift ;;
        --keep) KEEP=yes; shift ;;
        -h|--help) sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "release.sh: unknown argument: $1 (see --help)" >&2; exit 2 ;;
    esac
done

WORK="$(mktemp -d "${TMP%/}/xcsym-release-XXXXXX")"
LOG="$WORK/release.log"
ASSETS="$WORK/repo/service/.build/release-assets"
: > "$LOG"
if [[ "$KEEP" == no ]]; then
    # The log outlives the clone: move it next to the work directory first.
    trap 'mv "$LOG" "${WORK}.log" 2>/dev/null; rm -rf "$WORK"' EXIT
    FINAL_LOG="${WORK}.log"
else
    FINAL_LOG="$LOG"
fi

fail() {
    printf 'FAIL  %s\n' "$1"
    [[ -n "${2:-}" ]] && printf '\n%s\n' "$2"
    printf '\nrelease: FAILED. Complete log: %s\n' "$FINAL_LOG"
    exit 1
}

# step <name> <command...>: as in scripts/ci.sh.
step() {
    local name="$1" rc out
    shift
    out="$(mktemp)"
    printf '\n===== %s: %s\n' "$name" "$*" >> "$LOG"
    set +e
    "$@" > "$out" 2>&1
    rc=$?
    set -e
    cat "$out" >> "$LOG"
    if (( rc != 0 )); then
        fail "$name (exit $rc)" "$(cat "$out")"
    fi
    printf 'ok    %s\n' "$name"
    rm -f "$out"
}

at_least() {
    [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" == "$2" ]]
}

preconditions() {
    command -v gh >/dev/null || { echo "gh is not installed."; return 1; }
    command -v npx >/dev/null || { echo "npx is not installed (Node.js)."; return 1; }
    gh auth status >/dev/null 2>&1 || { echo "gh is not signed in: run gh auth login."; return 1; }
    [[ "$(uname -m)" == arm64 ]] || { echo "Apple silicon is required."; return 1; }
    local xcode
    xcode=$(xcodebuild -version 2>/dev/null | awk 'NR==1 {print $2}')
    [[ -n "$xcode" ]] && at_least "$xcode" "$MIN_VERSION" \
        || { echo "Xcode $MIN_VERSION or later is required."; return 1; }
    echo "gh signed in; npx $(npx --version); Xcode $xcode"
}

clone() {
    git clone --quiet --branch main "https://github.com/${REPO}.git" "$WORK/repo"
    git -C "$WORK/repo" log --oneline -1
    echo "tags: $(git -C "$WORK/repo" tag --sort=-v:refname | head -3 | tr '\n' ' ')"
}

# step() runs these with errexit off: each command that can fail says so.
build_binary() {
    "$WORK/repo/scripts/build-release-binary.sh" || return 1
    no_personal_paths
}

# The release is public. A build in the clone names only temporary folders; a
# path in the user's home folder would publish their account's name.
no_personal_paths() {
    local file
    [[ -f "$ASSETS/xcsym" ]] || { echo "$ASSETS/xcsym is missing"; return 1; }
    unzip -qo "$ASSETS/xcsym.dSYM.zip" -d "$WORK/dsym" || return 1
    while IFS= read -r file; do
        if LC_ALL=C grep -aqF "$HOME/" "$file"; then
            echo "$file holds a path in $HOME"
            return 1
        fi
    done < <(find "$ASSETS/xcsym" "$WORK/dsym" -type f)
    rm -rf "$WORK/dsym"
}

semantic_release() {
    local flags=(--no-ci)
    [[ "$DRY_RUN" == yes ]] && flags+=(--dry-run)
    (
        cd "$WORK/repo"
        GITHUB_TOKEN="$(gh auth token)" npx --yes \
            --package semantic-release@25.0.9 \
            --package @semantic-release/exec@7.1.0 \
            --package @semantic-release/git@11.0.1 \
            --package conventional-changelog-conventionalcommits@9.3.1 \
            -- semantic-release "${flags[@]}"
    )
}

upload() {
    local tag="$1"
    upload_and_compare "$tag" && return 0
    echo
    echo "$tag is out without a checked program: new installs cannot start. Upload these files, not a rebuild:"
    echo "  gh release upload $tag $ASSETS/xcsym $ASSETS/xcsym.dSYM.zip -R $REPO --clobber"
    return 1
}

upload_and_compare() {
    local tag="$1" name local_digest remote_digest released
    no_personal_paths || return 1
    released=$(git -C "$WORK/repo" show "$tag:launcher/xcsym.sha256") || return 1
    [[ "$(shasum -a 256 "$ASSETS/xcsym" | cut -d' ' -f1)" == "$released" ]] \
        || { echo "$ASSETS/xcsym is not the file whose checksum $tag names ($released)"; return 1; }
    gh release upload "$tag" "$ASSETS/xcsym" "$ASSETS/xcsym.dSYM.zip" -R "$REPO" --clobber \
        || return 1
    for name in xcsym xcsym.dSYM.zip; do
        local_digest="sha256:$(shasum -a 256 "$ASSETS/$name" | cut -d' ' -f1)"
        remote_digest=$(gh api "repos/${REPO}/releases/tags/${tag}" \
            --jq ".assets[] | select(.name == \"$name\") | .digest")
        echo "$name local $local_digest"
        echo "$name github $remote_digest"
        [[ "$remote_digest" == "$local_digest" ]] || { echo "uploaded digest differs"; return 1; }
    done
}

step preconditions preconditions
step clone clone
if [[ "$SKIP_CI" == yes ]]; then
    echo "skip  ci (--skip-ci)"
else
    step ci "$WORK/repo/scripts/ci.sh" --log "$WORK/ci.log"
fi
step build build_binary
step semantic-release semantic_release

if [[ "$DRY_RUN" == yes ]]; then
    printf '\nrelease: dry run done; nothing published. Complete log: %s\n' "$FINAL_LOG"
    exit 0
fi
if [[ ! -f "$WORK/repo/.release-version" ]]; then
    printf '\nrelease: no release-worthy commits since the last tag. Complete log: %s\n' "$FINAL_LOG"
    exit 0
fi

VERSION="$(tr -d '[:space:]' < "$WORK/repo/.release-version")"
# The files stay until GitHub has them: see step 6 above.
trap - EXIT
FINAL_LOG="$LOG"
step "upload v$VERSION" upload "v$VERSION"
if [[ "$KEEP" == no ]]; then
    FINAL_LOG="${WORK}.log"
    mv "$LOG" "$FINAL_LOG"
    rm -rf "$WORK"
fi
printf '\nrelease: published v%s with its arm64 binary. Complete log: %s\n' "$VERSION" "$FINAL_LOG"
[[ "$KEEP" == yes ]] && echo "clone kept at $WORK/repo"
exit 0

}
