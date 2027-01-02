# The app's Info.plist as JSON, for scripts/bundle.zsh (which converts it with plutil) and the template test
# (Tests/OffstageAppTests/LinkSchemeTests.swift). Run with `jq -n -f`, and these arguments from
# `offstage-mcp --identifiers` and the bundle's version:
#   --arg id <bundleIdentifier> --arg exe <appExecutableName> --arg scheme <urlScheme>
#   --arg version <CFBundleShortVersionString> --arg build <CFBundleVersion>
{
  CFBundleIdentifier: $id,
  CFBundleName: "Offstage",
  # The languages the app's tables hold (Sources/*/Resources/<language>.lproj; docs/architecture.md, "Localization").
  # Add a language here only when a real translation ships (German is a mechanism-check sample and stays out).
  CFBundleDevelopmentRegion: "en",
  CFBundleLocalizations: ["en"],
  CFBundleDisplayName: "Offstage",
  CFBundleExecutable: $exe,
  CFBundleIconFile: "AppIcon",
  CFBundlePackageType: "APPL",
  CFBundleInfoDictionaryVersion: "6.0",
  CFBundleShortVersionString: $version,
  CFBundleVersion: $build,
  LSMinimumSystemVersion: "27.0",
  LSUIElement: true,
  # What raises the Local Network prompt: a page in an agent session reaching the local network, which is usually the agent
  # opening a local address itself. Websites' own requests to local addresses that can be recognized as such are blocked
  # (Sources/WebKitEngine/LocalNetworkRules.swift), but not a name that resolves to a local address, so the string names the
  # page, not the agent, and stays true when a website raises it.
  NSLocalNetworkUsageDescription: "Offstage asks for this when a page in an agent's browser session connects to a device on your local network, such as a router or printer. Agent sessions block websites' own requests to the local addresses Offstage can recognize, so this usually follows an agent opening a local address.",
  NSAppTransportSecurity: {NSAllowsArbitraryLoadsInWebContent: true},
  # offstage:// links (Shortcuts' Open URL action): Launch Services hands them to the running app, or starts it.
  CFBundleURLTypes: [
    {
      CFBundleURLName: $id,
      CFBundleURLSchemes: [$scheme],
      CFBundleTypeRole: "Viewer"
    }
  ]
}
