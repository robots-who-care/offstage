#!/bin/zsh
# Fails when a Package.resolved package contributes symbols to the app or the helper and is not in
# the list of packages whose notices go into Acknowledgements.txt (ofs-b0m).
#
# Usage: scripts/check-acknowledgements.zsh <listed-package>...
#   The names are checkout directory names under build/swiftpm/checkouts (case-insensitive), the
#   same list scripts/bundle.zsh builds the notices from. Needs the release build.
#
# A package contributes when either
#   1. a third-party module object in build/swiftpm/release (one that is not a first-party
#      Sources/ target) defines a symbol that `nm` also finds defined in Offstage or offstage-mcp, or
#   2. a Swift module named after one of the package's Sources/ directories has mangled symbols
#      (`$s<length><name>`) in either binary.
# Rule 1 finds C modules and renamed modules (System is built as SystemPackage); rule 2 finds
# packages whose objects are not in the release folder.
#
# Environment: CHECK_ACK_RELEASE and CHECK_ACK_CHECKOUTS override the build folders (for tests).
set -uo pipefail
export LC_ALL=C

root=${0:A:h:h}
release=${CHECK_ACK_RELEASE:-$root/build/swiftpm/release}
checkouts=${CHECK_ACK_CHECKOUTS:-$root/build/swiftpm/checkouts}
listed=(${(L)@})

fail() {
  print -u2 "check-acknowledgements.zsh: $1"
  exit 1
}

[[ -d $release && -d $checkouts ]] || fail "no release build under $release; run scripts/swiftpm.zsh build"
(( $# > 0 )) || fail "no listed packages given"
for binary in Offstage offstage-mcp; do
  [[ -x $release/$binary ]] || fail "missing $release/$binary; run scripts/swiftpm.zsh build"
done

workdir=$(mktemp -d)
trap 'rm -rf $workdir' EXIT

# Defined global symbols of both binaries, sorted, one per line.
nm -gUj $release/Offstage $release/offstage-mcp 2>/dev/null | sort -u > $workdir/binary-symbols

# The checkout directory of each resolved package, from the repository URL in Package.resolved.
resolved_directories() {
  jq -r '.pins[].location | sub("/$"; "") | sub("\\.git$"; "") | split("/") | last' $root/Package.resolved
}

# Modules built from the repository's own Sources/ folders.
first_party_modules=($root/Sources/*(/N:t))

# Prints the module name of each third-party object whose symbols reach a binary.
modules_with_linked_symbols() {
  local object module
  for object in $release/*.o(N); do
    module=${object:t:r}
    (( ${first_party_modules[(Ie)$module]} )) && continue
    nm -gUj $object 2>/dev/null | sort -u > $workdir/object-symbols
    [[ -n "$(comm -12 $workdir/object-symbols $workdir/binary-symbols | head -n 1)" ]] && print -- $module
  done
}

# Prints the checkout directory that defines `module` as a target or a Sources/ folder.
package_of_module() {
  local module=$1 directory
  for directory in ${(f)"$(resolved_directories)"}; do
    [[ -d $checkouts/$directory/Sources/$module ]] && { print -- $directory; return }
    # A target declaration, not a `.product(name:)` reference (swift-nio depends on SystemPackage).
    rg -q -U "\.target\(\s*name: *\"$module\"" $checkouts/$directory/Package.swift 2>/dev/null && { print -- $directory; return }
  done
}

# Prints each package whose Swift module (named after a Sources/ folder) has symbols in a binary.
packages_with_mangled_symbols() {
  local directory module
  for directory in ${(f)"$(resolved_directories)"}; do
    for module in $checkouts/$directory/Sources/*(/N:t); do
      rg -q -F "\$s${#module}${module}" $workdir/binary-symbols && { print -- $directory; break }
    done
  done
}

typeset -A contributors   # package directory -> how it was found
for module in ${(f)"$(modules_with_linked_symbols)"}; do
  package=$(package_of_module $module)
  [[ -n $package ]] || fail "third-party module $module links into the app, but no resolved package defines it"
  contributors[$package]="module $module"
done
for package in ${(f)"$(packages_with_mangled_symbols)"}; do
  contributors[$package]=${contributors[$package]:-"mangled Swift symbols"}
done

missing=0
for package in ${(k)contributors}; do
  if (( ! ${listed[(Ie)${(L)package}]} )); then
    print -u2 "check-acknowledgements.zsh: $package contributes symbols (${contributors[$package]}) but has no notice in Acknowledgements.txt; add it to linked_packages in scripts/bundle.zsh"
    missing=1
  fi
done
(( missing == 0 )) || exit 1
print "acknowledgements cover all ${#contributors} linked packages: ${(kj: :)contributors}"
