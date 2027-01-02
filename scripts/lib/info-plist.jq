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
  NSLocalNetworkUsageDescription: "Offstage reaches devices on your local network when an agent opens a local address in a browser session.",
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
