#!/bin/bash
# Prints `docs` when every changed path is documentation, `code` otherwise. ci.yml runs only the
# doc-reading test suites for a `docs` change instead of the full suite and the simulator builds.
# Usage: ci-change-scope.sh <base-sha> <head-sha>. Anything it cannot diff counts as `code`.
# --no-renames: a code file moved under docs/ must still show its old path.
set -u
base=${1:-}; head=${2:-}
if [[ -z "$base" || "$base" =~ ^0+$ ]]; then echo code; exit 0; fi
files=$(git diff --name-only --no-renames "$base...$head" 2>/dev/null) || { echo code; exit 0; }
[[ -z "$files" ]] && { echo code; exit 0; }
while IFS= read -r f; do
    case "$f" in
        docs/*|*.md|LICENSE) ;;
        *) echo code; exit 0 ;;
    esac
done <<< "$files"
echo docs
