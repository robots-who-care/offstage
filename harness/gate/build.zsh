#!/bin/zsh
# Builds the input gate with the Command Line Tools; no Xcode needed.
#
#   build.zsh            the standalone binary, build/harness/gate/offstage-gate
#   build.zsh --dylib    the same cases as a dylib the signed app loads, build/harness/gate/offstage-gate.dylib
#                        (unsigned here; gate.zsh --bundle signs it with the app's identity)
#
# The binary links only AlertBeepSuppression.swift from harness/lib/swift: that folder also holds
# standalone tools with their own top-level code (E2EProbe.swift).
# Rebuilds only when the output is older than a source, fixture or header.
# Output goes to build/harness/gate/, which git and the backup ignore.
set -euo pipefail

gate_dir=${0:A:h}
root=${gate_dir:h:h}
out_dir=$root/build/harness/gate
mkdir -p $out_dir

shared_sources=($gate_dir/Sources/*.swift(N) $root/harness/lib/spi/Async.swift)
shared_sources=(${shared_sources:#$gate_dir/Sources/main.swift})
header_inputs=($gate_dir/OffstageGateSPI.h $root/harness/lib/spi/OffstageSPI.h)

# is_stale <output> <inputs...>
is_stale() {
  local output=$1; shift
  [[ -e $output ]] || return 0
  local input
  for input in $@; do
    [[ $input -nt $output ]] && return 0
  done
  return 1
}

build_binary() {
  local binary=$out_dir/offstage-gate
  local inputs=($gate_dir/Sources/*.swift $header_inputs $root/harness/lib/spi/Async.swift $root/harness/lib/swift/AlertBeepSuppression.swift)
  if ! is_stale $binary $inputs; then
    print "gate binary is current: $binary"
    return 0
  fi
  swiftc -O -swift-version 5 \
    -import-objc-header $gate_dir/OffstageGateSPI.h \
    -framework AppKit -framework WebKit -framework Network \
    $gate_dir/Sources/*.swift $root/harness/lib/spi/Async.swift $root/harness/lib/swift/AlertBeepSuppression.swift \
    -o $binary
  print "built $binary"
}

build_dylib() {
  local dylib=$out_dir/offstage-gate.dylib
  if ! is_stale $dylib $shared_sources $header_inputs; then
    print "gate dylib is current: $dylib"
    return 0
  fi
  swiftc -O -swift-version 5 -emit-library -module-name OffstageGate \
    -import-objc-header $gate_dir/OffstageGateSPI.h \
    -framework AppKit -framework WebKit -framework Network \
    $shared_sources \
    -o $dylib
  print "built $dylib"
}

case ${1:-} in
  "") build_binary ;;
  --dylib) build_dylib ;;
  *) print -u2 "usage: build.zsh [--dylib]"; exit 64 ;;
esac
