// opbridge.h: the C API of the 1Password SDK bridge.
//
// The functions are implemented in Go (Sources/OnePasswordBridge/go/bridge.go), built by scripts/build-opbridge.zsh
// into the static archive build/opbridge/libopbridge.a, and called only by the Swift module OnePasswordBridge.
// This header is written by hand. bridge.go includes it for the types and constants below (with OPBRIDGE_CGO
// defined, which hides the prototypes), and the build script fails when the header cgo generates
// (build/opbridge/libopbridge.h) exports a different set of opbridge_ functions or different signatures.
//
// Conventions, for these calls and for every call added later (an SDK client, resolving a secret, a one-time
// code, the approval state):
//   - JSON in, JSON out. A call takes its arguments as one NUL-terminated UTF-8 JSON object (NULL means {}),
//     and writes its result to *response as a NUL-terminated UTF-8 JSON object that the bridge allocated.
//   - The return value is an opbridge_status. OPBRIDGE_OK: *response holds the result. Any other status:
//     *response holds {"error": {"code": "<word>", "message": "<text>"}}. *response is always set, never NULL,
//     after a call that takes one.
//   - Explicit free: release every string the bridge returns with opbridge_free_string, exactly once. The bridge
//     zeroes it first (later responses carry secrets). A pointer that is not a live bridge string is refused,
//     never freed, so a double free cannot corrupt the heap.
//   - Opaque handles: a long-lived object (an SDK client, later) is an opbridge_handle, never a pointer. 0 is
//     never a valid handle, and each kind of handle has its own release call.
//   - Any thread. A panic inside the bridge comes back as OPBRIDGE_PANIC instead of ending the process (a Go
//     fatal error, or a kill by the kernel, still ends it).
//
// The pattern later calls take (not implemented yet; ofs-57v.2 designs them):
//   opbridge_status opbridge_client_new(const char *request, opbridge_handle *out_handle, char **response);
//   opbridge_status opbridge_client_call(opbridge_handle client, const char *request, char **response);
//   opbridge_status opbridge_client_release(opbridge_handle client);
//
// Linking this archive starts a Go runtime in the process when the image loads (its threads, and signal handlers
// for SIGSEGV, SIGBUS, SIGFPE and SIGPIPE that pass faults in non-Go code on to the handlers installed before).
// Nothing else runs at load time: no SDK client is created and nothing contacts 1Password.
#ifndef OPBRIDGE_H
#define OPBRIDGE_H

#include <stdint.h>

/// The version of this API. Bumped on any change to a signature or to the JSON of an existing call;
/// opbridge_api_version() returns the value the archive was built with.
#define OPBRIDGE_API_VERSION 1

/// The result of a call. *response holds the error object for every status but OPBRIDGE_OK.
typedef int32_t opbridge_status;
#define OPBRIDGE_OK 0
/// The call ran and failed (the error object says why).
#define OPBRIDGE_FAILED 1
/// The request was not valid JSON, had an unknown field or a bad value; or a pointer passed to
/// opbridge_free_string was not a live bridge string.
#define OPBRIDGE_BAD_REQUEST 2
/// Go code panicked inside the call; the error object carries the panic value.
#define OPBRIDGE_PANIC 3

/// An opaque reference to a long-lived object inside the bridge (none yet). 0 is never valid.
typedef uint64_t opbridge_handle;

#ifndef OPBRIDGE_CGO
#pragma clang assume_nonnull begin

/// OPBRIDGE_API_VERSION as the archive was built. Allocates nothing.
int32_t opbridge_api_version(void);

/// The archive's build information, read from the Go build info without starting the SDK: {"apiVersion": 1,
/// "goVersion": "go1.27.5", "bridgeModule": "...", "sdk": {"path": "github.com/1password/onepassword-sdk-go",
/// "version": "v0.5.0"}, "modules": [{"path": "...", "version": "..."}, ...]}. The request is ignored (pass NULL).
opbridge_status opbridge_build_info(const char *_Nullable request, char *_Nullable *_Nonnull response);

/// Proves the process may run the SDK's WebAssembly core (ofs-1t4.25). Request {"runtime": ...}:
///   "sdk-core" (the default): loads the SDK's 13 MB core through the SDK's own loader, as patched to use wazero's
///     interpreter, and calls release_client for a client id that was never created, which creates nothing and
///     reads no secret. "result" is the core's return code for that call, "coreError" whether the core answered it
///     with an error of its own (expected for the unknown id), and "compileMilliseconds" the load. A missing export,
///     a trap or a timeout is a failure.
///   "interpreter": compiles and calls a tiny function (2 + 3) with wazero's interpreter; "result" is 5.
///   "compiler": the same with wazero's compiler, what the unpatched SDK used; "result" is 5.
/// Response: {"runtime": "...", "result": 5, "compileMilliseconds": 1.2, "callMilliseconds": 0.1}.
///
/// WARNING: "compiler" executes machine code from anonymous memory. Under hardened runtime without the
/// com.apple.security.cs.allow-unsigned-executable-memory entitlement (Offstage.app as signed: library validation
/// off only), the kernel kills the whole process with SIGKILL (Code Signature Invalid) the moment that code runs;
/// this call never returns an error for it. Call "compiler" only from a process that is not hardened (the SwiftPM
/// test runner) or as the negative control of scripts/check-opbridge-hardened.zsh. "sdk-core" and "interpreter" run
/// under every signing.
opbridge_status opbridge_wasm_self_test(const char *_Nullable request, char *_Nullable *_Nonnull response);

/// Zeroes and frees a string the bridge returned. NULL is accepted and does nothing (OPBRIDGE_OK). A pointer
/// that is not a live bridge string (freed already, or never the bridge's) is left alone: OPBRIDGE_BAD_REQUEST.
opbridge_status opbridge_free_string(char *_Nullable value);

/// How many strings the bridge has returned and not yet seen freed: a leak check for tests and diagnostics.
int64_t opbridge_live_strings(void);

/// Not part of the archive: the C target's own function (opbridge-link.c). The SHA-256 of the libopbridge.a this
/// binary was linked against, as scripts/build-opbridge.zsh recorded it; a static string, never freed.
const char *copbridge_archive_sha256(void);

#pragma clang assume_nonnull end
#endif // OPBRIDGE_CGO

#endif // OPBRIDGE_H
