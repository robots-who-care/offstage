#!/bin/zsh
# Builds the native memory benchmark: a copy of spike 2's sources plus corpus,
# silence and invisibility support (see README.md). Output: build/bench-native/.
set -euo pipefail

here=${0:A:h}
root=${here:h:h}
out_dir=$root/build/bench-native
mkdir -p $out_dir

swiftc -O -swift-version 5 \
  -import-objc-header $root/harness/lib/spi/OffstageSPI.h \
  -framework AppKit -framework WebKit \
  $here/Sources/*.swift $root/harness/lib/spi/Async.swift $root/harness/lib/swift/AlertBeepSuppression.swift \
  -o $out_dir/memory-bench
clang -O2 -o $out_dir/disclaim $here/disclaim.c

print "built $out_dir/memory-bench and $out_dir/disclaim"
