import Darwin
import Foundation

/// One command to a running probe, as parsed from the command line.
struct ClientRequest {
    var command: String
    var arguments: [String: Any] = [:]
    var socketPath = ProbePaths.socketPath(probe: "probe")
    var timeoutSeconds = 900

    /// `--key value`, `--key=value` and bare `--flag` (true). `--probe`, `--socket` and
    /// `--client-timeout` are the client's own.
    static func parse(command: String, arguments: [String]) throws(ProbeError) -> ClientRequest {
        var request = ClientRequest(command: command)
        var remaining = arguments[...]
        while let token = remaining.popFirst() {
            guard token.hasPrefix("--"), token.count > 2 else { throw .usage("expected --key, got \(token)") }
            var key = String(token.dropFirst(2))
            var value: Any = true
            if let equals = key.firstIndex(of: "=") {
                value = String(key[key.index(after: equals)...])
                key = String(key[..<equals])
            } else if let next = remaining.first, !next.hasPrefix("--") {
                value = next
                remaining.removeFirst()
            }
            try request.apply(key: key, value: value)
        }
        return request
    }

    private mutating func apply(key: String, value: Any) throws(ProbeError) {
        switch key {
        case "probe": socketPath = ProbePaths.socketPath(probe: "\(value)")
        case "socket": socketPath = "\(value)"
        case "client-timeout":
            guard let seconds = Int("\(value)"), seconds > 0 else { throw .invalid("--client-timeout must be whole seconds") }
            timeoutSeconds = seconds
        default: arguments[key] = value
        }
    }
}

/// The client side of `offstage-probe`: sends one command and prints the JSON reply. Exit 0
/// when the command worked, 1 when it failed, 2 for a usage error, 3 when no probe answered.
enum ProbeClient {
    static func run(arguments: [String]) -> Int32 {
        guard let command = arguments.first, !command.hasPrefix("-") else {
            print(ProbeUsage.text)
            return 2
        }
        if command == "help" {
            print(ProbeUsage.text)
            return 0
        }
        do {
            var request = try ClientRequest.parse(command: command, arguments: Array(arguments.dropFirst()))
            if command == "secret" { try SecretPrompt.fill(&request) }
            return try send(request)
        } catch {
            FileHandle.standardError.write(Data("offstage-probe: \(error)\n".utf8))
            if case .system = error { return 3 }
            return 2
        }
    }

    private static func send(_ request: ClientRequest) throws(ProbeError) -> Int32 {
        let started = ContinuousClock.now
        guard let body = try? JSONSerialization.data(withJSONObject: ["cmd": request.command, "args": request.arguments]) else {
            throw .invalid("the arguments are not JSON")
        }
        let descriptor = SocketIO.connect(to: request.socketPath)
        guard descriptor >= 0 else { throw .system("connect to \(request.socketPath) (start it: scripts/probe.zsh start)", errno) }
        defer { close(descriptor) }
        SocketIO.setTimeouts(descriptor, seconds: request.timeoutSeconds)
        guard SocketIO.writeAll(descriptor, body + Data([0x0A])),
              let line = SocketIO.readLine(descriptor),
              var reply = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            throw .system("no reply within \(request.timeoutSeconds) s", ETIMEDOUT)
        }
        reply["roundTripMs"] = started.duration(to: .now).milliseconds
        let printed = try? JSONSerialization.data(withJSONObject: JSONValues.sanitize(reply),
                                                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: printed ?? line, as: UTF8.self))
        return reply["ok"] as? Bool == true ? 0 : 1
    }
}

/// `offstage-probe secret`: reads a secret on this terminal without echo (`--echo` shows it,
/// for a user name), then sends it as `remember-secret --name N` or as a `type` command. The
/// secret is never printed and the probe never logs or returns it.
enum SecretPrompt {
    static func fill(_ request: inout ClientRequest) throws(ProbeError) {
        let echoes = request.arguments.removeValue(forKey: "echo") != nil
        let remembered = request.arguments.removeValue(forKey: "remember")
        if let remembered, !(remembered is String) { throw .usage("--remember needs a name") }
        let label = remembered as? String
        let message = "\(label.map { "Secret for \($0)" } ?? "Text to type"): "
        let secret = try read(prompt: message, echoes: echoes)
        if let label {
            request.command = "remember-secret"
            request.arguments = ["name": label, "value": secret]
        } else {
            request.command = "type"
            request.arguments["text"] = secret
        }
    }

    private static func read(prompt: String, echoes: Bool) throws(ProbeError) -> String {
        var buffer = [CChar](repeating: 0, count: 1024)
        defer { buffer.withUnsafeMutableBufferPointer { $0.update(repeating: 0) } }
        let flags = RPP_REQUIRE_TTY | (echoes ? RPP_ECHO_ON : RPP_ECHO_OFF)
        guard readpassphrase(prompt, &buffer, buffer.count, flags) != nil else {
            throw .usage("secret must be run in a terminal")
        }
        let value = buffer.withUnsafeBufferPointer { pointer in pointer.baseAddress.map { String(cString: $0) } ?? "" }
        guard !value.isEmpty else { throw .usage("nothing was entered") }
        return value
    }
}
