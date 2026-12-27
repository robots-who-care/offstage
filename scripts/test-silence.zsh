#!/bin/zsh
# Acceptance check for hidden-session silence (ofs-faf.26, ofs-285.13): no beeps, and page audio muted.
#
# Usage: scripts/test-silence.zsh        (needs scripts/swiftpm.zsh build first; starts no app)
#
# Runs `offstage-silence-check` four times, each a hidden WebKitEngine session in its own process, with nothing a person
# could see (the check aborts, exit 3, the moment a window of its process is not transparent or meets a display; a live
# tab's parked host window at alpha 0 is allowed, as in the test suite):
#
#   1. control, no suppression: the suppression is withheld for the whole process, including the copy WebViewFactory
#      installs with the first web view (before ofs-285.13 that copy kept the control suppressed, so it counted no alert).
#      The keys and commands must reach the system alert, or the comparison below proves nothing, in both cases:
#      - windowless: unhandled keys and commands into views with no window (the session's web view, a standalone web
#        view, a bare view, -[NSApplication sendEvent:], the end of the responder chain);
#      - live: a tab hosted live in its parked host window (alpha 0, never key), pressed with the seven unbound Meta
#        chords of NSEventInputTests.metaChords through the product's NSEvent route.
#   2. suppression on (what the app installs): 0 alert calls, and the suppression counter equals the control's count,
#      step by step and chord by chord; the session and web view diagnostics show them.
#   3. audio, with the SPI mute and then with it stubbed (OFFSTAGE_SPI_DISABLE), which leaves the public fallback: a
#      silent fixture plays in a hosted but never-shown view. The control (unmuted) must show Core Audio output, or the
#      measurement proves nothing. Muted, the fallback must show none. The SPI mute keeps the stream open and carries
#      silence, so Core Audio cannot show it quiet; there WebKit's own mute report is the check, held across an unmute
#      and re-mute, a navigation and a tab opened later.
#
# The safety rule: a run that presses keys never makes a sound. Every run, the audio runs included, has the sound
# interposer (harness/lib/c/SoundInterposer.c) loaded in its OFFSTAGE_SOUND_LOG mode: it counts every call AppKit makes
# to play the alert, logs its stack and plays nothing. DYLD_INSERT_LIBRARIES goes on the direct exec of the checker (ad
# hoc signed, not hardened); a SIP-protected wrapper (env, nice, caffeinate) would strip it. The checker proves the
# interposer is loaded in its own process before it creates or presses anything (its LOADED line in the log, and the
# alert functions bound to the interposer's image) and otherwise exits 4 having pressed nothing; this script then checks
# the LOADED line for the checker's pid itself. Do not run this script inside caffeinate's or nice's argument list
# either: the checker would refuse.
#
# Exits 1 when any check fails. The fixture's audio is a WAV of all-zero samples.
set -uo pipefail

root=${0:A:h:h}
checker=$root/build/swiftpm/release/offstage-silence-check
work=$root/build/silence-check
interposer=$work/SoundInterposer.dylib
failures=0

check() {
  local description=$1; shift
  if "$@"; then print "PASS $description"; else print "FAIL $description"; failures=$((failures + 1)); fi
}
is_true() { [[ $(jq -r "$1" <<< $report) == true ]] }
equals() { [[ $1 == $2 ]] }

[[ -x $checker ]] || { print -u2 "missing $checker; run scripts/swiftpm.zsh build"; exit 2 }
mkdir -p $work
clang -dynamiclib $root/harness/lib/c/SoundInterposer.c -framework AudioToolbox -framework AppKit \
  -o $interposer || { print -u2 "cannot build the sound interposer"; exit 2 }

# run_checker <name> <checker args...>: one checker run under the interposer. Sets $report (the JSON), $pid,
# $run_status, $sounds (the SOUND records the interposer logged for that pid) and $loaded (true when it logged LOADED for
# that pid).
run_checker() {
  local name=$1; shift
  local log=$work/sound-$name.log errors=$work/stderr-$name.txt out=$work/report-$name.json
  : > $log
  DYLD_INSERT_LIBRARIES=$interposer OFFSTAGE_SOUND_LOG=$log $checker "$@" >$out 2>$errors &
  pid=$!
  wait $pid
  run_status=$?
  report=$(<$out)
  sounds=$(grep -c "^SOUND .* pid=$pid " $log)
  loaded=false
  grep -q "^LOADED pid=$pid " $log && loaded=true
  print "  checker pid $pid exited $run_status; interposer LOADED for it: $loaded; sound calls it logged (none played): $sounds"
  case $run_status in
    3) print "  window abort: $(grep '^ABORT' $errors)" ;;
    4) print "  safety abort, nothing pressed: $(grep '^ABORT' $errors)" ;;
  esac
  [[ -n $report ]] && print -r -- "$report" | jq -r '.failure // empty | "  failure: \(.)"'
}

# The run's per-step table: step, delivered, swallowed by the suppression, logged by the interposer.
print_steps() {
  print -r -- "$report" | jq -r '(.beeps.windowless.steps[], .beeps.live.setup, (.beeps.live.chords[] | .count))
    | "    \(.step): delivered \(.delivered), swallowed \(.suppressed), alert calls \(.interposedSounds)"'
}

# The parked host window, the never-active app and the page's view of each chord, in either run.
check_live_unseen() {
  local run=$1
  check "$run, live: the host window stayed parked (HostWindow, alpha 0, never key) and nothing became key or active" \
    is_true '.beeps.live.hostWindow | .className == "HostWindow" and .alpha == 0 and (.isKey | not) and (.canBecomeKey | not)'
  check "$run, live: no activation and no key window during the case" \
    is_true '.beeps.live.activations == 0 and (.beeps.live.becameKeyOrActive | not)'
  check "$run, live: the page saw each chord as a trusted Meta keydown, through the nsevent route" \
    is_true '[.beeps.live.chords[] | .route == "nsevent" and .pageSawMetaKeydownOnly] | length == 7 and all'
}

# proven <run>: the checker proved the interposer loaded in its own process, and the log has LOADED for its pid.
proven() {
  check "$1: the checker proved the interposer loaded in its own process before it made or pressed anything (LOADED pid=$pid)" \
    eval '[[ $run_status != 4 && $loaded == true ]] && is_true ".interposer.pid == $pid"'
}

print -- "--- 1. control: suppression withheld, the beeps must happen (silently, into the interposer)"
run_checker control --skip-audio --no-suppression
control=$report
control_sounds=$sounds
proven control
if [[ -n $report && $(jq -r '.beeps != null' <<< $report) == true ]]; then
  print_steps
  check "control: no beep suppression was installed anywhere in the process" is_true '.beeps.suppressionInstalled == false'
  control_windowless=$(jq '.beeps.windowless.interposedSounds' <<< $report)
  control_live=$(jq '.beeps.live.interposedSounds' <<< $report)
  check "control, windowless: AppKit asked for the alert sound ($control_windowless calls, none played)" test $control_windowless -gt 0
  check "control, live: each of the 7 unbound chords asked for the alert once ($control_live calls, none played)" \
    is_true '[.beeps.live.chords[] | .count.interposedSounds == 1] | length == 7 and all'
  check "control, live: the focus click and plain keys asked for nothing" is_true '.beeps.live.setup.interposedSounds == 0'
  check "control: the interposer's log for the checker ($control_sounds) agrees with the checker's own count" \
    is_true ".beeps.interposedSounds == $control_sounds"
  check_live_unseen control
  # Frames 2-4 of the last record: the alert's caller chain (NSBeep <- -[NSApplication sendEvent:] <- WebViewImpl::doneWithKeyEvent).
  last_path=$(awk '/^SOUND /{f=""; n=0; next} /^end$/{print f; next} {n++; if (n>=3 && n<=5) {s=$4; for (i=5; i<=NF && $i != "+"; i++) s=s " " $i; f=f (f=="" ? "" : " <- ") s}}' $work/sound-control.log | tail -1)
  print "  the last alert's path (a live chord): $last_path"
else
  print "FAIL control: the checker reported nothing"; failures=$((failures + 1))
fi

print -- "--- 2. suppression on"
run_checker suppressed --skip-audio
proven suppressed
if [[ -n $report && $(jq -r '.beeps != null' <<< $report) == true ]]; then
  print_steps
  check "suppressed: the suppression was installed" is_true '.beeps.suppressionInstalled == true'
  check "suppressed: AppKit asked for the alert sound 0 times (interposer log $sounds, checker $(jq '.beeps.interposedSounds' <<< $report))" \
    eval '(( sounds == 0 )) && is_true ".beeps.interposedSounds == 0"'
  check "suppressed, windowless: the counter swallowed as many as the control played, step by step (${control_windowless:-?})" \
    equals "$(jq -c '[.beeps.windowless.steps[] | {step, n: .suppressed}]' <<< $report)" \
           "$(jq -c '[.beeps.windowless.steps[] | {step, n: .interposedSounds}]' <<< $control)"
  check "suppressed, live: the counter swallowed as many as the control played, chord by chord (${control_live:-?})" \
    equals "$(jq -c '[.beeps.live.setup, (.beeps.live.chords[] | .count) | {step, n: .suppressed}]' <<< $report)" \
           "$(jq -c '[.beeps.live.setup, (.beeps.live.chords[] | .count) | {step, n: .interposedSounds}]' <<< $control)"
  check "suppressed: the session diagnostics count them (windowless $(jq '.beeps.windowless.sessionDiagnostics.beepsSuppressed' <<< $report), live $(jq '.beeps.live.sessionDiagnostics.beepsSuppressed' <<< $report) of 7)" \
    is_true '.beeps.windowless.sessionDiagnostics.beepsSuppressed > 0 and .beeps.live.sessionDiagnostics.beepsSuppressed == 7 and .beeps.live.viewSuppressed == 7'
  check "suppressed: the standalone web view's count is above 0" is_true '.beeps.windowless.standaloneWebViewSuppressed > 0'
  check_live_unseen suppressed
else
  print "FAIL suppressed: the checker reported nothing"; failures=$((failures + 1))
fi

for mode in "SPI mute" "public fallback"; do
  print -- "--- 3. audio, $mode"
  if [[ $mode == "SPI mute" ]]; then unset OFFSTAGE_SPI_DISABLE; else export OFFSTAGE_SPI_DISABLE='-[WKWebView _setPageMuted:]'; fi
  run_checker "audio-${mode// /-}" --skip-beeps
  proven "audio ($mode)"
  if [[ -n $report && $(jq -r '.audio != null' <<< $report) == true ]]; then
    print -r -- "$report" | jq -c '.audio | {muteMethod, tabOpenedWhileMutedStaysMuted, streamStaysOpenWhileMuted}, (.observations[] | {phase, isSessionMuted, webKitReportsMuted, pageAudioState, pidsRunningOutput, secondsUntilOpen, secondsUntilQuiet, isAsExpected})'
    check "audio ($mode): muted as required in every phase, unmuted control runs output" is_true '.audio.passed'
    check "audio ($mode): AppKit asked for no alert sound (interposer log $sounds)" eval '(( sounds == 0 ))'
  else
    print "FAIL audio ($mode): the checker reported nothing"; failures=$((failures + 1))
  fi
done
unset OFFSTAGE_SPI_DISABLE

print "failures: $failures"
(( failures == 0 ))
