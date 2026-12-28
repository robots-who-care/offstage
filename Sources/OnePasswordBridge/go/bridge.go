// Package main is the 1Password SDK bridge: a cgo c-archive with a small C API that Swift calls through the
// COnePasswordBridge target. scripts/build-opbridge.zsh builds it offline, from modules vendored into build/, into
// build/opbridge/libopbridge.a. This is the only code that names the SDK's Go packages.
//
// The API's declarations and conventions are in Sources/COnePasswordBridge/include/opbridge.h, included below for
// its types and constants: JSON in and out, a status code, opaque handles for long-lived objects (none yet), and an
// explicit free for every string returned. Nothing here runs at load time, and no function creates an SDK client:
// the SDK is linked (so the archive carries it and its version) but not called until ofs-57v.2.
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
	"sync"
	"time"
	"unsafe"

	// Linked, not called: the archive carries the SDK, and the build info names its version.
	_ "github.com/1password/onepassword-sdk-go"
	extism "github.com/extism/go-sdk"
	"github.com/tetratelabs/wazero"
)

const sdkModulePath = "github.com/1password/onepassword-sdk-go"

func main() {}

// bridgeError is the error object every failed call returns: {"error": {"code": ..., "message": ...}}.
type bridgeError struct {
	status  C.opbridge_status
	code    string
	message string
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
	errorObject := func(code, message string) any {
		return map[string]any{"error": map[string]string{"code": code, "message": message}}
	}
	defer func() {
		if recovered := recover(); recovered != nil {
			status = C.OPBRIDGE_PANIC
			write(errorObject("panic", fmt.Sprint(recovered)))
		}
	}()
	result, err := body()
	if err != nil {
		var failed *bridgeError
		if !errors.As(err, &failed) {
			failed = failure(C.OPBRIDGE_FAILED, "failed", "%v", err)
		}
		status = failed.status
		write(errorObject(failed.code, failed.message))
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

type selfTestResult struct {
	Runtime             string  `json:"runtime"`
	Result              uint32  `json:"result"`
	CompileMilliseconds float64 `json:"compileMilliseconds"`
	CallMilliseconds    float64 `json:"callMilliseconds"`
}

// pluginConfig is the extism configuration for a self-test runtime. "sdk-default" must stay what the SDK's
// loadWASM passes (internal/extism_core.go in the pinned SDK: extism.PluginConfig{}, so extism picks
// wazero.NewRuntimeConfig(), the compiler where wazero supports one).
func pluginConfig(runtime string) (extism.PluginConfig, error) {
	switch runtime {
	case "", "sdk-default":
		return extism.PluginConfig{}, nil
	case "interpreter":
		return extism.PluginConfig{RuntimeConfig: wazero.NewRuntimeConfigInterpreter()}, nil
	default:
		return extism.PluginConfig{}, failure(C.OPBRIDGE_BAD_REQUEST, "bad-request",
			"unknown runtime %q (use sdk-default or interpreter)", runtime)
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
	config, err := pluginConfig(parsed.Runtime)
	if err != nil {
		return nil, err
	}
	if parsed.Runtime == "" {
		parsed.Runtime = "sdk-default"
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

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

// WARNING (repeated from opbridge.h): with "sdk-default", the kernel kills a hardened process that lacks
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
