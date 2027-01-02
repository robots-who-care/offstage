#!/bin/zsh
# Checks the module boundaries described in docs/architecture.md. Exits 1 on any violation.
#
#   1. Only SPIGuard imports the OffstageSPI module.
#   2. No private selector, private class or SPI function name appears outside the two SPI
#      targets (Sources/OffstageSPI, Sources/SPIGuard). Names come from the built app's own
#      report, so the list is the header's. The text extraction's output switches are
#      one-word properties (includeTagName, ...), so they are matched as whole words, by
#      their include/skip prefix in the header. Exported constants (OFFSTAGE_SPI_CONSTANT) count
#      by name, and the string value the header gives each (an error userInfo key) as a quoted
#      literal, so no key is read by its value around the guard.
#   3. No Objective-C runtime lookups (NSSelectorFromString, dlsym, ...) outside SPIGuard.
#   4. The engine protocol, the MCP tools and history import neither WebKit nor the SPI.
#   5. The relay helper (HelperRelay, RelayWire, offstage-mcp) imports neither WebKit nor the MCP
#      SDK, and the app's MCP host (MCPHost) imports no WebKit, AppKit or SPI.
#   7. The 1Password bridge's C API (COnePasswordBridge, the opbridge_ functions) is used only by
#      the OnePasswordBridge module and its tests, and OnePasswordBridge does not re-export it.
#   8. The credential providers (ofs-57v.2): only OnePasswordCredentials (and the bridge's and its own tests) imports
#      OnePasswordBridge; only the app (and the provider's tests) imports OnePasswordCredentials; the Credentials module
#      names no password manager; the app links the bridge and offstage-mcp does not (nm on the release binaries).
#   9. The fixture provider (ofs-57v.3): only the app, right under `#if DevFixtureProvider`, the fixture provider's
#      own tests and the engine's secret fill, redaction, fill-lock and sign-in tests (Tests/WebKitEngineTests/
#      SecretFillTests, SecretRedactionTests, FillLockReadTests and SignInTests, ofs-57v.5 to .8; FillLockToolsTests,
#      ofs-5uz.12; TotpSplitTests, ofs-m0j) import
#      FixtureCredentials, which imports no password manager's module. Whether the formula's build
#      carries it is scripts/check-no-fixture-provider.zsh's question (it builds that configuration).
#
# Needs a release build first: scripts/swiftpm.zsh build
set -uo pipefail

root=${0:A:h:h}
cd $root
app=build/swiftpm/release/Offstage
# Opt-in spike measurements (`*SpikeTests.swift`, run only with their spike's switch, e.g. spike 12's OFFSTAGE_SPIKE_WRITES)
# reach WebKit's private names directly by design, as the spike code in the development repository does; product code and the other tests may not.
outside_spi=(--glob '*.swift' --glob '*.h' --glob '*.m' --glob '!Sources/OffstageSPI/**' --glob '!Sources/SPIGuard/**'
  --glob '!Tests/**/*SpikeTests.swift')
failures=0

report_violation() {
  print -u2 "FAIL: $1"
  print -u2 -- "$2"
  failures=$((failures + 1))
}

if [[ ! -x $app ]]; then
  print -u2 "missing $app; run scripts/swiftpm.zsh build first"
  exit 2
fi

# 1. The SPI module's only importer.
hits=$(rg -n '^\s*(@_exported\s+)?import\s+OffstageSPI\b' Sources Tests Plugins "${outside_spi[@]}")
[[ -n $hits ]] && report_violation "OffstageSPI imported outside SPIGuard" "$hits"

# 2. Raw private names: every private class, the SPI C function, every exported constant,
#    every selector that starts with an underscore or has more than one part, the Swift names
#    the header gives renamed methods (NS_SWIFT_NAME), and the private enum constants.
names=(${(f)"$($app --capabilities --no-probe | jq -r '.symbols[].identifier')"})
private_names=()
for identifier in $names; do
  case $identifier in
    "@class "*) private_names+=(${identifier#@class }) ;;
    "extern "*) private_names+=(${identifier#extern }) ;;
    *"()")      private_names+=(${identifier%"()"}) ;;
    *)          selector=${${identifier##* }%]}
                [[ $selector == _* || $selector == *:*:* ]] && private_names+=($selector) ;;
  esac
done
header=Sources/OffstageSPI/include/OffstageSPI.h
private_names+=(${(f)"$(rg -o --no-filename --replace '$1' 'NS_SWIFT_NAME\((\w+)' $header | sort -u)"})
private_names+=(${(f)"$(rg -o --no-filename '\b_WK\w+' $header | sort -u)"})
unique_names=(${(u)private_names})
pattern_file=$(mktemp -t offstage-private-names)
print -l -- $unique_names > $pattern_file
hits=$(rg -n -F -f $pattern_file Sources Tests Plugins "${outside_spi[@]}")
rm -f $pattern_file
[[ -n $hits ]] && report_violation "private names outside the SPI targets" "$hits"

# 2b. The extraction configuration's one-word switch properties (each its own SPIFeature,
#     reached only through ExtractionRequest.switches), as whole words.
switch_names=(${(f)"$(awk '/@interface _WKTextExtractionConfiguration/,/@end/' $header \
  | rg -o --no-filename --replace '$1' '@property\b[^;]*\b((?:include|skip)\w+)\s*;' | sort -u)"})
if (( ${#switch_names} > 0 )); then
  switch_file=$(mktemp -t offstage-switch-names)
  print -l -- $switch_names > $switch_file
  hits=$(rg -n -w -f $switch_file Sources Tests Plugins "${outside_spi[@]}")
  rm -f $switch_file
  [[ -n $hits ]] && report_violation "extraction configuration properties outside the SPI targets" "$hits"
  unique_names+=($switch_names)
fi

# 2c. The string values of the exported constants (OFFSTAGE_SPI_CONSTANT's third argument), as
#     quoted literals: reading WebKit's userInfo by the key's value would bypass the registry.
constant_values=(${(f)"$(rg -o --no-filename --replace '$1' '^\s*OFFSTAGE_SPI_CONSTANT\([^)]*,\s*("[^"]+")\s*\)' $header | sort -u)"})
if (( ${#constant_values} > 0 )); then
  value_file=$(mktemp -t offstage-constant-values)
  print -l -- $constant_values > $value_file
  hits=$(rg -n -F -f $value_file Sources Tests Plugins "${outside_spi[@]}")
  rm -f $value_file
  [[ -n $hits ]] && report_violation "private constant values outside the SPI targets" "$hits"
  unique_names+=($constant_values)
fi

# 3. Runtime lookups that could reach private API without the guard.
hits=$(rg -n 'NSSelectorFromString|NSClassFromString|dlsym|class_addMethod|class_replaceMethod|method_setImplementation|objc_getProtocol|perform\(NSSelectorFromString' Sources Plugins "${outside_spi[@]}")
[[ -n $hits ]] && report_violation "Objective-C runtime lookups outside SPIGuard" "$hits"

# 3b. SPI registry stubs, process-wide or of one engine's view (`SPIFeatures`, ofs-6e7), live only in the shared test
#     isolation file (ofs-faf.34).
hits=$(rg -n 'SPIRegistry\.reevaluate\(|\.reevaluate\((disableList|disabling)' Tests --glob '!Tests/Shared/**' --glob '!**/RegistryIsolation.swift')
[[ -n $hits ]] && report_violation "registry stubs outside Tests/Shared/RegistryIsolation.swift (use RegistrySwap.stub(_:in:) or RegistrySwap.stub)" "$hits"

# 4. The layers above the engine seam.
hits=$(rg -n '^\s*import\s+(WebKit|OffstageSPI|SPIGuard|WebKitEngine|AppKit)\b' Sources/OffstageEngine Sources/MCPTools Sources/History)
[[ -n $hits ]] && report_violation "engine, MCP tools or history import WebKit, AppKit or the SPI" "$hits"

# 5. The helper stays small and the MCP host stays above the engine seam.
hits=$(rg -n '^\s*import\s+(WebKit|AppKit|OffstageSPI|SPIGuard|WebKitEngine|MCP|MCPTools|MCPHost|Logging)\b' Sources/HelperRelay Sources/RelayWire Sources/offstage-mcp)
[[ -n $hits ]] && report_violation "the relay helper imports WebKit, AppKit, the SPI or the MCP SDK" "$hits"
hits=$(rg -n '^\s*import\s+(WebKit|AppKit|OffstageSPI|SPIGuard|WebKitEngine)\b' Sources/MCPHost)
[[ -n $hits ]] && report_violation "the MCP host imports WebKit, AppKit or the SPI" "$hits"

# 6. Window-on-display checks count online displays, asleep ones included (ofs-coo). Only the shared provider
#    and the capture check (which marks each display active or asleep) may read the active display list.
hits=$(rg -n 'CGGetActiveDisplayList' Sources --glob '*.swift' --glob '!Sources/SPIGuard/DisplayGeometry.swift' --glob '!Sources/offstage-capture-check/CaptureRun.swift' | rg -v '^\S+:\d+:\s*//')
[[ -n $hits ]] && report_violation "CGGetActiveDisplayList outside DisplayGeometry and the capture check (use DisplayGeometry.frames())" "$hits"

# 7. The 1Password bridge's C API stays inside its Swift module (ofs-57v.1; the provider design keeps 1Password names
#    in one module, ofs-57v.2).
hits=$(rg -n '^\s*(@_exported\s+)?import\s+COnePasswordBridge\b|\bc?opbridge_\w+\s*\(' Sources Tests Plugins --glob '*.swift' \
  --glob '!Sources/OnePasswordBridge/**' --glob '!Tests/OnePasswordBridgeTests/**')
[[ -n $hits ]] && report_violation "the 1Password bridge's C API used outside OnePasswordBridge" "$hits"
hits=$(rg -n '^\s*@_exported\s+import\s+COnePasswordBridge\b' Sources/OnePasswordBridge)
[[ -n $hits ]] && report_violation "OnePasswordBridge re-exports the bridge's C API" "$hits"

# 8. The credential providers stay behind their interface (ofs-57v.2).
hits=$(rg -n '^\s*(@_exported\s+)?(@testable\s+)?import\s+OnePasswordBridge\b' Sources Tests Plugins --glob '*.swift' \
  --glob '!Sources/OnePasswordCredentials/**' --glob '!Tests/OnePasswordBridgeTests/**' --glob '!Tests/OnePasswordCredentialsTests/**')
[[ -n $hits ]] && report_violation "OnePasswordBridge imported outside OnePasswordCredentials" "$hits"
hits=$(rg -n '^\s*(@_exported\s+)?(@testable\s+)?import\s+OnePasswordCredentials\b' Sources Tests Plugins --glob '*.swift' \
  --glob '!Sources/Offstage/**' --glob '!Tests/OnePasswordCredentialsTests/**' --glob '!Tests/OffstageAppTests/**')
[[ -n $hits ]] && report_violation "OnePasswordCredentials imported outside the app (the composition root)" "$hits"
hits=$(rg -n '^\s*@_exported\s+import\s+(OnePasswordBridge|COnePasswordBridge)\b' Sources/OnePasswordCredentials)
[[ -n $hits ]] && report_violation "OnePasswordCredentials re-exports the bridge" "$hits"
# The pinned public suffix list (third-party data, ofs-57v.4) is not code, so a site name in it is not a finding.
hits=$(rg -n -i '1password|one[-_ ]?password' Sources/Credentials -g '!PublicSuffixData/**')
[[ -n $hits ]] && report_violation "the Credentials interface names a password manager" "$hits"

# 9. The fixture provider stays a dev build's (ofs-57v.3).
hits=$(rg -n '^\s*(@_exported\s+)?(@testable\s+)?import\s+FixtureCredentials\b' Sources Tests Plugins --glob '*.swift' \
  --glob '!Sources/Offstage/**' --glob '!Tests/FixtureCredentialsTests/**' --glob '!Tests/WebKitEngineTests/SecretFillTests.swift' \
  --glob '!Tests/WebKitEngineTests/SecretRedactionTests.swift' --glob '!Tests/WebKitEngineTests/FillLockReadTests.swift' \
  --glob '!Tests/WebKitEngineTests/SignInTests.swift' --glob '!Tests/WebKitEngineTests/TotpFillTests.swift' \
  --glob '!Tests/WebKitEngineTests/ReadOnlyTests.swift' --glob '!Tests/WebKitEngineTests/FillLockToolsTests.swift' \
  --glob '!Tests/WebKitEngineTests/TotpSplitTests.swift' --glob '!Tests/WebKitEngineTests/LiveOnDemandTests.swift' \
  --glob '!Tests/WebKitEngineTests/CrossOriginFrameTests.swift')
[[ -n $hits ]] && report_violation "FixtureCredentials imported outside the app, its own tests and the engine's secret fill, redaction, fill-lock, sign-in, one-time-code, read-only, live-on-demand sign-in and cross-origin sign-in tests" "$hits"
hits=$(awk 'FNR == 1 { previous = "" } /^[[:space:]]*(@_exported[[:space:]]+)?import[[:space:]]+FixtureCredentials([^[:alnum:]_]|$)/ && previous !~ /^#if DevFixtureProvider$/ { print FILENAME ":" FNR ": " $0 } { previous = $0 }' Sources/Offstage/*.swift)
[[ -n $hits ]] && report_violation "the app imports FixtureCredentials outside a line-above #if DevFixtureProvider" "$hits"
hits=$(rg -n '^\s*import\s+(OnePassword\w*|COnePasswordBridge)\b' Sources/FixtureCredentials)
[[ -n $hits ]] && report_violation "the fixture provider imports a password manager's module" "$hits"

helper=build/swiftpm/release/offstage-mcp
if [[ -x $helper ]]; then
  hits=$(nm -U $helper 2>/dev/null | rg '\b_(opbridge_|copbridge_|_cgo_|x_cgo_)\w*' | head -5)
  [[ -n $hits ]] && report_violation "offstage-mcp links the 1Password bridge (a Go runtime)" "$hits"
else
  report_violation "missing $helper" "run scripts/swiftpm.zsh build first"
fi
# Read the whole listing first: rg -q stops at the first match, and the closed pipe would fail nm under pipefail.
app_symbols=$(nm -U $app 2>/dev/null)
rg -q '\b_opbridge_api_version$' <<< $app_symbols \
  || report_violation "the app does not link the 1Password bridge" "nm -U $app shows no _opbridge_api_version"

if (( failures == 0 )); then
  print "boundaries ok: ${#unique_names} private names checked"
  exit 0
fi
exit 1
