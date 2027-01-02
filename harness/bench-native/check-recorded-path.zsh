#!/bin/zsh
# Checks recordedPath and benchRepositoryRoot (Sources/RecordedPath.swift): the pages file goes into a result row
# relative to the repository root, or as a bare file name. Exit 0 when every case holds.
set -euo pipefail
here=${0:A:h}
scratch=$(mktemp -d ${TMPDIR:-/tmp}/recorded-path.XXXXXX)
trap 'rm -rf $scratch' EXIT
cat > $scratch/main.swift <<'SWIFT'
import Foundation
var failures = 0
func expect(_ got: String?, _ want: String?, _ label: String) {
    if got == want { print("ok    \(label)") } else { print("FAIL  \(label): got \(got ?? "nil"), want \(want ?? "nil")"); failures += 1 }
}
expect(recordedPath("/private/tmp/repo/harness/corpus/pages.local.json", repositoryRoot: "/private/tmp/repo"),
       "harness/corpus/pages.local.json", "inside the repository")
expect(recordedPath("/private/tmp/repo/harness/../harness/corpus/p.json", repositoryRoot: "/private/tmp/repo/"),
       "harness/corpus/p.json", "dot segments and a trailing slash")
expect(recordedPath("/private/tmp/elsewhere/pages.json", repositoryRoot: "/private/tmp/repo"), "pages.json", "outside the repository")
expect(recordedPath("/private/tmp/repository2/pages.json", repositoryRoot: "/private/tmp/repo"), "pages.json", "a sibling with the same prefix")
expect(recordedPath("/private/tmp/repo/pages.json", repositoryRoot: nil), "pages.json", "no root known")
expect(benchRepositoryRoot(executablePath: "/private/tmp/repo/build/bench-native/memory-bench"), "/private/tmp/repo", "root from the binary")
expect(benchRepositoryRoot(executablePath: "/usr/local/bin/memory-bench"), nil, "a binary elsewhere")
if failures > 0 { exit(1) }
SWIFT
swiftc -O $here/Sources/RecordedPath.swift $scratch/main.swift -o $scratch/check
$scratch/check
