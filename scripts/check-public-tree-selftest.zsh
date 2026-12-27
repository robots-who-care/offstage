#!/bin/zsh
# Self-test of scripts/check-public-tree.zsh: a clean tree passes, and a copy of it with one violation per rule fails
# naming that rule, without printing the planted literal. It plants made-up values only (a canary literal and a
# canary copyright holder in a patterns file of its own), and spells the planted addresses and home path in pieces,
# so this file passes the check itself. Runs in a temporary folder; touches nothing else.
#
# Usage: scripts/check-public-tree-selftest.zsh
set -uo pipefail
export LC_ALL=C

root=${0:A:h:h}
check=$root/scripts/check-public-tree.zsh
work=$(mktemp -d "${TMPDIR:-/tmp}/check-public-tree-selftest.XXXXXX") || exit 2
trap 'rm -rf $work' EXIT

canary=zebra-canary-7f3q
holder="Quokka Holder"
patterns=$work/patterns.txt
print -r -- "# test patterns
!allow-line LICENSE Copyright (c) 2026 $holder
$canary
$holder" > $patterns

home="/Use"; home+="rs/someone/project"
email="alice@corp-mail"; email+=".io"
ips=("10.1.2""3.4" "172.20"".5.1" "192.168"".1.20" "100.100"".1.1" "169.254"".10.10")

clean=$work/clean
mkdir -p $clean/docs $clean/Sources $clean/harness/corpus
print -r -- "# Example
Contact: someone@example.com, dev@lists.example.org, ci@build.test, x@host.example, user@localhost.
Servers: http://127.0.0.1:8080, http://localhost:18461, 172.15.0.1 and 100.63.0.1 are public ranges.
Paths: ~/Library/Application Support/Offstage, /tmp/x, /private/tmp/y." > $clean/README.md
print -r -- "MIT License

Copyright (c) 2026 $holder

Permission is hereby granted, free of charge, to any person obtaining a copy" > $clean/LICENSE
print -r -- 'let url = "https://example.com/a"' > $clean/Sources/main.swift
print -r -- '{"pages": []}' > $clean/harness/corpus/pages.json
printf 'PNG\0\1\2binary\0data' > $clean/docs/image.bin
ln -s ../README.md $clean/docs/README.md

passed=0 failed=0
pass() { (( passed += 1 )) }
fail() { print -u2 "FAIL: $1"; (( failed += 1 )) }

# expect <name> <exit status> <rule or ""> <tree> [text the output must not hold]
expect() {
  local name=$1 want=$2 rule=$3 tree=$4 hidden=${5:-} out code
  out=$($check --patterns $patterns $tree 2>&1)
  code=$?
  if (( code != want )); then fail "$name: exit $code, expected $want; output: $out"; return; fi
  if [[ -n $rule && $out != *": $rule"* ]]; then fail "$name: no '$rule' finding; output: $out"; return; fi
  if [[ -n $hidden && ${(L)out} == *${(L)hidden}* ]]; then fail "$name: the output shows the planted text"; return; fi
  pass
}

# variant <name>: a fresh copy of the clean tree to plant one violation in.
variant() {
  local copy=$work/v-$1
  rm -rf $copy
  cp -R $clean $copy
  REPLY=$copy
}

expect clean 0 "" $clean

for p in research/notes.md spikes/01/README.md harness/results/gate/r.json harness/corpus/data/manifest.json \
         CLAUDE.md AGENTS.md .claude/settings.json .beads/issues.jsonl scripts/public-export/private-patterns.txt \
         scripts/__pycache__/x.pyc; do
  variant excluded; mkdir -p $REPLY/${p:h}; print x > $REPLY/$p
  expect "excluded $p" 1 excluded-path $REPLY
done

variant home; print -r -- "see $home/notes" > $REPLY/docs/a.md
expect "home path in text" 1 home-path $REPLY "someone"
variant home-binary; printf 'BIN\0%s\0' $home > $REPLY/docs/b.bin
expect "home path in a binary" 1 home-path $REPLY "someone"

variant email; print -r -- "mail $email" > $REPLY/docs/a.md
expect "email" 1 email $REPLY $email
variant email-path; print x > "$REPLY/docs/$email.txt"
expect "email in a file name" 1 "email (in the path)" $REPLY $email

for ip in $ips; do
  variant ip; print -r -- "host $ip:443" > $REPLY/Sources/net.swift
  expect "private ipv4 $ip" 1 private-ipv4 $REPLY $ip
done

variant literal; print -r -- "built by ${(U)canary} here" > $REPLY/docs/a.md
expect "literal in text, other case" 1 private-literal $REPLY $canary
variant literal-binary; printf 'BIN\0%s\0' $canary > $REPLY/docs/b.bin
expect "literal in a binary" 1 private-literal $REPLY $canary
variant literal-path; mkdir -p $REPLY/docs/$canary; print x > $REPLY/docs/$canary/notes.md
expect "literal in a path" 1 "private-literal (in the path)" $REPLY $canary
variant holder-elsewhere; print -r -- "Maintained by $holder" >> $REPLY/README.md
expect "holder outside LICENSE" 1 private-literal $REPLY $holder
variant holder-other-line; print -r -- "Copyright (c) 2025 $holder" >> $REPLY/LICENSE
expect "holder on another LICENSE line" 1 private-literal $REPLY $holder

variant link-absolute; ln -s /etc/hosts $REPLY/docs/hosts
expect "link to an absolute path" 1 link-outside-tree $REPLY
variant link-escape; ln -s ../../elsewhere $REPLY/docs/up
expect "link out of the tree" 1 link-outside-tree $REPLY
variant link-literal; ln -s ../$canary/notes.md $REPLY/docs/notes.md
expect "literal in a link target" 1 "private-literal (in the link target)" $REPLY $canary
variant link-home; ln -s ..$home $REPLY/docs/proj
expect "home path in a link target" 1 "home-path (in the link target)" $REPLY "someone"

variant large; mkfile -n 51m $REPLY/docs/big.bin
expect "file over 50 MB" 1 large-file $REPLY

out=$($check --patterns $work/missing.txt $clean 2>&1); (( $? == 2 )) && pass || fail "a missing --patterns file is not a usage error"

print "check-public-tree selftest: $passed passed, $failed failed"
(( failed == 0 ))
