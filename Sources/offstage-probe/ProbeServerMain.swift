import AppKit
import Foundation
import SPIGuard

/// `offstage-probe serve`: an accessory app (no Dock icon, like the product) that hosts the
/// sessions and answers the socket until `quit`.
@MainActor
enum ProbeServerMain {
    static func run(arguments: [String]) -> Never {
        // Before any view exists: hidden views must never beep.
        AppKitPatches.suppressAlertBeeps()
        let options: ServeOptions
        do {
            options = try ServeOptions.parse(arguments)
        } catch {
            fail("\(error)", status: 2)
        }
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let probe: Probe
        do {
            probe = try Probe(options: options)
            try SocketServer(path: options.socketPath) { line in await probe.router.handle(line) }.start()
        } catch {
            fail("\(error)", status: 1)
        }
        Task {
            do {
                try await probe.start()
                print("ready \(options.socketPath) out \(probe.output.directory.path)")
                fflush(stdout)
            } catch {
                fail("could not open the main session: \(error)", status: 1)
            }
        }
        application.run()
        exit(0)
    }

    private static func fail(_ message: String, status: Int32) -> Never {
        FileHandle.standardError.write(Data("offstage-probe serve: \(message)\n".utf8))
        exit(status)
    }
}
