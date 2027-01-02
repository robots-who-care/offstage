// offstage-mcp: the stdio relay Claude Code starts. It links neither WebKit nor the MCP SDK and
// parses none of the protocol: it passes newline-delimited JSON-RPC between Claude Code's stdio
// and the Offstage app's Mach service (HelperRelay), and survives the app restarting.
//
// Usage: offstage-mcp [--profile <name>]   relay (what Claude Code runs; stdin must be a pipe); --profile names
//                                          the session's browser profile (else OFFSTAGE_PROFILE, the profile map,
//                                          or the project folder's own profile)
//        offstage-mcp session-event the Claude Code SessionStart hook: tell the app the session id on stdin
//        offstage-mcp register [--profile <name>] [--replace] [--path <helper>]   add the user-scope MCP entry and the
//                                          SessionStart hook to Claude Code's user settings (idempotent)
//        offstage-mcp unregister [--path <helper>]   remove exactly what register added
//        offstage-mcp hook-stanza [<helper>]   print the SessionStart hook stanza register installs
//        offstage-mcp status [--json] [--windows]   per-session processes, footprint, state, counters and icon
//        offstage-mcp sessions [--json]   one line per session (id, name, profile, state, tab-separated), for Shortcuts
//        offstage-mcp profile [--profile <name>] [--json]   which profile a relay started here would get, and why
//        offstage-mcp --status      print the app's session listing as JSON
//        offstage-mcp --identifiers print every Offstage identifier as JSON
//        offstage-mcp --counters    print the app's invisibility counters as JSON
//        offstage-mcp --dev-gate <dev-gate-status|dev-gate-run=json>   run the input gate inside the app (dev builds only)
//        offstage-mcp --dev-pause on|off|status  test hook: pause or resume every session as the menu does, or read it
//                                              (dev-signed apps only; ofs-ml8.13)
//        offstage-mcp --dev-approval list|allow|allow-once|deny  test hook: answer this CLAUDE_CODE_SESSION_ID's oldest
//                                              pending approval as the menu's Allow for This Session, Allow Once or Deny
//                                              would, or list them (dev-signed apps only; ofs-ml8.8, ofs-0y0.19)
//        offstage-mcp --dev-handback <session> [--result handed-back|couldnt|status]  test hook: end that Claude session's
//                                              request_human handoff as the window's Hand Back or Couldn't Do It would,
//                                              or read it (dev-signed apps only; ofs-ml8.6)
//        offstage-mcp --dev-status-item hidden|auto|status  test hook: a reopen counts the menubar icon as hidden and shows
//                                              the fallback window, or follows the real reading again, or read it; in memory
//                                              only (dev-signed apps only; ofs-wfs)
//        offstage-mcp --dev-notifications off|on|status  test hook: turn the notifications of the waits on the person off
//                                              for a test run, back on, or read them; in memory only (dev-signed apps only;
//                                              ofs-ml8.5)
//        offstage-mcp --dev-notification-click <id>  test hook: rehearse a click on a wait's notification, the menu at its
//                                              session decided without opening anything (dev-signed apps only; ofs-ml8.5)
//        offstage-mcp --dev-notification-click <id> --action show-in-menu|allow|allow-once|deny [--answer]
//                                              test hook: rehearse an action in the notification's Options; an answer
//                                              answers nothing unless --answer asks for it through --dev-approval's path
//                                              (dev-signed apps only; ofs-ab4)
//        offstage-mcp --dev-force-activation   test hook: count one activation (dev-signed apps only)
//        offstage-mcp --dev-silent-sound       test hook: one inaudible sound-server request from the app (dev-signed apps only)
//        offstage-mcp --dev-hosting live|hidden  test hook: host this CLAUDE_CODE_SESSION_ID's tabs live or hidden (dev-signed apps only)
//        offstage-mcp --dev-idle <s>[,<s>[,<s>]]|default|status|unload  test hook: this CLAUDE_CODE_SESSION_ID's own idle tier
//                                              timeouts, the product's back, read its idle state, or unload it now as the
//                                              menu's Unload Now does (dev-signed apps only; ofs-3jg.4, ofs-3jg.10)
//        offstage-mcp --dev-spi-disable <name>[,<name>...]  test hook: treat those private symbols as missing in the running app (dev-signed apps only)
//        offstage-mcp --dev-quit               test hook: quit the app like the menubar item (dev-signed apps only)
//        offstage-mcp --dev-quit-reason <reason>  test hook: the app sends itself a logout/restart/shutdown quit event (dev-signed apps only)
//        offstage-mcp --dev-store <uuid>       test hook: this CLAUDE_CODE_SESSION_ID's browser uses that persistent store (dev-signed apps only)
//        offstage-mcp --dev-end-session        test hook: end this CLAUDE_CODE_SESSION_ID with a hard unload (dev-signed apps only)
//        offstage-mcp --dev-forget-profile-store  test hook: end this CLAUDE_CODE_SESSION_ID and remove its profile's saved-logins
//                                              entry, printing the store to delete after a quit (dev-signed apps only; ofs-5mq.2)
//        offstage-mcp --dev-login-offer list|carry|decline [<profile>]  test hook: answer the offer of a moved folder's
//                                              saved logins for this CLAUDE_CODE_SESSION_ID's profile as Settings' Carry Over
//                                              or Not Now would, or list it (dev-signed apps only; ofs-bkw, ofs-507)
//        offstage-mcp --dev-input-route <auto|spi|nsevent|script> [--missing sym,...] [--fault name,...]  test hook: pin
//                                              this CLAUDE_CODE_SESSION_ID's input route, with dev input faults
//                                              (dev-signed apps only; ofs-5uz.3, ofs-57v.10)
//        offstage-mcp --dev-opbridge-self-test test hook: the 1Password SDK core's self-test inside the app, which
//                                              contacts nothing (dev-signed apps only; ofs-57v.2)
//        offstage-mcp --dev-credential-provider <1password|fixture>  test hook: switch the app's credential provider
//                                              until it quits; fixture exists in dev builds only (dev-signed apps only; ofs-57v.3)
//        offstage-mcp --dev-credentials-probe <origin> [--resolve]  test hook: ask the app's credential provider for the
//                                              items matching the origin, and with --resolve read the first one's password;
//                                              prints counts, states and times only (dev-signed apps only; ofs-57v.2)
//
// Debug environment: OFFSTAGE_MCP_HELPER_LOG=<path> (event log) and OFFSTAGE_MCP_TRACE=<path>
// (every frame, verbatim).

import Darwin
import Foundation
import HelperRelay
import OffstageIdentity

/// Prints `OffstageIdentity.all` as a JSON object with sorted keys.
func printIdentifiers() throws {
    let names = Dictionary(uniqueKeysWithValues: OffstageIdentity.all.map { ($0.key, $0.value) })
    let data = try JSONSerialization.data(withJSONObject: names, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

func printUsage() -> Never {
    FileHandle.standardError.write(Data("""
    usage: offstage-mcp [--profile <name>]  relay MCP over stdio to the Offstage app (Claude Code runs this)
           offstage-mcp session-event  Claude Code SessionStart hook: reads the hook JSON on stdin; never starts
                                       the app (a startup, resume or fork hook waits briefly for one launchd is starting)
           offstage-mcp register [--profile <name>] [--replace] [--path <helper>]
                                       add the user-scope MCP server (claude mcp add --scope user) and the SessionStart
                                       hook (user settings.json); --replace replaces an entry that differs; the helper
                                       path is /opt/homebrew/bin/offstage-mcp and never a Cellar path
           offstage-mcp unregister [--path <helper>]  remove exactly the entry and the hook register added
           offstage-mcp hook-stanza [<helper>]  print the SessionStart hook stanza as JSON (installs nothing)
           offstage-mcp status [--json] [--windows]  per-session processes, footprint and counters; --windows adds the window list
           offstage-mcp sessions [--json]  one line per session: id, name, profile and state, separated by tabs (empty
                                       when unnamed or without a profile); --json prints them as an array of objects
           offstage-mcp profile [--profile <name>] [--json]  which browser profile a relay started here would get, and from
                                       which step (read-only; exit 1 when Offstage would refuse the session)

    Browser profile of a session, first match wins:
      1. --profile <name> in the claude mcp add arguments   (claude mcp add offstage -- <path>/offstage-mcp --profile work)
      2. the OFFSTAGE_PROFILE environment variable
      3. the longest entry covering the project folder in ~/Library/Application Support/Offstage/profiles.json:
         {"version": 1, "folders": {"~/clients/acme": "acme"}}
      4. the project folder's own profile (CLAUDE_PROJECT_DIR, else the working folder), named <folder>~<hash>
    A name is 1-64 ASCII letters, digits, '-', '_' or '.', starting with a letter or digit, compared ignoring case.
    An empty value counts as unset. An invalid value is never skipped: the session's tool calls fail until it is fixed.
           offstage-mcp --status       print the app's session listing as JSON
           offstage-mcp --identifiers  print every Offstage identifier as JSON
           offstage-mcp --counters     print the app's invisibility counters as JSON
           offstage-mcp --dev-icon-state <state|auto>  force the menubar icon (dev builds only)
           offstage-mcp --dev-gate <command>  dev-gate-status or dev-gate-run=<json>: the input gate inside the app (dev builds only)
           offstage-mcp --dev-pause <on|off|status>  pause or resume every session as the menu's Pause Agents and
                                                Resume Agents do, or only read the pause; answers it as JSON (dev builds only)
           offstage-mcp --dev-approval <list|allow|allow-once|deny>  answer the oldest pending approval of
                                                $CLAUDE_CODE_SESSION_ID as the menu's Allow for This Session, Allow Once
                                                or Deny would, or only list them (dev builds only)
           offstage-mcp --dev-handback <session> [--result <handed-back|couldnt|status>]
                                                end that Claude session's request_human handoff as the window's Hand Back
                                                (the default) or Couldn't Do It would, or only read it and its history
                                                rows (dev builds only)
           offstage-mcp --dev-status-item <hidden|auto|status>
                                                make a reopen count the menubar icon as hidden, so it shows the fallback
                                                window, or follow the app's own reading again (auto), or only read it; in
                                                memory only, until the app quits (dev builds only)
           offstage-mcp --dev-notifications <off|on|status>
                                                turn the notifications of the waits on the person off for a test run (none
                                                posted, the permission never asked), back on, or only read them; in memory
                                                only, until the app quits (dev builds only)
           offstage-mcp --dev-notification-click <id>
                                                rehearse a click on the notification with that id (status --json lists
                                                them): the menu at its session is decided, nothing is opened (dev builds only)
           offstage-mcp --dev-notification-click <id> --action <show-in-menu|allow|allow-once|deny> [--answer]
                                                rehearse an action in that notification's Options: Show in Menu as a
                                                click; an answer is decided and answers nothing, unless --answer has the
                                                app answer the question as --dev-approval would (dev builds only)
           offstage-mcp --dev-force-activation  count one activation without activating (dev builds only)
           offstage-mcp --dev-silent-sound      the app asks the sound server for a sound of all-zero samples, which
                                                nobody hears (dev builds only)
           offstage-mcp --dev-hosting <live|hidden>  host the tabs of $CLAUDE_CODE_SESSION_ID live or hidden (dev builds only)
           offstage-mcp --dev-idle <tier 1 s>[,<tier 2 s>[,<tier 3 s>]]|default|status|unload
                                                give $CLAUDE_CODE_SESSION_ID its own idle tier timeouts in seconds (a new
                                                idle period starts now), put the product's back, or read its idle state;
                                                in memory only; unload takes it to idle tier 3 now, as the menu's
                                                Unload Now does (dev builds only)
           offstage-mcp --dev-spi-disable <name>[,<name>...]
                                                treat those private symbols as missing in the running app, as
                                                OFFSTAGE_SPI_DISABLE would at launch, until it quits (dev builds only)
           offstage-mcp --dev-quit              quit the app as the menubar's Quit does (dev builds only)
           offstage-mcp --dev-quit-reason <reason>  the app sends itself the quit event of a logout (logout, really-logout),
                                                restart or shutdown (restart, shutdown, ...), or none; then :parameter, :run-loop (dev builds only)
           offstage-mcp --dev-store <uuid>      give the browser of $CLAUDE_CODE_SESSION_ID that persistent store (dev builds only)
           offstage-mcp --dev-end-session       end $CLAUDE_CODE_SESSION_ID with a hard unload, as /clear does (dev builds only)
           offstage-mcp --dev-forget-profile-store
                                                end $CLAUDE_CODE_SESSION_ID and remove its profile's saved-logins entry;
                                                prints the store to delete after a quit (dev builds only)
           offstage-mcp --dev-login-offer <list|carry|decline> [<folder profile>]
                                                answer the offer of a moved folder's saved logins for the profile of
                                                $CLAUDE_CODE_SESSION_ID as Settings' Carry Over or Not Now would, about the
                                                folder profile named (needed when it lists several), or only list it (dev builds only)
           offstage-mcp --dev-input-route <auto|spi|nsevent|script> [--missing <symbol>[,<symbol>...]]
                                                [--fault whole-text-key-press]
                                                pin the input route of $CLAUDE_CODE_SESSION_ID, with those private symbols
                                                treated as missing and those faults injected; auto clears it (dev builds only)
           offstage-mcp --dev-opbridge-self-test  run the 1Password SDK core's self-test inside the app; it creates no
                                                client and contacts nothing (dev builds only)
           offstage-mcp --dev-credential-provider <1password|fixture>
                                                switch the app's credential provider until it quits; the fixture provider
                                                (harness/fixtures/creds.json) is compiled into dev builds only (dev builds only)
           offstage-mcp --dev-credentials-probe <https://host> [--resolve]
                                                ask the app's credential provider for the items matching that origin (with
                                                --resolve, also read the first one's password); prints counts, states and
                                                times only, never an item or a value; may wait on the password manager's
                                                approval prompt (dev builds only)

    """.utf8))
    exit(64)  // EX_USAGE
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments {
case _ where RelayArguments.parse(arguments) != nil:
    // Run from a terminal, the relay would wait for typing and look hung.
    if isatty(STDIN_FILENO) != 0 { printUsage() }
    StdioRelay.run(profileFlag: RelayArguments.parse(arguments)?.profile)
case _ where arguments.first == "profile":
    guard let options = ProfileCommand.parse(Array(arguments.dropFirst())) else { printUsage() }
    exit(ProfileCommand.run(options))
case _ where arguments.first == "register":
    guard let options = RegisterCommand.parseRegister(Array(arguments.dropFirst())) else { printUsage() }
    exit(RegisterCommand.run(options))
case _ where arguments.first == "unregister":
    guard let options = RegisterCommand.parseUnregister(Array(arguments.dropFirst())) else { printUsage() }
    exit(RegisterCommand.run(options))
case _ where arguments.first == "hook-stanza":
    let status = RegisterCommand.printStanza(Array(arguments.dropFirst()))
    if status != 0 { printUsage() }
    exit(status)
case ["session-event"]:
    // Never fails the hook: the command always exits 0 and prints nothing.
    exit(SessionEventCommand.run())
case _ where arguments.first == "status":
    guard let options = StatusCommand.parse(Array(arguments.dropFirst())) else { printUsage() }
    exit(StatusCommand.run(options))
case _ where arguments.first == "sessions":
    guard let options = SessionsCommand.parse(Array(arguments.dropFirst())) else { printUsage() }
    exit(SessionsCommand.run(options))
case _ where arguments.count == 2 && arguments[0] == "--dev-icon-state":
    exit(HelperCommands.setIconStateForTests(arguments[1]))
case _ where arguments.count == 2 && arguments[0] == "--dev-gate":
    exit(HelperCommands.gateCommandForTests(arguments[1]))
case ["--status"]:
    exit(HelperCommands.printStatus())
case ["--counters"]:
    exit(HelperCommands.printCounters())
case _ where arguments.count == 2 && arguments[0] == "--dev-pause":
    exit(HelperCommands.pauseForTests(arguments[1]))
case _ where arguments.count == 2 && arguments[0] == "--dev-approval":
    exit(HelperCommands.approvalForTests(arguments[1]))
case _ where arguments.count == 2 && arguments[0] == "--dev-handback":
    exit(HelperCommands.handBackForTests(session: arguments[1]))
case _ where arguments.count == 4 && arguments[0] == "--dev-handback" && arguments[2] == "--result":
    exit(HelperCommands.handBackForTests(session: arguments[1], result: arguments[3]))
case _ where arguments.count == 2 && arguments[0] == "--dev-status-item":
    exit(HelperCommands.statusItemForTests(arguments[1]))
case _ where arguments.count == 2 && arguments[0] == "--dev-notifications":
    exit(HelperCommands.notificationsForTests(arguments[1]))
case _ where arguments.count == 2 && arguments[0] == "--dev-notification-click":
    exit(HelperCommands.notificationClickForTests(arguments[1]))
case _ where (arguments.count == 4 || (arguments.count == 5 && arguments[4] == "--answer")) && arguments[0] == "--dev-notification-click"
    && arguments[2] == "--action":
    exit(HelperCommands.notificationActionForTests(arguments[1], action: arguments[3], answer: arguments.count == 5))
case ["--dev-force-activation"]:
    exit(HelperCommands.forceActivationForTests())
case ["--dev-silent-sound"]:
    exit(HelperCommands.silentSoundForTests())
case _ where arguments.count == 2 && arguments[0] == "--dev-hosting":
    exit(HelperCommands.hostingForTests(arguments[1]))
case _ where arguments.count == 2 && arguments[0] == "--dev-idle":
    exit(HelperCommands.idleForTests(arguments[1]))
case _ where arguments.count == 2 && arguments[0] == "--dev-spi-disable":
    exit(HelperCommands.spiDisableForTests(arguments[1]))
case ["--dev-quit"]:
    exit(HelperCommands.quitForTests())
case _ where arguments.count == 2 && arguments[0] == "--dev-quit-reason":
    exit(HelperCommands.quitWithReasonForTests(arguments[1]))
case _ where arguments.count == 2 && arguments[0] == "--dev-store":
    exit(HelperCommands.storeForTests(arguments[1]))
case ["--dev-end-session"]:
    exit(HelperCommands.endSessionForTests())
case ["--dev-forget-profile-store"]:
    exit(HelperCommands.forgetProfileStoreForTests())
case _ where arguments.first == "--dev-login-offer" && [2, 3].contains(arguments.count):
    exit(HelperCommands.loginOfferForTests(arguments[1], candidate: arguments.count == 3 ? arguments[2] : nil))
case ["--dev-opbridge-self-test"]:
    exit(HelperCommands.opbridgeSelfTestForTests())
case _ where arguments.count == 2 && arguments[0] == "--dev-credential-provider":
    exit(HelperCommands.credentialProviderForTests(arguments[1]))
case _ where arguments.first == "--dev-credentials-probe" && (arguments.count == 2 || (arguments.count == 3 && arguments[2] == "--resolve")):
    exit(HelperCommands.credentialsProbeForTests(origin: arguments[1], resolve: arguments.count == 3))
case _ where arguments.first == "--dev-input-route" && [2, 4, 6].contains(arguments.count):
    exit(HelperCommands.inputRouteForTests(Array(arguments.dropFirst())))
case ["--identifiers"]:
    do {
        try printIdentifiers()
    } catch {
        FileHandle.standardError.write(Data("offstage-mcp: \(error)\n".utf8))
        exit(1)
    }
default:
    printUsage()
}
