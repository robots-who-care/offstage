// offstage-probe: the M2 spike probe (spikes 3, 7 and 10; docs/m2-sitting.md).
//
//   offstage-probe serve [--probe NAME] [--out-dir DIR] [--config a|b|c] [--store NAME]
//                        [--no-session] [--allow-reveal] [--nsevent] [--full-urls]
//   offstage-probe <command> [--key value | --flag]...   one command to a running probe
//   offstage-probe secret --remember NAME [--echo]        prompts on this terminal; never echoed back
//   offstage-probe help                                   every command and its arguments
//
// `serve` is a long-lived WebKitEngine host listening on build/probe/<NAME>.sock. Every other
// form is a client that sends one command and prints the JSON reply. scripts/probe.zsh starts
// and stops the server.

import Foundation

let probeArguments = Array(CommandLine.arguments.dropFirst())
if probeArguments.first == "serve" {
    MainActor.assumeIsolated {
        ProbeServerMain.run(arguments: Array(probeArguments.dropFirst()))
    }
} else {
    exit(ProbeClient.run(arguments: probeArguments))
}
