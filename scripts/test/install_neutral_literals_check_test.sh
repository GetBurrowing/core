#!/bin/sh
# Self-test for scripts/check-install-neutral-literals.sh.
#
# Builds a throwaway tree per case (not a git repo, so the check scans every
# file under it) and asserts the exit status and the file it names:
#   a. clean tree                                   -> exit 0
#   b. "How To Computer" in apps/x/lib/a.ex          -> exit 1, names the file
#   c. HOW-TO-COMPUTER in services/y/z.py            -> exit 1 (case-insensitive)
#   d. how_to_computer in clients/ios/f.swift        -> exit 1
#   e. same literal under apps/x/test/ and docs/     -> exit 0 (out of scope)
#   f. hit whose path is allow-listed                -> exit 0
#   g. allow-list line without "# reason"            -> exit 1, names the line
#   h. HowToComputer (no separators) in apps/x/priv/ -> exit 1
#   i. same literal in apps/x/config/c.exs           -> exit 1

set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
scripts_dir=$(dirname "$script_dir")
CHECK="$scripts_dir/check-install-neutral-literals.sh"

base=$(mktemp -d)
trap 'rm -rf "$base"' EXIT

fails=0
tree=""

fresh() { # fresh: new empty tree with an empty allow-list
  tree=$(mktemp -d "$base/case.XXXXXX")
  mkdir -p "$tree/apps/x/lib"
  echo "defmodule A do end" > "$tree/apps/x/lib/clean.ex"
  : > "$base/allow.txt"
}

put() { # put <path> <content>
  mkdir -p "$(dirname "$tree/$1")"
  printf '%s\n' "$2" > "$tree/$1"
}

expect() { # expect <name> <want_status> [must_contain]
  set +e
  out=$(INSTALL_NEUTRAL_ROOT="$tree" INSTALL_NEUTRAL_ALLOWLIST="$base/allow.txt" sh "$CHECK" 2>&1)
  status=$?
  set -e
  if [ "$status" -ne "$2" ]; then
    echo "FAIL: $1 -- expected exit $2, got $status"
    echo "$out" | sed 's/^/    /'
    fails=$((fails + 1))
    return
  fi
  if [ "$#" -ge 3 ] && ! printf '%s\n' "$out" | grep -qF -- "$3"; then
    echo "FAIL: $1 -- output missing '$3'"
    echo "$out" | sed 's/^/    /'
    fails=$((fails + 1))
    return
  fi
  echo "PASS: $1 (exit $status)"
}

# a. Clean tree.
fresh
expect "a. clean tree passes" 0 "No install-specific literals"

# b. Title-case literal in lib.
fresh
put apps/x/lib/a.ex 'title = "How To Computer"'
expect "b. lib hit fails and names the file" 1 "::error file=apps/x/lib/a.ex::"

# c. Upper-case, hyphenated, in services/.
fresh
put services/y/z.py 'NAME = "HOW-TO-COMPUTER"'
expect "c. upper-case services hit fails" 1 "::error file=services/y/z.py::"

# d. Snake-case in clients/.
fresh
put clients/ios/f.swift 'let k = "how_to_computer"'
expect "d. snake-case clients hit fails" 1 "::error file=clients/ios/f.swift::"

# e. Out-of-scope paths.
fresh
put apps/x/test/a_test.exs 'assert "How To Computer"'
put docs/notes.md 'How To Computer'
expect "e. test/ and docs/ are out of scope" 0 "No install-specific literals"

# f. Allow-listed hit.
fresh
put apps/x/lib/a.ex 'title = "How To Computer"'
printf '%s\n' '# header' 'apps/x/lib/a.ex  # fixture reason' > "$base/allow.txt"
expect "f. allow-listed hit passes" 0 "allowed: apps/x/lib/a.ex"

# g. Allow-list entry without a reason.
fresh
printf '%s\n' '# header' 'apps/x/lib/a.ex' > "$base/allow.txt"
expect "g. allow-list line without reason fails" 1 "Allow-list line 2 has no '# reason': apps/x/lib/a.ex"

# h. No separators at all.
fresh
put apps/x/priv/m.json '{"module": "HowToComputer"}'
expect "h. HowToComputer (no separators) fails" 1 "::error file=apps/x/priv/m.json::"

# i. config/ is in scope.
fresh
put apps/x/config/c.exs 'config :x, show: "how to computer"'
expect "i. config hit fails" 1 "::error file=apps/x/config/c.exs::"

if [ "$fails" -ne 0 ]; then
  echo "$fails check(s) failed."
  exit 1
fi

echo "install_neutral_literals_check_test.sh: all checks passed."
