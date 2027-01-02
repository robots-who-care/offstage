#!/bin/zsh
# Self-test of scripts/check-public-tree.zsh: a clean tree passes, and a copy of it with one violation per rule fails
# naming that rule, without printing the planted literal. The planning-path rule gets a case per family of names, and
# real code with names close to them (InteractionPlan.swift, ScriptEvaluation.swift, ...) must pass. It plants made-up values only (a canary literal and a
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
allowed_ip="192.168"".77.7" other_ip="10.9"".8.7"

clean=$work/clean
mkdir -p $clean/docs $clean/assets $clean/Sources $clean/harness/corpus
print -r -- "# Architecture" > $clean/docs/architecture.md
print -r -- "# Example
Contact: someone@example.com, dev@lists.example.org, ci@build.test, x@host.example, user@localhost.
Servers: http://127.0.0.1:8080, http://localhost:18461, 172.15.0.1 and 100.63.0.1 are public ranges.
Paths: ~/Library/Application Support/Offstage, /tmp/x, /private/tmp/y." > $clean/README.md
print -r -- "MIT License

Copyright (c) 2026 $holder

Permission is hereby granted, free of charge, to any person obtaining a copy" > $clean/LICENSE
print -r -- 'let url = "https://example.com/a"' > $clean/Sources/main.swift
print -r -- '{"pages": []}' > $clean/harness/corpus/pages.json
printf 'PNG\0\1\2binary\0data' > $clean/assets/image.bin
ln -s ../README.md $clean/assets/link.md.bin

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
         scripts/public-export/identity scripts/__pycache__/x.pyc; do
  variant excluded; mkdir -p $REPLY/${p:h}; print x > $REPLY/$p
  expect "excluded $p" 1 excluded-path $REPLY
done

variant home; print -r -- "see $home/notes" > $REPLY/assets/a.md
expect "home path in text" 1 home-path $REPLY "someone"
variant home-binary; printf 'BIN\0%s\0' $home > $REPLY/assets/b.bin
expect "home path in a binary" 1 home-path $REPLY "someone"

variant email; print -r -- "mail $email" > $REPLY/assets/a.md
expect "email" 1 email $REPLY $email
variant email-path; print x > "$REPLY/assets/$email.dat"
expect "email in a file name" 1 "email (in the path)" $REPLY $email

for ip in $ips; do
  variant ip; print -r -- "host $ip:443" > $REPLY/Sources/net.swift
  expect "private ipv4 $ip" 1 private-ipv4 $REPLY $ip
done

# `!allow-ipv4 <path> <address>` allows that exact address in that exact file only.
print -r -- "!allow-ipv4 Sources/net.swift $allowed_ip" >> $patterns
variant ip-allowed; print -r -- "let sample = \"http://$allowed_ip/\"" > $REPLY/Sources/net.swift
expect "allowed ipv4 in its file" 0 "" $REPLY
variant ip-allowed-elsewhere; print -r -- "host $allowed_ip" > $REPLY/assets/a.md
expect "allowed ipv4 in another file" 1 private-ipv4 $REPLY $allowed_ip
variant ip-other-in-allowed-file; print -r -- "host $other_ip" > $REPLY/Sources/net.swift
expect "another ipv4 in the allowed file" 1 private-ipv4 $REPLY $other_ip
variant ip-mixed-line; print -r -- "hosts $allowed_ip and $other_ip" > $REPLY/Sources/net.swift
expect "allowed and other ipv4 on one line" 1 private-ipv4 $REPLY $other_ip

variant literal; print -r -- "built by ${(U)canary} here" > $REPLY/assets/a.md
expect "literal in text, other case" 1 private-literal $REPLY $canary
variant literal-binary; printf 'BIN\0%s\0' $canary > $REPLY/assets/b.bin
expect "literal in a binary" 1 private-literal $REPLY $canary
variant literal-path; mkdir -p $REPLY/assets/$canary; print x > $REPLY/assets/$canary/notes.md
expect "literal in a path" 1 "private-literal (in the path)" $REPLY $canary
variant holder-elsewhere; print -r -- "Maintained by $holder" >> $REPLY/README.md
expect "holder outside LICENSE" 1 private-literal $REPLY $holder
variant holder-other-line; print -r -- "Copyright (c) 2025 $holder" >> $REPLY/LICENSE
expect "holder on another LICENSE line" 1 private-literal $REPLY $holder

variant link-absolute; ln -s /etc/hosts $REPLY/assets/hosts
expect "link to an absolute path" 1 link-outside-tree $REPLY
variant link-escape; ln -s ../../elsewhere $REPLY/assets/up
expect "link out of the tree" 1 link-outside-tree $REPLY
variant link-literal; ln -s ../$canary/notes.md $REPLY/assets/notes.md
expect "literal in a link target" 1 "private-literal (in the link target)" $REPLY $canary
variant link-home; ln -s ..$home $REPLY/assets/proj
expect "home path in a link target" 1 "home-path (in the link target)" $REPLY "someone"

variant large; mkfile -n 51m $REPLY/assets/big.bin
expect "file over 50 MB" 1 large-file $REPLY

# Planning and process material: one case per family of names, then real code whose names come close.
for p in docs/notes.md docs/guides/setup.md \
         harness/roadmap.md assets/Roadmap-labels.json Sources/decisions.md harness/pending-decisions.md \
         Tests/Feasibility.md scripts/progress-log.md harness/plan-line.json docs/feature-priorities.md \
         harness/m3-sitting.md harness/dogfood/README.md harness/dogfood.zsh Sources/DogfoodRun.swift \
         research/notes.md harness/research/notes.md Sources/.beads/issues.jsonl \
         harness/exit/M1.json harness/exit.zsh harness/manual.zsh scripts/bead_id.zsh scripts/progress.py \
         scripts/render_roadmap.py scripts/roadmap_to_beads.py \
         harness/exit2/a.md harness/brainstorm/x.dat scripts/ideas/b.dat "scripts/my plan notes.md" scripts/TODO.md \
         scripts/milestone-exit.md newdir/NOTES.txt harness/notes.rst harness/fixtures/notes/other.md Sources/Todo/x.swift; do
  variant planning; mkdir -p $REPLY/${p:h}; print x > $REPLY/$p
  expect "planning $p" 1 planning-path $REPLY
done
# Planning citations: the decision log's file name and the planning phrases fail in any text file; the user in the
# ordinary sense, and the export's own list files, pass.
for phrase in "see docs/decisions.md, 2026-12-23" "Adding a case needs an entry in decisions.md" "the user's ruling of 2026-12-26" \
              "The user's choice was option A" "the user chose the cap" "the 15 frozen by the user" "The user removed it" \
              "the user ruled on it" "a user pick" "the user decided" "the decided one" "The Coordinator's default stays" \
              "chosen by the user on 2026-12-23"; do
  variant citation; print -r -- "// $phrase" > $REPLY/Sources/note.swift
  expect "citation: $phrase" 1 planning-citation $REPLY
done
variant citation-md; print -r -- "Rules from DECISIONS.MD apply." > $REPLY/README.md
expect "citation in another case" 1 planning-citation $REPLY
variant citation-ordinary
print -r -- "// Offstage was quit by the user. The chrome the user asked for. The user's screen. The person decided to stop; the users of the decision log." > $REPLY/Sources/note.swift
print -r -- "// A window coordinator's presenter orders it in. PersonWindowCoordinator default." >> $REPLY/Sources/note.swift
expect "the user in the ordinary sense passes" 0 "" $REPLY
variant citation-lists; mkdir -p $REPLY/scripts/public-export
print -r -- "# Raw results (docs/decisions.md, the user's ruling)" > $REPLY/scripts/public-export/exclude
print -r -- "# docs/decisions.md" > $REPLY/scripts/public-export/allowlist
expect "the export's allowlist and exclude files are exempt" 0 "" $REPLY

# Citations of docs the export leaves out: by path (any name, listed or not in the checkout), by bare file name (a
# name the checkout holds in docs/), in any case; the published docs/architecture.md and a similar name pass.
for phrase in "see docs/roadmap.md, section 3" "(docs/Feature-Priorities.md section 6)" "docs/made-up-notes.md" \
              "per docs/guides/setup.md" "as feature-priorities.md says" "Roadmap.md lists it" "see (native-app-research.md)"; do
  variant doc-citation; print -r -- "// $phrase" > $REPLY/Sources/note.swift
  expect "doc citation: $phrase" 1 planning-citation $REPLY
done
variant doc-citation-ok
print -r -- "// See docs/architecture.md, Tabs. The roadmap-notes.md fixture and harness/roadmap.md path; README.md; xroadmap.md." > $REPLY/Sources/note.swift
expect "docs/architecture.md and look-alike names pass" 0 "" $REPLY

# Citations of any other repository path the export leaves out: derived from the files this checkout tracks. A whole
# top-level folder the export leaves out is refused with anything after it; a folder or file inside a published
# folder is refused by name; published paths, the output folders the scripts recreate, look-alike names and the
# prose word "research" pass. (Uses this checkout's tracked files, so it needs git.)
tracked_dead=$(git -C $root ls-files -- research spikes harness/exit scripts/progress.py harness/exit.zsh | head -1)
if [[ -n $tracked_dead ]]; then
  for phrase in "see spikes/01-hidden-input/README.md for the numbers" "(research/notes, section 2)" "spikes/made-up/x.swift" \
                "checklist in harness/exit/M1.json" "run harness/exit.zsh M1" "scripts/progress.py reads it" "see CLAUDE.md"; do
    variant path-citation; print -r -- "// $phrase" > $REPLY/Sources/note.swift
    expect "path citation: $phrase" 1 planning-citation $REPLY
  done
  variant path-citation-ok
  print -r -- "// See harness/bench.md, scripts/check-spelling.zsh, Sources/WebKitEngine and docs/architecture.md. Results go to harness/results/gate/r.json and harness/corpus/data/. The research notes and the spikes; harness/exit-code.txt; myspikes/x." > $REPLY/Sources/note.swift
  expect "published paths, output folders and look-alikes pass" 0 "" $REPLY
else
  print -u2 "note: no tracked unpublished paths here; the path-citation cases are skipped"
fi

variant prose-listed; print x > $REPLY/harness/bench.md
expect "a listed prose file passes" 0 "" $REPLY
variant link-planning; mkdir -p $REPLY/harness $REPLY/scripts; print x > $REPLY/harness/exit.zsh; ln -s ../harness/exit.zsh $REPLY/scripts/lnk
expect "link to a planning path" 1 planning-path-link $REPLY
variant link-dangling; ln -s ../docs/missing.md $REPLY/assets/gone
expect "dangling link" 1 link-dangling $REPLY
variant research-code; mkdir -p $REPLY/Sources/Research; print x > $REPLY/Sources/Research/a.swift
expect "a code folder named Research passes" 0 "" $REPLY
variant real-names
for p in Sources/OffstageEngine/ScriptEvaluation.swift Sources/WebKitEngine/InteractionPlan.swift \
         Tests/WebKitEngineTests/InteractionPlanTests.swift Sources/HostShell/ExitStatus.swift harness/manual-notes/x.dat \
         scripts/progress-bar.zsh Tests/ResearchTests/x.swift; do
  mkdir -p $REPLY/${p:h}; print x > $REPLY/$p
done
expect "real code with names close to planning ones" 0 "" $REPLY

out=$($check --patterns $work/missing.txt $clean 2>&1); (( $? == 2 )) && pass || fail "a missing --patterns file is not a usage error"

print "check-public-tree selftest: $passed passed, $failed failed"
(( failed == 0 ))
