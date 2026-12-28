// The C side of the bridge target: the functions are in build/opbridge/libopbridge.a (Package.swift links it), and
// this file exists for two reasons. A C target needs a source file, and SwiftPM relinks a product only when one of
// its object files changes, never when a library it names with -l changes. scripts/build-opbridge.zsh rewrites
// opbridge-stamp.h whenever the archive's bytes change; the include below makes SwiftPM recompile this file then,
// which relinks every test or product that links the bridge against the new archive.
#include "opbridge.h"

#if __has_include("../../build/opbridge/opbridge-stamp.h")
#include "../../build/opbridge/opbridge-stamp.h"
#else
#define OPBRIDGE_ARCHIVE_SHA256 "none: run scripts/build-opbridge.zsh build"
#endif

_Static_assert(sizeof(opbridge_handle) == 8, "opbridge_handle is 64 bits");
_Static_assert(sizeof(opbridge_status) == 4, "opbridge_status is 32 bits");

const char *copbridge_archive_sha256(void) {
    return OPBRIDGE_ARCHIVE_SHA256;
}
