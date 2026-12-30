#!/bin/zsh
# Builds the 1Password SDK bridge (Sources/OnePasswordBridge/go) into a static archive for SwiftPM, offline, from
# modules vendored into build/. Nothing is ever vendored into the source tree: go.sum pins every module's hash, and
# the vendored copy (about 27 MB, the SDK's 13 MB core.wasm included) lives only under build/opbridge.
#
# Usage: scripts/build-opbridge.zsh fetch [--online]   vendor the modules go.sum pins into build/opbridge/vendor
#        scripts/build-opbridge.zsh build              compile the archive (runs an offline fetch first if needed)
#        scripts/build-opbridge.zsh notices            collect the vendored modules' license texts (build runs it)
#        scripts/build-opbridge.zsh verify             re-hash the whole vendored tree against what fetch wrote and
#                                                      re-check the patches (slower than build's up-to-date answer,
#                                                      which checks only the patched lines)
#        scripts/build-opbridge.zsh prototypes <header> print the opbridge_ functions a header declares, normalized as
#                                                      build compares them (read-only; OnePasswordBridgeTests uses it)
#        scripts/build-opbridge.zsh check-patches [<vendor folder>]
#                                                      check that the patched lines are in a vendored tree (default
#                                                      build/opbridge/vendor), as build does before every compile;
#                                                      read-only, takes no lock (OnePasswordBridgeTests uses it)
#
#   fetch            Offline: reads only the Go module cache (GOPROXY=off). A module missing from the cache is an
#                    error that names --online; nothing is downloaded.
#   fetch --online   May use the network (Homebrew's fetch step, a fresh clone without a module cache): downloads
#                    through GOPROXY (default proxy.golang.org) into build/opbridge/modcache, so no shared cache is
#                    written. go.sum checks every download either way.
#   build            Never uses the network: GOFLAGS=-mod=vendor GOPROXY=off GOTOOLCHAIN=local, an empty module
#                    cache, GOCACHE inside build/, CGO_ENABLED=1, Homebrew's compiler shims off PATH and CC, CXX,
#                    CFLAGS, LDFLAGS, CPATH and friends unset (spike 11: the shims broke SwiftPM's C compiles under
#                    brew). Fast when nothing changed: a stamp of the inputs skips the Go build entirely.
#
# Patches: fetch applies every Sources/OnePasswordBridge/go/patches/*.patch to the vendored copy (patch -p1 -F0
# inside build/opbridge/vendor: no fuzz), after go.sum has checked the downloads and before the vendored tree is
# hashed. A patch that does not apply exactly fails the fetch, and build re-checks the result before every compile and every up-to-date
# answer, so an SDK upgrade cannot quietly drop one. Today there are two: the SDK runs its WebAssembly core with
# wazero's interpreter instead of its compiler, whose code the kernel kills under the app's hardened runtime
# (onepassword-sdk-go-interpreter.patch, ofs-1t4.25); and each desktop-app client names its own account in every
# request to 1Password's IPC library, instead of the first client's account for the whole process
# (onepassword-sdk-go-accounts.patch, ofs-o8t).
#
# Output (all under build/opbridge; nothing is written anywhere else in the repository):
#   libopbridge.a       the c-archive the COnePasswordBridge target links (Package.swift)
#   libopbridge.h       the header cgo generates; build fails unless its opbridge_ functions and signatures match
#                       the hand-written Sources/COnePasswordBridge/include/opbridge.h
#   opbridge-stamp.h    the archive's SHA-256, included by the C target so SwiftPM recompiles it, and relinks
#                       everything that links the bridge, whenever the archive changes
#   notices.txt         the license text of Go and of every vendored module with code in the archive; build fails
#                       when a module has no license file. scripts/bundle.zsh appends it to Acknowledgements.txt,
#                       since the app links the bridge (ofs-57v.2).
#   vendor/, go.work    the vendored modules and the workspace file that points go at them
#   gocache/, modcache/ the Go build cache, and the downloads of fetch --online
#   build.lock          held while a fetch, build or notices run is in progress (one at a time)
#
# Environment: OPBRIDGE_GO names the go binary (default: go on PATH, then /opt/homebrew/bin/go).
set -euo pipefail
setopt extendedglob
zmodload zsh/datetime zsh/system

script=${0:A}
root=${script:h:h}
source_dir=$root/Sources/OnePasswordBridge/go
patches=($source_dir/patches/*.patch(N))
hand_header=$root/Sources/COnePasswordBridge/include/opbridge.h
out=$root/build/opbridge
deployment_target=27.0

fail() {
  print -u2 "build-opbridge.zsh: $1"
  exit 1
}

# The toolchain environment both steps share: no Homebrew shims, no compiler variables, no user go env file.
path=(${path:#*/shims*})
unset CC CXX OBJC OBJCXX CPATH C_INCLUDE_PATH LIBRARY_PATH CFLAGS CXXFLAGS CPPFLAGS OBJCFLAGS LDFLAGS
unset GOFLAGS GOPROXY GONOPROXY GONOSUMDB GOPRIVATE GOINSECURE GOPATH GOROOT GOBIN GOOS GOARCH GOEXPERIMENT
unset CGO_CPPFLAGS CGO_CXXFLAGS CGO_FFLAGS GOFIPS140 GODEBUG GOARM64 GOTMPDIR GOMAXPROCS GOAMD64 GOCACHEPROG GOEXPERIMENT
export GOENV=off GOTOOLCHAIN=local GOWORK=$out/go.work GOCACHE=$out/gocache GOTELEMETRY=off

go_binary=${OPBRIDGE_GO:-}
if [[ -z $go_binary ]]; then
  if (( $+commands[go] )); then go_binary=$commands[go]
  elif [[ -x /opt/homebrew/bin/go ]]; then go_binary=/opt/homebrew/bin/go
  fi
fi
[[ -n $go_binary && -x $go_binary ]] || fail "Go is needed to build the 1Password bridge (build/opbridge/libopbridge.a) and was not found; install it with 'brew install go' or set OPBRIDGE_GO"

sha256_of() { shasum -a 256 "$@" | awk '{print $1}' }

# Writes text to a file only when it differs, so an unchanged file keeps its modification time.
write_if_changed() {
  local file=$1 text=$2
  [[ -f $file && "$(<$file)" == "$text" ]] && return 0
  print -r -- "$text" > $file
}

# The module's go line, for the workspace file.
go_line() {
  local line
  for line in "${(@f)$(<$source_dir/go.mod)}"; do
    [[ $line == go\ [0-9]* ]] && { print -r -- ${line#go }; return }
  done
  fail "no go line in $source_dir/go.mod"
}

write_workspace() {
  mkdir -p $out
  write_if_changed $out/go.work "go $(go_line)

use ../../Sources/OnePasswordBridge/go"
}

# What a vendored tree depends on: the module files, the patches and the toolchain.
vendor_inputs() {
  { cat $source_dir/go.mod $source_dir/go.sum $patches; $go_binary version } | sha256_of
}

# Applies each patch to the vendored tree; any hunk that fails (or was applied already) fails the fetch.
apply_patches() {
  local patch_file log=$out/fetch.log
  for patch_file in $patches; do
    if ! /usr/bin/patch -p1 -N -F 0 -s --no-backup-if-mismatch -d $out/vendor -i $patch_file >> $log 2>&1; then
      cat $log >&2
      fail "patch ${patch_file#$root/} no longer applies to the vendored modules (log above): an SDK upgrade must carry it forward"
    fi
    print "build-opbridge.zsh: applied ${patch_file#$root/}"
  done
  # patch(1) leaves .orig and .rej files when a hunk is fuzzy or fails; neither may reach the vendored tree.
  local -a leftovers=($out/vendor/**/*.(orig|rej)(N))
  (( ${#leftovers} == 0 )) || fail "patching left ${leftovers[1]#$out/} behind"
}

# What the patches must have produced, in the vendored tree $1 (default build/opbridge/vendor). Checked before every
# build and up-to-date answer:
#   - the interpreter patch: the SDK's core loader builds exactly one extism configuration, as code (not a comment),
#     and it is the interpreter's; and the loader keeps the signature bridge.go's //go:linkname declares, which the
#     linker does not compare.
#   - the accounts patch: GetSharedLibCore loads the library under coreLibMutex and hands each client an accountCore
#     carrying its own account; the three requests (init_client, invoke, release_client) name the account they were
#     given, and nothing reads or sets the loaded core's own accountName (the unpatched pin).
check_patches() {
  local vendor=${1:-$out/vendor}
  local sdk=$vendor/github.com/1password/onepassword-sdk-go/internal
  local core=$sdk/extism_core.go
  [[ -f $core ]] || fail "the vendored SDK has no internal/extism_core.go: an SDK upgrade must carry the interpreter patch forward"
  local config_lines=$(grep -c 'PluginConfig{' $core)
  local interpreter_lines=$(grep -c -E '^[[:space:]]*extismConfig := extism\.PluginConfig\{RuntimeConfig: wazero\.NewRuntimeConfigInterpreter\(\)\}$' $core)
  [[ $config_lines == 1 && $interpreter_lines == 1 ]] \
    || fail "the vendored SDK does not load its core with wazero's interpreter (${core#$root/}); run 'scripts/build-opbridge.zsh fetch'"
  local loader_lines=$(grep -c -E '^func loadWASM\(ctx context\.Context\) \(\*extism\.Plugin, error\) \{$' $core)
  [[ $loader_lines == 1 ]] \
    || fail "the SDK's loadWASM no longer has the signature Sources/OnePasswordBridge/go/bridge.go links to (sdkLoadWASM); update both"

  local shared=$sdk/shared_lib_core.go
  [[ -f $shared ]] || fail "the vendored SDK has no internal/shared_lib_core.go: an SDK upgrade must carry the accounts patch forward"
  local -a missing=()
  local line
  # Each pattern must match exactly one line of code.
  for line in \
    '^var coreLibMutex sync\.Mutex$' \
    '^[[:space:]]+coreLibMutex\.Lock\(\)$' \
    '^[[:space:]]+defer coreLibMutex\.Unlock\(\)$' \
    '^[[:space:]]+coreLib = loaded$' \
    '^[[:space:]]+coreWrapper := CoreWrapper\{InnerCore: &accountCore\{lib: coreLib, accountName: accountName\}\}$' \
    '^func \(c \*accountCore\) InitClient\(ctx context\.Context, config \[\]byte\) \(\[\]byte, error\) \{$' \
    '^[[:space:]]+return c\.lib\.InitClient\(ctx, c\.accountName, config\)$' \
    '^func \(c \*accountCore\) Invoke\(ctx context\.Context, invokeConfig \[\]byte\) \(\[\]byte, error\) \{$' \
    '^[[:space:]]+return c\.lib\.Invoke\(ctx, c\.accountName, invokeConfig\)$' \
    '^func \(c \*accountCore\) ReleaseClient\(clientID \[\]byte\) \{$' \
    '^[[:space:]]+c\.lib\.ReleaseClient\(c\.accountName, clientID\)$' \
    '^func \(slc \*SharedLibCore\) InitClient\(ctx context\.Context, accountName string, config \[\]byte\) \(\[\]byte, error\) \{$' \
    '^func \(slc \*SharedLibCore\) Invoke\(ctx context\.Context, accountName string, invokeConfig \[\]byte\) \(\[\]byte, error\) \{$' \
    '^func \(slc \*SharedLibCore\) ReleaseClient\(accountName string, clientID \[\]byte\) \{$'
  do
    [[ $(grep -c -E "$line" $shared) == 1 ]] || missing+=("$line")
  done
  # The three requests name the account they were given, and the unpatched pin is gone.
  [[ $(grep -c -E '^[[:space:]]*AccountName: accountName,$' $shared) == 3 ]] || missing+=('three requests with AccountName: accountName')
  [[ $(grep -c -E '(slc|coreLib)\.accountName' $shared) == 0 ]] || missing+=('no read or write of the loaded core'"'"'s accountName')
  (( ${#missing} == 0 )) \
    || fail "the vendored SDK still pins one account per process (${shared#$root/}; missing: ${(j:; :)missing}); run 'scripts/build-opbridge.zsh fetch'"
}

# The slow check: the whole vendored tree against the hash fetch wrote, then the patches.
verify() {
  [[ -f $out/vendor.tree && -d $out/vendor ]] || fail "nothing vendored yet; run 'scripts/build-opbridge.zsh fetch'"
  [[ "$(<$out/vendor.tree)" == "$(vendor_tree_hash)" ]] \
    || fail "the vendored tree differs from what fetch wrote; run 'scripts/build-opbridge.zsh fetch'"
  check_patches
  print "build-opbridge.zsh: vendored tree and patches verified"
}

fetch() {
  local online=0
  case ${1:-} in
    --online) online=1 ;;
    "") ;;
    *) fail "unknown fetch option '$1' (use --online or nothing)" ;;
  esac
  write_workspace
  local before=$(sha256_of $source_dir/go.mod $source_dir/go.sum)
  local -a fetch_env
  if (( online )); then
    mkdir -p $out/modcache
    fetch_env=(GOPROXY=${OPBRIDGE_GOPROXY:-https://proxy.golang.org,direct} GOMODCACHE=$out/modcache)
  else
    fetch_env=(GOPROXY=off)
  fi
  local log=$out/fetch.log
  rm -rf $out/vendor $out/vendor.stamp $out/vendor.tree
  # go.sum is checked on every module the go command takes from the cache or a download; mod verify also re-hashes
  # what is already extracted in the cache. GOFLAGS stays unset (read-only), so go.mod and go.sum are never edited.
  if ! (cd $source_dir && env $fetch_env GOWORK=off $go_binary mod verify > $log 2>&1 &&
        env $fetch_env $go_binary work vendor >> $log 2>&1); then
    cat $log >&2
    if (( online )); then
      fail "fetch --online failed (log above)"
    fi
    fail "offline fetch failed: a module go.sum pins is not in the Go module cache (log above); run 'scripts/build-opbridge.zsh fetch --online' to download it into build/opbridge/modcache"
  fi
  [[ $(sha256_of $source_dir/go.mod $source_dir/go.sum) == $before ]] \
    || fail "fetch changed go.mod or go.sum in $source_dir; run 'go mod tidy' there and commit the result"
  [[ -f $out/vendor/modules.txt ]] || fail "go work vendor wrote no modules.txt"
  apply_patches
  check_patches
  vendor_inputs > $out/vendor.stamp
  vendor_tree_hash > $out/vendor.tree
  print "build-opbridge.zsh: vendored $(grep -c '^# ' $out/vendor/modules.txt) modules into ${out#$root/}/vendor ($(du -sh $out/vendor | awk '{print $1}'))"
}

# Prints each opbridge_ function a header declares as "<return> <name>(<types>)": comments, preprocessor lines,
# extern, const, nullability and parameter names removed, the API's typedefs replaced by what they name.
prototypes() {
  local -a lines kept
  local line text declaration
  lines=("${(@f)$(<$1)}")
  for line in $lines; do
    line=${line%%//*}
    [[ $line == [[:space:]]#\#* ]] && continue
    kept+=($line)
  done
  text=${(j: :)kept}
  text=${(S)text//\/\**\*\//}
  for declaration in ${(s:;:)text}; do
    # What follows the last brace: cgo wraps its prototypes in extern "C" { } for C++.
    declaration=${declaration##*[\{\}]}
    [[ $declaration == *opbridge_[a-z0-9_]##\(*\)* ]] || continue
    normalize_declaration $declaration
  done | sort
}

# The words of a type with qualifiers dropped and typedefs replaced, joined so that "char * *" reads "char**".
normalize_words() {
  local -a words result
  local word
  words=(${=${${1//\*/ * }//,/ }})
  for word in $words; do
    case $word in
      const|extern|_Nullable|_Nonnull|_Null_unspecified|__restrict|restrict) ;;
      opbridge_status) result+=(int32_t) ;;
      opbridge_handle) result+=(uint64_t) ;;
      *) result+=($word) ;;
    esac
  done
  local joined=${(j: :)result}
  print -r -- ${${joined// \*/*}//\* /*}
}

normalize_declaration() {
  local declaration=$1
  local head=${declaration%%\(*} parameters=${${declaration#*\(}%\)*}
  local -a head_words params
  head_words=(${=${$(normalize_words $head)//\*/ * }})
  local name=${head_words[-1]} result_type=${(j: :)head_words[1,-2]}
  result_type=${${result_type// \*/*}//\* /*}
  local parameter words_text
  local -a parameter_words
  for parameter in ${(s:,:)parameters}; do
    words_text=$(normalize_words $parameter)
    parameter_words=(${=${words_text//\*/* }})
    # A trailing identifier after a type is the parameter's name.
    if (( ${#parameter_words} > 1 )) && [[ ${parameter_words[-1]} == [A-Za-z_][A-Za-z0-9_]# ]]; then
      parameter_words=(${parameter_words[1,-2]})
    fi
    words_text=${(j: :)parameter_words}
    params+=(${${words_text// \*/*}//\* /*})
  done
  (( ${#params} )) || params=(void)
  # The archive's functions only: the C target's own (copbridge_) are not exported by Go.
  if [[ $name == opbridge_* ]]; then
    print -r -- "$result_type $name(${(j:,:)params})"
  fi
}

check_header() {
  local generated=$1
  local expected actual
  expected=$(prototypes $hand_header)
  actual=$(prototypes $generated)
  [[ -n $actual ]] || fail "the cgo header $generated declares no opbridge_ function"
  if [[ $expected != $actual ]]; then
    print -u2 "build-opbridge.zsh: ${hand_header#$root/} and the cgo header disagree:"
    diff <(print -r -- $expected) <(print -r -- $actual) | sed -n 's/^</  opbridge.h:/p; s/^>/  cgo:       /p' >&2 || true
    exit 1
  fi
}

# Collects the license texts of Go and of every vendored module with a package in the archive into notices.txt.
# Fails when any such module has no license file.
notices() {
  local vendor=$out/vendor modules=$out/vendor/modules.txt output=$out/notices.txt
  [[ -f $modules ]] || fail "no $modules; run 'scripts/build-opbridge.zsh fetch'"
  local -a used missing
  local line module=""
  for line in "${(@f)$(<$modules)}"; do
    if [[ $line == '# '* ]]; then
      module=${${(s: :)line}[2]}
      # A replaced module's code is vendored under its own path; its version is the replacement's.
    elif [[ $line != '#'* && -n $module ]]; then
      (( ${used[(Ie)$module]} )) || used+=($module)
    fi
  done
  # Go's own notices: GOROOT holds PATENTS; Homebrew moves LICENSE from GOROOT to the keg above it.
  local go_root=$($go_binary env GOROOT) go_version=$($go_binary env GOVERSION)
  local -a go_notices=($go_root/LICENSE(N.) $go_root/PATENTS(N.))
  [[ -f $go_root/LICENSE ]] || go_notices=(${go_root:h}/LICENSE(N.) $go_notices)
  [[ ${go_notices[1]:t} == LICENSE ]] || fail "no LICENSE for Go in $go_root or ${go_root:h}"
  local temporary=$out/notices.txt.tmp license version
  {
    print "Open-source software in the 1Password bridge (scripts/build-opbridge.zsh notices)."
    for license in $go_notices; do
      print
      print "================================================================"
      print "Go $go_version (standard library and runtime): ${license:t}"
      print "================================================================"
      cat $license
    done
    for module in $used; do
      version=$(awk -v m=$module '$1 == "#" && $2 == m { print ($4 == "=>" ? ($6 != "" ? $6 : $5) : $3); exit }' $modules)
      # A module needs a license file; its NOTICE and PATENTS files go in alongside.
      local -a licenses=($vendor/$module/(#i)(licen(c|s)e|copying)*(N.))
      if (( ! ${#licenses} )); then
        missing+=($module)
        continue
      fi
      licenses+=($vendor/$module/(#i)(notice|patents)*(N.))
      for license in $licenses; do
        print
        print "================================================================"
        print "$module $version: ${license:t}"
        print "================================================================"
        cat $license
      done
    done
  } > $temporary
  if (( ${#missing} )); then
    rm -f $temporary
    fail "no license file vendored for: ${(j:, :)missing} (every module with code in the archive needs its notice)"
  fi
  mv $temporary $output
  print "build-opbridge.zsh: notices for Go and ${#used} modules in ${output#$root/}"
}

# Hash of every vendored file (names and contents), so a tampered or half-written vendor tree is noticed before a compile.
vendor_tree_hash() {
  (cd $out/vendor && LC_ALL=C find . -type f | LC_ALL=C sort | while IFS= read -r f; do print -r -- $f; shasum -a 256 < $f; done) | sha256_of
}

# What an archive depends on: the vendored tree, the sources, the hand header, this script and the toolchain.
build_inputs() {
  {
    cat $out/vendor.stamp $source_dir/go.mod $source_dir/go.sum $source_dir/**/*.go~*/vendor/*(N) $hand_header $script
    $go_binary version
    print -r -- $deployment_target
  } | sha256_of
}

build() {
  write_workspace
  if [[ ! -f $out/vendor.stamp || ! -f $out/vendor/modules.txt || "$(<$out/vendor.stamp)" != "$(vendor_inputs)" ]]; then
    fetch
  fi
  check_patches
  local stamp=$(build_inputs)
  if [[ -f $out/build.stamp && "$(<$out/build.stamp)" == $stamp && -f $out/libopbridge.a && -f $out/libopbridge.h &&
        -f $out/opbridge-stamp.h && -f $out/notices.txt ]]; then
    print "build-opbridge.zsh: up to date (${out#$root/}/libopbridge.a)"
    return 0
  fi
  [[ -f $out/vendor.tree && "$(<$out/vendor.tree)" == "$(vendor_tree_hash)" ]] || {
    print -u2 "build-opbridge.zsh: vendored tree differs from what fetch wrote; fetching again"
    fetch
    stamp=$(build_inputs)
  }
  check_patches
  local started=$EPOCHREALTIME staging=$out/staging log=$out/build.log
  rm -rf $staging $out/build.stamp
  mkdir -p $staging $out/gocache
  # The module cache path does not exist: in vendor mode the go command must never read one. ZERO_AR_DATE makes
  # ar and ranlib write no timestamps, so the same inputs give the same archive bytes (and SwiftPM relinks nothing).
  # Go's build cache does not track C headers outside the package directory, so the hand header's hash goes into
  # CGO_CFLAGS, which the cache does key on: a changed opbridge.h can never be served from a stale cgo object.
  local header_hash=$(sha256_of $hand_header)
  if ! (cd $source_dir && env GOFLAGS=-mod=vendor GOPROXY=off GOSUMDB=off GOMODCACHE=$out/no-module-cache \
          CGO_ENABLED=1 MACOSX_DEPLOYMENT_TARGET=$deployment_target ZERO_AR_DATE=1 \
          CGO_CFLAGS="-O2 -g -mmacosx-version-min=$deployment_target -DOPBRIDGE_HEADER_SHA256=$header_hash" \
          CGO_LDFLAGS="-mmacosx-version-min=$deployment_target" \
          nice -n 15 $go_binary build -buildmode=c-archive -trimpath -buildvcs=false \
            -o $staging/libopbridge.a . > $log 2>&1); then
    cat $log >&2
    fail "go build failed (log above)"
  fi
  [[ ! -e $out/no-module-cache ]] || fail "the offline build created a module cache at $out/no-module-cache"
  check_header $staging/libopbridge.h
  mv $staging/libopbridge.a $staging/libopbridge.h $out/
  rmdir $staging
  write_if_changed $out/opbridge-stamp.h "// Written by scripts/build-opbridge.zsh: the SHA-256 of libopbridge.a next to this file.
#define OPBRIDGE_ARCHIVE_SHA256 \"$(sha256_of $out/libopbridge.a)\""
  notices
  print -r -- $stamp > $out/build.stamp
  printf 'build-opbridge.zsh: built %s (%s bytes) in %.1f s\n' ${out#$root/}/libopbridge.a \
    $(stat -f %z $out/libopbridge.a) $(( EPOCHREALTIME - started ))
}

# One run at a time: two SwiftPM runs that both find the archive stale must not share the staging folder or the
# vendored tree. The lock is released when this script exits; an up-to-date check waits for a build in progress.
hold_lock() {
  mkdir -p $out
  : >> $out/build.lock
  zsystem flock -t 900 $out/build.lock || fail "could not lock ${out#$root/}/build.lock (another run may have held it for 15 minutes)"
}

command=${1:-}
(( $# )) && shift
case $command in
  fetch|build|notices|verify) hold_lock ;;
esac
case $command in
  fetch) fetch "$@" ;;
  build) (( $# == 0 )) || fail "build takes no arguments"; build ;;
  notices) (( $# == 0 )) || fail "notices takes no arguments"; notices ;;
  verify) (( $# == 0 )) || fail "verify takes no arguments"; verify ;;
  prototypes) (( $# == 1 )) && [[ -f $1 ]] || fail "prototypes takes one header file"; prototypes $1 ;;
  check-patches)
    (( $# <= 1 )) || fail "check-patches takes at most one vendor folder"
    (( $# == 0 )) || [[ -d $1 ]] || fail "check-patches: $1 is not a folder"
    check_patches "$@"
    print "build-opbridge.zsh: patched lines present" ;;
  *) print -u2 "usage: scripts/build-opbridge.zsh fetch [--online] | build | notices | verify | prototypes <header> | check-patches [<vendor folder>]"; exit 64 ;;
esac
