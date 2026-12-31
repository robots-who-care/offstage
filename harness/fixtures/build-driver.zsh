#!/bin/zsh
# Builds the fixture driver. Compiles the hidden-input trial sources (harness/lib/hidden-input,
# spike 1's Sources minus its main.swift, moved there so the public tree builds without the spike folders)
# and harness/lib/spi/* read-only, together with driver/*.swift and the harness beep
# suppression (harness/lib/swift holds other tools' scripts too, so it is named, not globbed).
#
# It also compiles the product's native popup suppression unchanged, so the suite proves the
# shipped code (harness/fixtures/notes/native-popups.md). Those files `import SPIGuard`; here
# that is an empty module: the SPIGuard files those need (the gates and InjectionScope) are compiled
# in too, and driver/SPIGuardShim.swift supplies the remaining names they use.
set -euo pipefail

fixtures_dir=${0:A:h}
root=${fixtures_dir:h:h}
out_dir=$root/build/harness/fixtures
module_dir=$out_dir/modules
mkdir -p $out_dir $module_dir

input_sources=(${root}/harness/lib/hidden-input/*.swift(N))
product_sources=(
  $root/Sources/WebKitEngine/NativePopupSuppression.swift
  $root/Sources/SPIGuard/PopupMenuGate.swift
  $root/Sources/SPIGuard/PopoverGate.swift
  $root/Sources/SPIGuard/InjectionScope.swift
)

print -r -- '// Empty: lets the product files compiled into the driver import SPIGuard.' > $module_dir/SPIGuard.swift
swiftc -parse-as-library -emit-module -module-name SPIGuard \
  -emit-module-path $module_dir/SPIGuard.swiftmodule $module_dir/SPIGuard.swift

swiftc -O -swift-version 5 \
  -I $module_dir \
  -import-objc-header $root/harness/lib/spi/OffstageSPI.h \
  -framework AppKit -framework WebKit \
  $input_sources $root/harness/lib/spi/*.swift $fixtures_dir/driver/*.swift $root/harness/lib/swift/AlertBeepSuppression.swift \
  $product_sources \
  -o $out_dir/fixture-driver

print "built $out_dir/fixture-driver"
