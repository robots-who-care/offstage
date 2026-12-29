// Offstage: the agent app. launchd starts it on demand through the registered launch agent;
// `Offstage --capabilities` runs the same launch and prints the SPI report, `--shell-report`
// runs the menubar shell and prints its counters, and `--register`, `--unregister`, `--status`
// and `--check-launch` manage and test the agent without any UI.

import AppKit
import HostShell
import SPIGuard

LaunchClock.begin()

guard let options = LaunchOptions(arguments: Array(CommandLine.arguments.dropFirst())) else {
    FileHandle.standardError.write(Data((LaunchOptions.usage + "\n").utf8))
    exit(64)  // EX_USAGE
}

if case .agent(let command) = options {
    exit(AgentCommandRunner().run(command))
}
LaunchClock.mark("options read")

MainActor.assumeIsolated {
    // Hidden sessions must never beep (docs/decisions.md); install before any view exists.
    AppKitPatches.suppressAlertBeeps()
    LaunchClock.mark("beeps suppressed")
    // No active-app override (ofs-5uz.27, docs/decisions.md 2026-12-26): the scoped one ofs-5uz.1 installed on an
    // NSApplication subclass here was inert, and the NSEvent route needs none (ofs-5uz.3).
    let application = NSApplication.shared
    LaunchClock.mark("shared application")
    // The app and its report show a status item and nothing else: no Dock icon, no menu bar of
    // its own. The capability report run needs not even that.
    application.setActivationPolicy(options.showsStatusItem ? .accessory : .prohibited)
    LaunchClock.mark("application made")
    let controller = AppController(options: options)
    application.delegate = controller
    // A SIGTERM (launchctl kill, bundle.zsh, a Homebrew upgrade) writes the persistent stores before the app exits, and
    // says no goodbye (ofs-285.10). Set up before the run loop starts; the report runs keep SIGTERM's default action.
    if options == .app { controller.handleSIGTERM() }
    LaunchClock.mark("run loop starting")
    withExtendedLifetime(controller) {
        application.run()
    }
}
