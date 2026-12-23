#!/bin/bash
# Checks ci-change-scope.sh on a throwaway repo. Takes a second, ci.yml runs it before it trusts the answer.
set -euo pipefail
script=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ci-change-scope.sh
tmp=$(mktemp -d "${TMPDIR:-/tmp}/aether-scope.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
git init -q -b main .
git config user.name test; git config user.email test@example.invalid; git config commit.gpgsign false
commit() { mkdir -p "$(dirname "$1")"; echo "$RANDOM $2" >> "$1"; git add -A; git commit -qm "$2"; git rev-parse HEAD; }
failures=0
expect() {
    local want=$1 name=$2; shift 2
    local got; got=$("$script" "$@")
    if [[ "$got" == "$want" ]]; then echo "ok   $name"; else echo "FAIL $name: got $got, want $want"; failures=1; fi
}
base=$(commit Sources/a.swift base)
code=$(commit Sources/a.swift code)
docs=$(commit docs/a.md docs)
docs2=$(commit README.md docs2)
expect code "code and docs in one PR" "$base" "$docs"
expect docs "docs on top of a green commit" "$base" "$docs" "$code"
expect docs "two docs commits, the run between them was cancelled" "$base" "$docs2" "$code"
expect code "green commit that is not on the branch" "$base" "$docs" 1111111111111111111111111111111111111111
expect code "a rerun of the green commit itself" "$base" "$code" "$code"
expect docs "docs only, nothing green yet" "$code" "$docs"
late=$(commit Sources/a.swift late)
docs3=$(commit docs/a.md docs3)
expect code "untested code below the docs commit" "$base" "$docs3" "$code"
expect docs "the newest green commit wins" "$base" "$docs3" "$code" "$late"
git checkout -q -b other "$base"; commit Sources/b.swift other > /dev/null
git checkout -q main; git merge -q --no-edit other
expect code "code merged in after the green commit" "$base" "$(git rev-parse HEAD)" "$docs3"
expect docs "main: docs on top of a green commit" green "$docs2" "$code"
expect code "main: untested code below the docs commit" green "$docs3" "$code"
expect code "main: nothing green" green "$docs2"
expect code "no base" "" "$docs"
expect code "unknown base" 2222222222222222222222222222222222222222 "$docs"
exit $failures
