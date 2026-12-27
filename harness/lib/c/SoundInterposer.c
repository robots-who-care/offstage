// SoundInterposer: a DYLD_INSERT_LIBRARIES library for silence checks. It replaces the calls
// AppKit makes to play the system alert, counts them and plays nothing, so a run that is meant
// to beep (the control case, with suppression off) stays silent for the user.
//
// Two modes:
// - Default: at exit it prints one line to stderr, INTERPOSE alert=<n> system=<n> nsbeep=<n>.
// - OFFSTAGE_SOUND_LOG=<file> (scripts/swiftpm.zsh test, the sound guard; scripts/test-silence.zsh):
//   nothing is printed; each process appends "LOADED pid=<pid> name=<process>" when it starts, and
//   each call appends "SOUND <kind> at <time> pid=<pid> name=<process>", the call's stack, then
//   "end". The guard fails the run when the file has any SOUND line. offstage-silence-check reads
//   its own LOADED line, as one half of its proof that it is interposed, before it presses anything
//   (Sources/offstage-silence-check/SoundInterposerProof.swift).
//
// Build: clang -dynamiclib harness/lib/c/SoundInterposer.c -framework AudioToolbox -framework AppKit -o <out>.dylib
// Only calls that go through a stub are interposed: AppKit's NSBeep reaches the sound server
// through AudioServicesPlayAlertSound(WithCompletion), which is in another image, so it is seen.
// AudioServicesPlaySystemSound(WithCompletion) is counted as "system-sound".
// DYLD_INSERT_LIBRARIES is dropped when a SIP-protected binary runs (/usr/bin/swift, nice,
// caffeinate), so it must be set on the process that starts the tests, after those.
#include <AudioToolbox/AudioToolbox.h>
#include <execinfo.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static int alert_calls, system_calls, nsbeep_calls;
static const char *log_path;

extern void NSBeep(void);

static void report(void) {
    fprintf(stderr, "INTERPOSE alert=%d system=%d nsbeep=%d\n", alert_calls, system_calls, nsbeep_calls);
}

// Appends one line to the guard's log.
static void append(const char *text, size_t length) {
    int fd = open(log_path, O_WRONLY | O_APPEND | O_CREAT, 0600);
    if (fd < 0) return;
    write(fd, text, length);
    close(fd);
}

__attribute__((constructor)) static void install(void) {
    const char *path = getenv("OFFSTAGE_SOUND_LOG");
    if (path && *path) {
        log_path = path;
        // So the guard can tell that the interposer was loaded into the test processes at all.
        char line[256];
        int length = snprintf(line, sizeof line, "LOADED pid=%d name=%s\n", getpid(), getprogname());
        if (length > 0 && length < (int)sizeof line) append(line, (size_t)length);
    } else {
        atexit(report);
    }
}

// Appends one record with the caller's stack to the guard's log (OFFSTAGE_SOUND_LOG mode only).
static void record(const char *kind) {
    if (!log_path) return;
    int fd = open(log_path, O_WRONLY | O_APPEND | O_CREAT, 0600);
    if (fd < 0) return;
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    struct tm local;
    localtime_r(&now.tv_sec, &local);
    char line[256];
    int length = snprintf(line, sizeof line, "SOUND %s at %02d:%02d:%02d.%03ld pid=%d name=%s\n", kind, local.tm_hour,
                          local.tm_min, local.tm_sec, now.tv_nsec / 1000000, getpid(), getprogname());
    if (length > 0) write(fd, line, (size_t)(length < (int)sizeof line ? length : (int)sizeof line - 1));
    void *frames[64];
    int count = backtrace(frames, 64);
    backtrace_symbols_fd(frames, count, fd);
    write(fd, "end\n", 4);
    close(fd);
}

static void replacement_alert_with_completion(SystemSoundID sound, void (^completion)(void)) {
    alert_calls++;
    record("alert");
    if (completion) completion();
}
static void replacement_alert(SystemSoundID sound) {
    alert_calls++;
    record("alert");
}
static void replacement_system_sound(SystemSoundID sound) {
    system_calls++;
    record("system-sound");
}
static void replacement_system_sound_with_completion(SystemSoundID sound, void (^completion)(void)) {
    system_calls++;
    record("system-sound");
    if (completion) completion();
}
static void replacement_nsbeep(void) {
    nsbeep_calls++;
    record("nsbeep");
}

#define INTERPOSE(replacement, original)                                                       \
    __attribute__((used)) static struct { const void *replacement_; const void *original_; }    \
    interpose_##original __attribute__((section("__DATA,__interpose"))) = {                    \
        (const void *)(unsigned long)&replacement, (const void *)(unsigned long)&original}

INTERPOSE(replacement_alert_with_completion, AudioServicesPlayAlertSoundWithCompletion);
INTERPOSE(replacement_alert, AudioServicesPlayAlertSound);
INTERPOSE(replacement_system_sound, AudioServicesPlaySystemSound);
INTERPOSE(replacement_system_sound_with_completion, AudioServicesPlaySystemSoundWithCompletion);
INTERPOSE(replacement_nsbeep, NSBeep);
