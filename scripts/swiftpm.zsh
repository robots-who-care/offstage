#!/bin/zsh
# Runs SwiftPM on the product package with the scratch path under build/ and at low priority.
#
# Usage: scripts/swiftpm.zsh build [swift build args...]   (adds -c release --disable-sandbox)
#        scripts/swiftpm.zsh test  [swift test args...]
#
# The dev build (ofs-57v.3): both commands pass `--traits DevFixtureProvider`, which links the fixture credential
# provider (Sources/FixtureCredentials, harness/fixtures/creds.json) into the app and compiles the app's
# `#if DevFixtureProvider` code: the dev hook `offstage-mcp --dev-credential-provider` that switches to it. This wrapper
# is the only command that asks for the trait. The package has no default traits, so any build that does not ask (the
# Homebrew formula's plain `swift build`, a hand-run `swift build`) carries no fixture code; the formula configuration
# is checked by scripts/check-no-fixture-provider.zsh. Never pass `--enable-all-traits` to a build meant for users.
#
# Two Command Line Tools workarounds (Swift 6.4, seen 2026-12-17):
#   - The scratch path is always passed. A `.build -> build/swiftpm` symlink would let a plain
#     `swift build` land in build/, but with it `swift test` cannot find the swift-testing
#     macro plugin at all.
#   - `swift test` loads the swift-testing macro plugin explicitly. Without it, about half of
#     the incremental test builds that reuse the on-disk build description fail with "plugin
#     for module 'TestingMacros' not found" (6 of 13 runs); with it, 6 of 6 passed.
# SWIFTPM_JOBS sets -j (default 4: three worktree streams building at once stay near the 10 cores; set 8 for a lone
# build, and never build while a measurement runs).
#
# The sound guard (test only, 2026-12-26): every test process runs with the sound interposer
# (harness/lib/c/SoundInterposer.c) loaded, so no test can play the system alert on the user's Mac,
# and any alert a test asks for fails the run with the call's stack. Tests must be silent, and a
# beep the suppression misses is otherwise invisible to them (ofs-285.14: seven per full run went
# unnoticed). DYLD_INSERT_LIBRARIES does not survive a SIP-protected binary (/usr/bin/swift, nice,
# caffeinate), so swift-test is run from the toolchain directly and the priority is lowered with
# renice; wrapping this script in caffeinate stays fine. OFFSTAGE_SOUND_GUARD=0 turns it off.
#
# The 1Password bridge (ofs-57v.1): both commands first run scripts/build-opbridge.zsh build, which compiles the Go
# c-archive build/opbridge/libopbridge.a that the COnePasswordBridge target links. It is offline, takes well under a
# second when nothing changed, prints to stderr only, and fails with a clear message when Go is missing. The app links
# the bridge (ofs-57v.2), so a bridge that does not build fails the build as it fails the tests.
set -euo pipefail

root=${0:A:h:h}
command=${1:?usage: swiftpm.zsh build|test [args...]}
shift

toolchain=${$(xcode-select -p)}
# The dev configuration's trait; one scratch path keeps one configuration, so a build without it would rebuild every
# module and replace the dev binaries.
dev_traits=(--traits DevFixtureProvider)
common=(--package-path $root --scratch-path $root/build/swiftpm -j ${SWIFTPM_JOBS:-4} $dev_traits)
testing_macros=$toolchain/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib

run_tests() {
  local test_args=($common -Xswiftc -load-plugin-library -Xswiftc $testing_macros "$@")
  if [[ ${OFFSTAGE_SOUND_GUARD:-1} == 0 ]]; then
    exec nice -n 15 swift test $test_args
  fi
  local guard_dir=$root/build/sound-guard
  local interposer=$guard_dir/SoundInterposer.dylib source=$root/harness/lib/c/SoundInterposer.c
  mkdir -p $guard_dir
  if [[ ! -f $interposer || $source -nt $interposer ]]; then
    clang -dynamiclib $source -framework AudioToolbox -framework AppKit -o $interposer \
      || { print -u2 "swiftpm.zsh: cannot build the sound interposer ($source)"; exit 2 }
  fi
  local sound_log=$guard_dir/test-$(date +%Y%m%dT%H%M%S)-$$.log
  : > $sound_log
  renice -n 15 -p $$ > /dev/null 2>&1 || true
  local rc=0
  DYLD_INSERT_LIBRARIES=$interposer OFFSTAGE_SOUND_LOG=$sound_log $toolchain/usr/bin/swift-test $test_args || rc=$?
  local sounds=$(grep -c '^SOUND ' $sound_log || true)
  local loaded=$(grep -c '^LOADED .* name=swiftpm-testing-helper$' $sound_log || true)
  if (( sounds > 0 )); then
    print -u2 "sound guard: FAIL: tests asked for the system alert $sounds time(s); the interposer swallowed them, nothing played."
    print -u2 "sound guard: every call and its stack: $sound_log; the first:"
    sed -n '/^SOUND /,/^end$/p' $sound_log | sed -n '1,16p' >&2
    exit $(( rc == 0 ? 1 : rc ))
  fi
  if (( loaded == 0 )) && (( rc == 0 )); then
    print -u2 "sound guard: WARNING: the interposer loaded into no test process, so this run was not guarded ($sound_log)."
  else
    rm -f $sound_log
  fi
  exit $rc
}

# Before SwiftPM, so a target that links the bridge never links a stale or missing archive.
build_opbridge() {
  $root/scripts/build-opbridge.zsh build >&2 \
    || { print -u2 "swiftpm.zsh: the 1Password bridge archive did not build (scripts/build-opbridge.zsh, above)"; exit 1 }
}

case $command in
  build|test) build_opbridge ;;
esac

case $command in
  build) exec nice -n 15 swift build -c release --disable-sandbox $common "$@" ;;
  test)  run_tests "$@" ;;
  *)     print -u2 "unknown command: $command (use build or test)"; exit 64 ;;
esac
