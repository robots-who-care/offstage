// opbridge.h: the C API of the 1Password SDK bridge.
//
// The functions are implemented in Go (Sources/OnePasswordBridge/go/bridge.go), built by scripts/build-opbridge.zsh
// into the static archive build/opbridge/libopbridge.a, and called only by the Swift module OnePasswordBridge.
// This header is written by hand. bridge.go includes it for the types and constants below (with OPBRIDGE_CGO
// defined, which hides the prototypes), and the build script fails when the header cgo generates
// (build/opbridge/libopbridge.h) exports a different set of opbridge_ functions or different signatures.
//
// Conventions, for every call:
//   - JSON in, JSON out. A call takes its arguments as one NUL-terminated UTF-8 JSON object (NULL means {}),
//     and writes its result to *response as a NUL-terminated UTF-8 JSON object that the bridge allocated.
//   - The return value is an opbridge_status. OPBRIDGE_OK: *response holds the result. Any other status:
//     *response holds {"error": {"code": "<word>", "message": "<text>"}}. *response is always set, never NULL,
//     after a call that takes one. An error that came from the SDK also carries "detail": space-separated key=value
//     tokens that describe it without its text (the step that failed, a vault by position, the Go types of the
//     error, the IPC library's return code, which of a fixed list of words the message contains), so a failure can
//     be told apart in logs that must not name items, vaults, accounts or websites.
//   - Explicit free: release every string the bridge returns with opbridge_free_string, exactly once. The bridge
//     zeroes it first (opbridge_item_secret and opbridge_item_totp responses carry secrets). A pointer that is not a
//     live bridge string is refused, never freed, so a double free cannot corrupt the heap.
//   - Opaque handles: a long-lived object (an SDK client) is an opbridge_handle, never a pointer. 0 is never a valid
//     handle, and each kind of handle has its own release call (opbridge_client_release).
//   - Deadlines: every call that reaches the SDK takes "deadlineMilliseconds" (1 to 600000) in its request and runs
//     under a Go context with that timeout. The SDK's desktop-app path ignores its context while 1Password's IPC
//     library blocks (spike 4: a read started on a locked screen never returned), so the bridge also returns
//     "timeout" at the deadline itself and abandons the SDK call, whose late result is dropped. The caller must still
//     enforce the deadline on its own side (OnePasswordCredentials does).
//   - Validation first: a request is decoded and checked (unknown fields, types, ranges, the handle) before any SDK
//     function runs; anything wrong is OPBRIDGE_BAD_REQUEST and nothing reached the SDK or 1Password.
//   - Secret values (a password, a one-time code) cross as base64 in the JSON ("value", "code"), never in an error.
//   - Any thread. A panic inside the bridge comes back as OPBRIDGE_PANIC instead of ending the process (a Go
//     fatal error, or a kill by the kernel, still ends it).
//
// Error codes the SDK calls return (with OPBRIDGE_FAILED): "needs-approval" (1Password's approval lapsed, was revoked
// or refused: "invalid client id", "Denied authorization for SDK client", the SDK's DesktopSessionExpired and
// AuthExpired), "unavailable" (1Password is not installed, not running, or its SDK integration is off), "timeout",
// "rate-limited", "not-found", "totp-failed" and "failed". A message never carries a secret value; for the two secret
// reads, a message the bridge cannot classify is withheld.
//
// Linking this archive starts a Go runtime in the process when the image loads (its threads, and signal handlers
// for SIGSEGV, SIGBUS, SIGFPE and SIGPIPE that pass faults in non-Go code on to the handlers installed before).
// Nothing else runs at load time: no SDK client is created and nothing contacts 1Password.
#ifndef OPBRIDGE_H
#define OPBRIDGE_H

#include <stdint.h>

/// The version of this API. Bumped on any change to a signature or to the JSON of an existing call;
/// opbridge_api_version() returns the value the archive was built with. 2: the client and item calls (ofs-57v.2).
/// 3: an SDK error's object carries "detail" (ofs-cel).
#define OPBRIDGE_API_VERSION 3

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

/// An opaque reference to a long-lived object inside the bridge (an SDK client). 0 is never valid.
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

// MARK: The SDK client and its reads (ofs-57v.2)
//
// Item references: "vaultId" and "itemId" are 1Password's ids, 1 to 64 ASCII letters and digits. "websites" in every
// item response is [{"url": "...", "label": "...", "autofillBehavior": "AnywhereOnWebsite" | "ExactDomain" | "Never"}].
// Only Login and Password items are listed or read.

/// Creates a DesktopAuth client: the call that asks 1Password, which shows its approval panel naming this app and
/// blocks until the person approves, refuses, or the deadline passes. Request: {"account": "<account name as shown
/// in 1Password's sidebar, or its id>", "integrationName": "Offstage", "integrationVersion": "0.0.1",
/// "deadlineMilliseconds": 60000}; every field is required. On OPBRIDGE_OK, *out_handle is the client (never 0) and
/// the response is {"handle": N}; on any other status *out_handle is 0. Each client keeps the account it was created
/// for, so clients of several accounts can be held at once, each with its own approval (the SDK as patched by
/// scripts/build-opbridge.zsh, ofs-o8t). A NULL out_handle is OPBRIDGE_BAD_REQUEST.
opbridge_status opbridge_client_new(const char *_Nullable request, opbridge_handle *_Nullable out_handle,
                                    char *_Nullable *_Nonnull response);

/// Drops the bridge's reference to a client; the SDK releases it inside 1Password when Go collects it (the SDK's
/// finalizer). Allocates nothing and calls nothing in the SDK. 0, or a handle the bridge does not hold (released
/// already, or never created), is OPBRIDGE_BAD_REQUEST.
opbridge_status opbridge_client_release(opbridge_handle client);

/// The account's Login and Password items, active only, across every vault, with no secret: request
/// {"deadlineMilliseconds": N}; response {"vaults": N, "items": [{"vaultId", "itemId", "title", "category",
/// "websites"}]}.
opbridge_status opbridge_items_list(opbridge_handle client, const char *_Nullable request,
                                    char *_Nullable *_Nonnull response);

/// One item's details, with no secret: request {"vaultId", "itemId", "deadlineMilliseconds"}; response {"vaultId",
/// "itemId", "title", "category", "websites", "username" (the built-in username field; absent when the item has
/// none), "hasPassword", "hasTotp"}. Never a concealed value, a one-time code or its seed.
opbridge_status opbridge_item_details(opbridge_handle client, const char *_Nullable request,
                                      char *_Nullable *_Nonnull response);

/// One concealed field of an item: request {"vaultId", "itemId", "field": "password", "deadlineMilliseconds"} ("password"
/// is the only field today); response {"websites", "value": "<base64>"}. An item without the field is "not-found".
opbridge_status opbridge_item_secret(opbridge_handle client, const char *_Nullable request,
                                     char *_Nullable *_Nonnull response);

/// The current one-time code of an item's first one-time-password field: request {"vaultId", "itemId",
/// "deadlineMilliseconds"}; response {"websites", "code": "<base64>", "periodSeconds": 30} (the period read from the
/// field's otpauth URI, 30 when it names none; the URI and its seed never leave the bridge). An item without such a
/// field is "not-found"; one whose code 1Password could not compute is "totp-failed".
opbridge_status opbridge_item_totp(opbridge_handle client, const char *_Nullable request,
                                   char *_Nullable *_Nonnull response);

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
