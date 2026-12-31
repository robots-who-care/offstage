// Package main is the 1Password SDK bridge: a cgo c-archive with a small C API that Swift calls through the
// COnePasswordBridge target. scripts/build-opbridge.zsh builds it offline, from modules vendored into build/, into
// build/opbridge/libopbridge.a. This is the only code that names the SDK's Go packages.
//
// The API's declarations and conventions are in Sources/COnePasswordBridge/include/opbridge.h, included below for
// its types and constants: JSON in and out, a status code, opaque handles for long-lived objects (SDK clients), a
// deadline on every SDK call, and an explicit free for every string returned. Nothing here runs at load time. This
// file holds the calls that never reach 1Password (build information, the self-test, freeing); client.go holds the
// SDK client and its reads (ofs-57v.2), where only opbridge_client_new asks 1Password for an approval. The self-test's
// "sdk-core" runtime loads the SDK's WebAssembly core through the SDK's own loader and makes one call into it that
// touches nothing outside the process.
package main

/*
#cgo CFLAGS: -DOPBRIDGE_CGO
#include <stdlib.h>
#include <string.h>
#include "../../COnePasswordBridge/include/opbridge.h"
*/
import "C"

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"runtime/debug"
	"strings"
	"sync"
	"time"
	"unsafe"

	// The archive carries the SDK, and the build info names its version. In this file only sdkLoadWASM below reaches
	// into it; client.go calls its public API.
	_ "github.com/1password/onepassword-sdk-go"
	extism "github.com/extism/go-sdk"
	"github.com/tetratelabs/wazero"
)

const sdkModulePath = "github.com/1password/onepassword-sdk-go"

func main() {}

// bridgeError is the error object every failed call returns: {"error": {"code": ..., "message": ...}}, plus "detail"
// when the error came from the SDK (client.go's errorDetail: the step, the error's types, never its text).
type bridgeError struct {
	status  C.opbridge_status
	code    string
	message string
	detail  string
}

func (e *bridgeError) Error() string { return e.code + ": " + e.message }

func failure(status C.opbridge_status, code, format string, arguments ...any) *bridgeError {
	return &bridgeError{status: status, code: code, message: fmt.Sprintf(format, arguments...)}
}

// The strings handed to C and not yet freed, by address, with their allocation size (to zero them whole).
var (
	liveMutex   sync.Mutex
	liveStrings = map[uintptr]int{}
)

// newCString copies text into a malloc'd, NUL-terminated C string and records it as live.
func newCString(text []byte) *C.char {
	size := len(text) + 1
	pointer := C.malloc(C.size_t(size))
	if pointer == nil {
		panic("opbridge: out of memory")
	}
	buffer := unsafe.Slice((*byte)(pointer), size)
	copy(buffer, text)
	buffer[len(text)] = 0
	liveMutex.Lock()
	liveStrings[uintptr(pointer)] = size
	liveMutex.Unlock()
	return (*C.char)(pointer)
}

// respond runs a call's body, writes its result or its error object to *response, and returns the status. A panic
// in the body becomes OPBRIDGE_PANIC.
func respond(response **C.char, body func() (any, error)) (status C.opbridge_status) {
	write := func(value any) {
		encoded, err := json.Marshal(value)
		if err != nil {
			encoded = []byte(`{"error":{"code":"encoding","message":"the response could not be encoded"}}`)
			status = C.OPBRIDGE_FAILED
		}
		if response != nil {
			*response = newCString(encoded)
		}
	}
	errorObject := func(code, message, detail string) any {
		fields := map[string]string{"code": code, "message": message}
		if detail != "" {
			fields["detail"] = detail
		}
		return map[string]any{"error": fields}
	}
	defer func() {
		if recovered := recover(); recovered != nil {
			status = C.OPBRIDGE_PANIC
			write(errorObject("panic", fmt.Sprint(recovered), ""))
		}
	}()
	result, err := body()
	if err != nil {
		var failed *bridgeError
		if !errors.As(err, &failed) {
			failed = failure(C.OPBRIDGE_FAILED, "failed", "%v", err)
		}
		status = failed.status
		write(errorObject(failed.code, failed.message, failed.detail))
		return status
	}
	status = C.OPBRIDGE_OK
	write(result)
	return status
}

// decodeRequest reads a request object into target. NULL and the empty string mean {}; an unknown field, trailing
// data or anything but an object is OPBRIDGE_BAD_REQUEST.
func decodeRequest(request *C.char, target any) error {
	if request == nil {
		return nil
	}
	text := C.GoString(request)
	if text == "" {
		return nil
	}
	decoder := json.NewDecoder(bytes.NewReader([]byte(text)))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(target); err != nil {
		return failure(C.OPBRIDGE_BAD_REQUEST, "bad-request", "the request is not a valid object: %v", err)
	}
	if decoder.More() {
		return failure(C.OPBRIDGE_BAD_REQUEST, "bad-request", "the request has data after its object")
	}
	return nil
}

//export opbridge_api_version
func opbridge_api_version() C.int32_t {
	return C.OPBRIDGE_API_VERSION
}

type moduleInfo struct {
	Path    string `json:"path"`
	Version string `json:"version"`
}

type buildInfo struct {
	APIVersion   int          `json:"apiVersion"`
	GoVersion    string       `json:"goVersion"`
	BridgeModule string       `json:"bridgeModule"`
	SDK          moduleInfo   `json:"sdk"`
	Modules      []moduleInfo `json:"modules"`
}

// readBuildInfo reports the modules linked into the archive from the build info the Go linker embeds. It reads
// data only: the SDK is not started.
func readBuildInfo() (any, error) {
	info, found := debug.ReadBuildInfo()
	if !found {
		return nil, failure(C.OPBRIDGE_FAILED, "no-build-info", "the archive carries no Go build information")
	}
	result := buildInfo{APIVersion: int(C.OPBRIDGE_API_VERSION), GoVersion: info.GoVersion, BridgeModule: info.Main.Path,
		Modules: []moduleInfo{}}
	for _, module := range info.Deps {
		if module.Replace != nil {
			module = module.Replace
		}
		result.Modules = append(result.Modules, moduleInfo{Path: module.Path, Version: module.Version})
		if module.Path == sdkModulePath {
			result.SDK = moduleInfo{Path: module.Path, Version: module.Version}
		}
	}
	if result.SDK.Version == "" {
		return nil, failure(C.OPBRIDGE_FAILED, "no-sdk", "the build information does not list %s", sdkModulePath)
	}
	return result, nil
}

//export opbridge_build_info
func opbridge_build_info(request *C.char, response **C.char) C.opbridge_status {
	return respond(response, readBuildInfo)
}

// selfTestModule is a WebAssembly module with one export, run: () -> i32, which returns 2 + 3.
var selfTestModule = []byte{
	0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // magic, version 1
	0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, // type section: () -> i32
	0x03, 0x02, 0x01, 0x00, // function section: one function of type 0
	0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x00, // export section: "run" is function 0
	0x0a, 0x09, 0x01, 0x07, 0x00, 0x41, 0x02, 0x41, 0x03, 0x6a, 0x0b, // code: i32.const 2, i32.const 3, i32.add
}

const selfTestExpected = 5

type selfTestRequest struct {
	Runtime string `json:"runtime"`
}

// sdkLoadWASM is the SDK's own core loader, internal/extism_core.go loadWASM, which the vendored copy carries with
// Offstage's interpreter patch (Sources/OnePasswordBridge/go/patches). It builds an extism plugin from the embedded
// 13 MB core.wasm with the SDK's host functions and calls nothing. The package is internal to the SDK module, so it
// is reached by name; the build fails if the SDK renames or removes it.
//
//go:linkname sdkLoadWASM github.com/1password/onepassword-sdk-go/internal.loadWASM
func sdkLoadWASM(ctx context.Context) (*extism.Plugin, error)

// sdkCoreProbeFunction and sdkCoreProbeInput: release_client for a client id that was never created. The SDK calls
// it itself when a client is released and ignores its result. The call runs the core's code (compiled or
// interpreted) without creating a client or reading a secret; the Go side shows no network path for it (the SDK's
// host functions are random, time and the UTC offset), and scripts/check-opbridge-hardened.zsh runs it with the
// network denied.
const sdkCoreProbeFunction = "release_client"

var sdkCoreProbeInput = []byte("0")

// sdkCoreSelfTest loads the SDK's core through its own loader and makes the probe call.
func sdkCoreSelfTest(ctx context.Context) (any, error) {
	started := time.Now()
	plugin, err := sdkLoadWASM(ctx)
	if err != nil {
		return nil, failure(C.OPBRIDGE_FAILED, "compile", "the SDK's core did not load: %v", err)
	}
	defer plugin.Close(context.Background())
	loaded := time.Now()
	if !plugin.FunctionExists(sdkCoreProbeFunction) {
		return nil, failure(C.OPBRIDGE_FAILED, "probe", "the SDK's core has no %s export: the probe must follow the SDK",
			sdkCoreProbeFunction)
	}
	// An error the core reports for the unknown id is an answer: its code ran and the process is still here. A trap
	// (wazero's "wasm error") is not. Only the return code goes back, never the core's message.
	result, _, err := plugin.CallWithContext(ctx, sdkCoreProbeFunction, sdkCoreProbeInput)
	called := time.Now()
	if err != nil && strings.Contains(err.Error(), "wasm error") {
		return nil, failure(C.OPBRIDGE_FAILED, "trap", "the SDK's core trapped in %s", sdkCoreProbeFunction)
	}
	if err != nil && ctx.Err() != nil {
		return nil, failure(C.OPBRIDGE_FAILED, "timeout", "the SDK's core did not answer %s in time", sdkCoreProbeFunction)
	}
	coreError := err != nil
	return selfTestResult{Runtime: "sdk-core", Result: result, CompileMilliseconds: milliseconds(loaded.Sub(started)),
		CallMilliseconds: milliseconds(called.Sub(loaded)), CoreError: &coreError}, nil
}

type selfTestResult struct {
	Runtime             string  `json:"runtime"`
	Result              uint32  `json:"result"`
	CompileMilliseconds float64 `json:"compileMilliseconds"`
	CallMilliseconds    float64 `json:"callMilliseconds"`
	// CoreError (sdk-core only): the core answered the probe with an error of its own, as expected for a client id
	// that does not exist. A trap or a missing export is a failure instead.
	CoreError *bool `json:"coreError,omitempty"`
}

// pluginConfig is the extism configuration for a tiny-module self-test runtime. "compiler" is what the unpatched
// SDK passed (extism.PluginConfig{}, so extism picks wazero.NewRuntimeConfig(), the compiler where wazero supports
// one); "interpreter" is what the patched SDK passes.
func pluginConfig(runtime string) (extism.PluginConfig, error) {
	switch runtime {
	case "compiler":
		return extism.PluginConfig{}, nil
	case "interpreter":
		return extism.PluginConfig{RuntimeConfig: wazero.NewRuntimeConfigInterpreter()}, nil
	default:
		return extism.PluginConfig{}, failure(C.OPBRIDGE_BAD_REQUEST, "bad-request",
			"unknown runtime %q (use sdk-core, interpreter or compiler)", runtime)
	}
}

func milliseconds(duration time.Duration) float64 {
	return float64(duration.Microseconds()) / 1000
}

func wasmSelfTest(request *C.char) (any, error) {
	var parsed selfTestRequest
	if err := decodeRequest(request, &parsed); err != nil {
		return nil, err
	}
	if parsed.Runtime == "" {
		parsed.Runtime = "sdk-core"
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	if parsed.Runtime == "sdk-core" {
		return sdkCoreSelfTest(ctx)
	}
	config, err := pluginConfig(parsed.Runtime)
	if err != nil {
		return nil, err
	}

	started := time.Now()
	manifest := extism.Manifest{Wasm: []extism.Wasm{extism.WasmData{Data: selfTestModule}}}
	plugin, err := extism.NewPlugin(ctx, manifest, config, nil)
	if err != nil {
		return nil, failure(C.OPBRIDGE_FAILED, "compile", "the self-test module did not compile: %v", err)
	}
	defer plugin.Close(context.Background())
	compiled := time.Now()
	result, _, err := plugin.CallWithContext(ctx, "run", nil)
	if err != nil {
		return nil, failure(C.OPBRIDGE_FAILED, "call", "the self-test function failed: %v", err)
	}
	called := time.Now()
	if result != selfTestExpected {
		return nil, failure(C.OPBRIDGE_FAILED, "result", "the self-test function returned %d, expected %d", result,
			selfTestExpected)
	}
	return selfTestResult{Runtime: parsed.Runtime, Result: result, CompileMilliseconds: milliseconds(compiled.Sub(started)),
		CallMilliseconds: milliseconds(called.Sub(compiled))}, nil
}

// WARNING (repeated from opbridge.h): with "compiler", the kernel kills a hardened process that lacks
// com.apple.security.cs.allow-unsigned-executable-memory as soon as the compiled code runs. Never call it from a
// test that runs in a hardened process.
//
//export opbridge_wasm_self_test
func opbridge_wasm_self_test(request *C.char, response **C.char) C.opbridge_status {
	return respond(response, func() (any, error) { return wasmSelfTest(request) })
}

//export opbridge_free_string
func opbridge_free_string(value *C.char) C.opbridge_status {
	if value == nil {
		return C.OPBRIDGE_OK
	}
	address := uintptr(unsafe.Pointer(value))
	liveMutex.Lock()
	size, live := liveStrings[address]
	delete(liveStrings, address)
	liveMutex.Unlock()
	if !live {
		return C.OPBRIDGE_BAD_REQUEST
	}
	C.memset(unsafe.Pointer(value), 0, C.size_t(size))
	C.free(unsafe.Pointer(value))
	return C.OPBRIDGE_OK
}

//export opbridge_live_strings
func opbridge_live_strings() C.int64_t {
	liveMutex.Lock()
	defer liveMutex.Unlock()
	return C.int64_t(len(liveStrings))
}
