#!/bin/zsh
# Does the 1Password SDK's WebAssembly core run under Offstage.app's signing (ofs-1t4.25)? Links the bridge archive
# (build/opbridge/libopbridge.a) into a tiny program, signs it the way scripts/bundle.zsh signs the app (ad hoc,
# hardened runtime, scripts/signing/Offstage.entitlements) under a throwaway identifier, and runs the bridge's
# WebAssembly self-test in it:
#   sdk-core      the SDK's own core through its own loader (patched to wazero's interpreter): must pass
#   interpreter   a tiny function in wazero's interpreter: must pass
#   compiler      a tiny function in wazero's compiler, what the unpatched SDK used: the negative control, which the
#                 kernel must kill (SIGKILL, Code Signature Invalid). If it survives, the program was not really
#                 hardened and the two passes above prove nothing.
# The self-test creates no SDK client and reads no secret, and every run here goes through sandbox-exec with the
# network denied, so nothing can reach 1Password or the network. Before the runs, build-opbridge.zsh verify re-hashes
# the whole vendored tree. The killed control leaves a crash report, which this script deletes when every result was
# as expected (only its own program's reports, written during the run); after a failure it keeps them and names them.
#
#   scripts/check-opbridge-hardened.zsh      exit 0: all three as expected; 1: not; 2: setup failed
set -uo pipefail
zmodload zsh/datetime

root=${0:A:h:h}
archive=$root/build/opbridge/libopbridge.a
header_dir=$root/Sources/COnePasswordBridge/include
entitlements=$root/scripts/signing/Offstage.entitlements
work=$root/build/opbridge-check
program=$work/offstage-opbridge-check
identifier=io.github.robots-who-care.Offstage.opbridge-check
reports=$HOME/Library/Logs/DiagnosticReports

setup_fail() { print -u2 "check-opbridge-hardened.zsh: $1"; exit 2 }

# Homebrew's shims and compiler variables stay out, as in build-opbridge.zsh.
path=(${path:#*/shims*})
unset CC CFLAGS LDFLAGS CPATH C_INCLUDE_PATH LIBRARY_PATH

$root/scripts/build-opbridge.zsh build >/dev/null || setup_fail "the bridge archive did not build (scripts/build-opbridge.zsh build)"
$root/scripts/build-opbridge.zsh verify >/dev/null || setup_fail "the vendored tree or its patches did not verify (scripts/build-opbridge.zsh verify)"
[[ -f $archive ]] || setup_fail "missing $archive"
mkdir -p $work
cat > $work/main.c <<'EOF'
#include <stdio.h>
#include <string.h>
#include "opbridge.h"

int main(int argc, char **argv) {
    if (argc != 2 || strlen(argv[1]) > 32) return 64;
    char request[64];
    snprintf(request, sizeof request, "{\"runtime\":\"%s\"}", argv[1]);
    char *response = NULL;
    opbridge_status status = opbridge_wasm_self_test(request, &response);
    printf("%s\n", response ? response : "(no response)");
    opbridge_free_string(response);
    return status == OPBRIDGE_OK ? 0 : 1;
}
EOF
/usr/bin/clang -O2 -mmacosx-version-min=27.0 -I$header_dir $work/main.c $archive \
  -framework CoreFoundation -framework Security -lresolv -o $program 2>$work/link.log \
  || { cat $work/link.log >&2; setup_fail "the check program did not link" }
codesign --force --sign - --options runtime --identifier $identifier --entitlements $entitlements $program 2>$work/sign.log \
  || { cat $work/sign.log >&2; setup_fail "codesign failed" }
signing=$(codesign -dv $program 2>&1)
[[ $signing =~ 'flags=0x[0-9a-f]+\([^)]*runtime' ]] || setup_fail "the check program is not signed with hardened runtime"

# Everything allowed but the network. sandbox-exec execs the program, so its exit status (137 for the kill) comes back.
offline_profile='(version 1) (allow default) (deny network*)'
started=$EPOCHSECONDS
failures=0
for runtime in sdk-core interpreter compiler; do
  output=$(/usr/bin/sandbox-exec -p $offline_profile $program $runtime 2>&1)
  code=$?
  if [[ $runtime == compiler ]]; then
    if (( code == 137 )); then
      print "ok    compiler     killed by the kernel (exit 137), as it must be under hardened runtime"
    else
      print "FAIL  compiler     exit $code, expected 137: the program is not hardened the way the app is, so the passes prove nothing"
      (( failures++ ))
    fi
  elif (( code == 0 )); then
    print "ok    ${(r:12:)runtime} $output"
  else
    print "FAIL  ${(r:12:)runtime} exit $code: $output"
    (( failures++ ))
  fi
done

# The control's crash report: only this program's, only from this run. ReportCrash writes it a few seconds after
# the kill, so wait for it (up to 20 s) before deleting.
ours() { local report; for report in $reports/offstage-opbridge-check-*.ips(N); do (( $(stat -f %m $report) >= started )) && print -r -- $report; done }
for _ in {1..80}; do [[ -n $(ours) ]] && break; sleep 0.25; done
sleep 1
if (( failures > 0 )); then
  for report in ${(f)"$(ours)"}; do print "crash report kept: $report"; done
  print "check-opbridge-hardened.zsh: $failures failure(s)"
  exit 1
fi
for report in ${(f)"$(ours)"}; do rm -f $report; done
[[ -z $(ours) ]] || print -u2 "check-opbridge-hardened.zsh: could not delete the control's crash report in $reports"
print "check-opbridge-hardened.zsh: the SDK's core runs under the app's signing"
