#!/bin/bash
# Prints `docs` when every changed path is documentation, `code` otherwise. ci.yml runs only the
# doc-reading test suites for a `docs` change instead of the full suite and the simulator builds.
# Usage: ci-change-scope.sh <base-sha> <head-sha> [green-sha...]. Anything it cannot diff counts as `code`.
# The green SHAs are commits whose CI run passed. The newest one between base and head replaces the
# base, so a docs commit on top of tested code does not test that code again.
# With `green` as the base only those SHAs count, however far back. main uses it: a run there can end
# without its jobs ever having started, and a docs push on top must not pass for that code.
# --no-renames: a code file moved under docs/ must still show its old path.
set -u
base=${1:-}; head=${2:-}
if [[ -z "$base" || "$base" =~ ^0+$ ]]; then echo code; exit 0; fi
shift 2
range="$base..$head"
[[ "$base" == green ]] && { base=""; range=$head; }
if (( $# )); then
    # A merge brings in commits that ran somewhere else, so only the branch's own line counts.
    while IFS= read -r commit; do
        for green in "$@"; do
            [[ "$commit" == "$green" ]] && { base=$commit; break 2; }
        done
    done < <(git rev-list --first-parent "$range" 2>/dev/null)
fi
[[ -z "$base" ]] && { echo code; exit 0; }
files=$(git diff --name-only --no-renames "$base...$head" 2>/dev/null) || { echo code; exit 0; }
[[ -z "$files" ]] && { echo code; exit 0; }
while IFS= read -r f; do
    case "$f" in
        docs/*|*.md|LICENSE) ;;
        *) echo code; exit 0 ;;
    esac
done <<< "$files"
echo docs
