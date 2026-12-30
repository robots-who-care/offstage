#!/bin/zsh
# Assembles and signs build/Offstage.app from the SwiftPM release build.
#
# Usage: scripts/bundle.zsh [dev|adhoc]     (default dev)
#   dev:   signs with the Apple Development identity in the login keychain. Rebuilds keep launching
#          through the registered launch agent with no re-registration (spike 5a).
#   adhoc: signs with `codesign -s -`. A rebuild changes the cdhash launchd pinned, so the launch
#          breaks until `Offstage --register` repairs the registration, which takes about 17 s: launchd
#          refuses the first launch and updates its constraint, and the registrar waits 15 s for that
#          before registering again (ofs-7cz.19).
#
# Environment:
#   BUILD_NUMBER  CFBundleVersion, an integer (default 1). A new number changes the code hash even
#                 when the binary is identical, the way an upgrade would.
#   VERSION       CFBundleShortVersionString (default 0.0.1).
#   SKIP_BUILD    set to 1 to reuse build/swiftpm/release instead of running the SwiftPM build.
#
# Contents of the bundle:
#   Contents/MacOS/Offstage, Contents/MacOS/offstage-mcp   the app and the relay helper
#   Contents/Info.plist                                    LSUIElement, NSLocalNetworkUsageDescription, NSAppTransportSecurity (web content may load http pages)
#   Contents/Library/LaunchAgents/<label>.plist            the agent with MachServices
#   Contents/Resources/Acknowledgements.txt                ISC notices, the public suffix list's MPL-2.0 notice, dependency licenses
#                                                          and the 1Password bridge's Go notices
#   Contents/Resources/AppIcon.icns                        the app icon (assets/appicon, made by scripts/make-appicon.zsh)
#   Contents/Resources/AppIconBeamOff.png                  the app icon with its beam off, for Settings' About pane (same script)
#   Contents/Resources/LICENSE.txt                         Offstage's own licence (LICENSE), which the About pane names and shows
#   Contents/Resources/MenubarSpotlight.svg                the status item glyph (Lucide spotlight)
#   Contents/Resources/MenubarSpotlightFilled.svg          the filled glyph for the acting and needs-you states
#   Contents/Resources/helper-signature.json               the helper's identifier and cdhash
#
# A running app is stopped after a successful bundle so the next call runs the new build (ofs-ueh).
# Every name comes from `offstage-mcp --identifiers`, which prints Sources/OffstageIdentity, the
# one place they are defined. Signing runs inside out (helper, then app), both with hardened runtime and
# without App Sandbox. Only the app gets an entitlement, scripts/signing/Offstage.entitlements (library
# validation off, for 1Password's library and the dev gate dylib); the helper gets none (ofs-1t4.24).
set -euo pipefail

root=${0:A:h:h}
source $root/scripts/lib/app-lock.zsh
source $root/scripts/lib/app-process.zsh
hold_app_lock ${0:A} "$@"
signing_mode=${1:-dev}
build_number=${BUILD_NUMBER:-1}
version=${VERSION:-0.0.1}
release=$root/build/swiftpm/release
app=$root/build/Offstage.app
contents=$app/Contents

# Packages linked into the app. Each one's LICENSE and NOTICE text goes into the Acknowledgements.
# scripts/check-acknowledgements.zsh fails the bundle when a resolved package reaches the binaries
# (by `nm`) and is missing here, so a new dependency cannot ship without its notice.
linked_packages=(swift-sdk swift-system swift-log swift-crypto Yams)

fail() {
  print -u2 "bundle.zsh: $1"
  exit 1
}

# Prints the identity to pass to `codesign --sign`.
signing_identity() {
  case $signing_mode in
    adhoc) print -- - ;;
    dev)
      local identity=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
      [[ -n $identity ]] || fail "no Apple Development identity (security find-identity -v -p codesigning)"
      print -- $identity
      ;;
    *) fail "unknown signing mode '$signing_mode' (use dev or adhoc)" ;;
  esac
}

# Writes the Info.plist from the identifiers.
write_info_plist() {
  jq -n --arg id $bundle_id --arg exe $app_executable --arg version $version --arg build $build_number '{
    CFBundleIdentifier: $id,
    CFBundleName: "Offstage",
    CFBundleDisplayName: "Offstage",
    CFBundleExecutable: $exe,
    CFBundleIconFile: "AppIcon",
    CFBundlePackageType: "APPL",
    CFBundleInfoDictionaryVersion: "6.0",
    CFBundleShortVersionString: $version,
    CFBundleVersion: $build,
    LSMinimumSystemVersion: "27.0",
    LSUIElement: true,
    NSLocalNetworkUsageDescription: "Offstage reaches devices on your local network when an agent opens a local address in a browser session.",
    NSAppTransportSecurity: {NSAllowsArbitraryLoadsInWebContent: true}
  }' | plutil -convert xml1 -o $contents/Info.plist -- -
}

# Writes the LaunchAgent plist: on-demand launch through the Mach service, as in spike 5a.
write_launch_agent_plist() {
  jq -n --arg label $agent_label --arg program Contents/MacOS/$app_executable \
        --arg service $mach_service --arg bundle $bundle_id '{
    Label: $label,
    BundleProgram: $program,
    MachServices: {($service): true},
    LimitLoadToSessionType: "Aqua",
    ProcessType: "Interactive",
    AssociatedBundleIdentifiers: [$bundle]
  }' | plutil -convert xml1 -o $contents/Library/LaunchAgents/$agent_plist_name -- -
}

# Concatenates the license texts the shipped binaries are bound to.
write_acknowledgements() {
  local output=$contents/Resources/Acknowledgements.txt
  local opbridge_notices=$root/build/opbridge/notices.txt
  [[ -s $opbridge_notices ]] || fail "missing $opbridge_notices (scripts/build-opbridge.zsh build writes it; the app links the 1Password bridge)"
  # The public suffix list the Credentials module compiles in (ofs-57v.4): MPL-2.0, whose section 3.2 asks that
  # recipients of the binary be told where its source form is.
  local psl=$root/Sources/Credentials/PublicSuffixData
  local psl_version=$(jq -r .version $psl/pin.json) psl_commit=$(jq -r .commit $psl/pin.json)
  [[ -s $psl/LICENSE && $psl_version != null && $psl_commit != null ]] || fail "missing $psl/LICENSE or the version and commit in $psl/pin.json"
  {
    print "Offstage uses the following open-source software and assets."
    print
    print "================================================================"
    print "Lucide icons (menu bar glyph), ISC License"
    print "================================================================"
    cat $root/assets/menubar/LICENSE-lucide.txt
    print
    print "================================================================"
    print "Lucide Extended icons (menu bar glyph), ISC License"
    print "================================================================"
    cat $root/assets/menubar/LICENSE-lucide-extended.txt
    print
    print "================================================================"
    print "Public Suffix List (matching saved logins to sites), Mozilla Public License 2.0"
    print "================================================================"
    print "Offstage includes data from the Public Suffix List, https://publicsuffix.org/, version $psl_version"
    print "(publicsuffix/list commit $psl_commit), compiled into the app. Its Source Code Form is"
    print "https://publicsuffix.org/list/public_suffix_list.dat; the copy Offstage compiles is"
    print "Sources/Credentials/PublicSuffixData/public_suffix_list.dat in Offstage's source"
    print "(https://github.com/robots-who-care/offstage), the list's rules with its other comments removed."
    print "This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of"
    print "the MPL was not distributed with this file, You can obtain one at https://mozilla.org/MPL/2.0/."
    print
    cat $psl/LICENSE
    # The 1Password bridge (ofs-57v.1), which the app links (ofs-57v.2): Go's and every vendored Go module's license
    # texts, written by scripts/build-opbridge.zsh, which fails when a module has none. check-acknowledgements.zsh does
    # not see Go modules, so the checks below the file do.
    print
    cat $opbridge_notices
    local package license_file
    for package in $linked_packages; do
      local checkout=$root/build/swiftpm/checkouts/$package
      for license_file in $checkout/LICENSE(N) $checkout/LICENSE.txt(N) $checkout/NOTICE.txt(N); do
        print
        print "================================================================"
        print "$package: ${license_file:t}"
        print "================================================================"
        cat $license_file
      done
    done
  } > $output
  [[ -s $output ]] || fail "empty Acknowledgements"
  rg -q '^Public Suffix List \(matching saved logins to sites\), Mozilla Public License 2\.0$' $output || fail "no public suffix list notice"
  rg -q '^Mozilla Public License Version 2\.0$' $output || fail "no MPL-2.0 text for the public suffix list"
  for package in $linked_packages; do
    rg -q -F "$package:" $output || fail "no license text found for $package"
  done
  # The Go side: the toolchain's notice and the SDK's, as build-opbridge.zsh notices writes them.
  rg -q '^Go go[0-9.]+ \(standard library and runtime\): LICENSE$' $output || fail "no Go license text from $opbridge_notices"
  rg -q '^github\.com/1password/onepassword-sdk-go v[0-9.]+: LICENSE$' $output || fail "no 1Password SDK license text from $opbridge_notices"
}

# Prints "Identifier=..., CDHash=..., TeamIdentifier=..." lines for a signed binary.
signature_fields() {
  codesign -dvvv $1 2>&1 | rg '^(Identifier|CDHash|TeamIdentifier)='
}

# Records the helper's signing identifier and cdhash for the app's peer check.
write_helper_signature() {
  local helper=$contents/MacOS/$helper_executable
  local fields=$(signature_fields $helper)
  jq -n --arg identifier ${${(M)${(f)fields}:#Identifier=*}#Identifier=} \
        --arg cdhash ${${(M)${(f)fields}:#CDHash=*}#CDHash=} \
        --arg team ${${(M)${(f)fields}:#TeamIdentifier=*}#TeamIdentifier=} \
        --arg mode $signing_mode --arg build $build_number \
        '{identifier: $identifier, cdhash: $cdhash, team: (if $team == "not set" then null else $team end),
          signing: $mode, buildNumber: $build}' > $contents/Resources/helper-signature.json
}

identity=$(signing_identity)
[[ $build_number == <-> ]] || fail "BUILD_NUMBER must be an integer, got '$build_number'"
(( $+commands[jq] )) || fail "jq is required"

if [[ ${SKIP_BUILD:-0} != 1 ]]; then
  $root/scripts/swiftpm.zsh build >&2
fi
for executable in Offstage offstage-mcp; do
  [[ -x $release/$executable ]] || fail "missing $release/$executable; run scripts/swiftpm.zsh build"
done

$root/scripts/check-acknowledgements.zsh $linked_packages >&2 || exit 1

identifiers=$($release/offstage-mcp --identifiers)
bundle_id=$(jq -r .bundleIdentifier <<< $identifiers)
helper_id=$(jq -r .helperIdentifier <<< $identifiers)
mach_service=$(jq -r .machServiceName <<< $identifiers)
agent_label=$(jq -r .launchAgentLabel <<< $identifiers)
agent_plist_name=$(jq -r .launchAgentPlistName <<< $identifiers)
app_executable=$(jq -r .appExecutableName <<< $identifiers)
helper_executable=$(jq -r .helperExecutableName <<< $identifiers)

rm -rf $app
mkdir -p $contents/MacOS $contents/Library/LaunchAgents $contents/Resources
cp $release/Offstage $contents/MacOS/$app_executable
cp $release/offstage-mcp $contents/MacOS/$helper_executable
# SwiftPM resource bundles (swift-crypto's privacy manifest) sit where Bundle.module looks first.
for resource_bundle in $release/*.bundle(N); do
  cp -R $resource_bundle $contents/Resources/
done

# The name is StatusGlyph.resourceName in Sources/HostShell; the app loads the file as a template image.
cp $root/assets/menubar/lucide-spotlight.svg $contents/Resources/MenubarSpotlight.svg
cp $root/assets/menubar/lucide-extended-spotlight-filled.svg $contents/Resources/MenubarSpotlightFilled.svg
# CFBundleIconFile names it; notifications, Login Items and Settings' About pane show it (ofs-ml8.20).
cp $root/assets/appicon/AppIcon.icns $contents/Resources/AppIcon.icns
# The About pane (ofs-ml8.22): the icon with its beam off (AboutResources.beamOffIconName in Sources/HostShell), and the
# licence the pane names and shows (AboutResources.licenseName).
cp $root/assets/appicon/AppIconBeamOff.png $contents/Resources/AppIconBeamOff.png
cp $root/LICENSE $contents/Resources/LICENSE.txt

write_info_plist
write_launch_agent_plist
write_acknowledgements
plutil -lint $contents/Info.plist $contents/Library/LaunchAgents/$agent_plist_name >&2

# Inside out: the helper first, with the identifier the app's peer check names, then the app
# (whose identifier is the bundle id from Info.plist). The helper's cdhash is recorded between
# the two so that the file sits inside the app's seal.
codesign --force --sign $identity --timestamp=none --options runtime --identifier $helper_id $contents/MacOS/$helper_executable
write_helper_signature
codesign --force --sign $identity --timestamp=none --options runtime --entitlements $root/scripts/signing/Offstage.entitlements $app
codesign --verify --deep --strict $app

# A running app still has the old binary mapped and keeps answering with it. Stop the job inside the
# lock (taken above); launchd starts the new build on the next request (ofs-ueh).
stop_agent_job $agent_label || fail "could not stop the running app"

print "built: $app ($signing_mode, build $build_number)" >&2
signature_fields $app >&2
cat $contents/Resources/helper-signature.json
