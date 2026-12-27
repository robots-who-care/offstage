import Darwin
import Foundation
import WebKit

/// One process's resident size and accumulated CPU time, as `ps` reports them.
struct ProcessSample {
    let pid: pid_t
    let rssKilobytes: Int
    let cpuSeconds: Double
    let executable: String
}

/// One measurement step, in the same shape as the Playwright benchmark's
/// `measure()` so the two result files can be compared row for row.
struct Measurement {
    let label: String
    let samples: [ProcessSample]
    let footprintMB: Double?
    /// "footprint" (the /usr/bin tool, as the Playwright benchmark measures) or "rusage" (fallback).
    let footprintSource: String
    /// Process counts per attribution source; see `ProcessProbe`.
    let attribution: [String: Int]

    var json: [String: Any] {
        [
            "label": label,
            "n": samples.count,
            "fpMB": footprintMB ?? NSNull(),
            "fpSource": footprintSource,
            "rssMB": Double(samples.reduce(0) { $0 + $1.rssKilobytes }) / 1024,
            "cpuSec": samples.reduce(0) { $0 + $1.cpuSeconds },
            "kinds": processKinds,
            "processes": samples.map { sample in
                ["kind": ProcessProbe.kind(of: sample), "rssMB": Double(sample.rssKilobytes) / 1024,
                 "rusageMB": ProcessProbe.rusageFootprintBytes(sample.pid).map { Double($0) / 1_048_576 } ?? NSNull()] as [String: Any]
            },
            "attribution": attribution,
        ]
    }

    /// Counts by role: host, WebContent, Networking, GPU, other.
    var processKinds: [String: Int] {
        var kinds: [String: Int] = [:]
        for sample in samples { kinds[ProcessProbe.kind(of: sample), default: 0] += 1 }
        return kinds
    }
}

/// Finds and measures every process working for this app.
///
/// System WebKit runs its WebContent, Networking and GPU processes as XPC
/// services whose parent is launchd, so the parent tree cannot attribute
/// them. Two sources can, and the probe takes their union:
///
/// - The kernel's "responsible process": launchd records which app caused
///   each XPC service to start. This only isolates our processes when we are
///   our own responsible process, which `disclaim` arranges.
/// - WebKit's own process list (`+[WKProcessPool _webContentProcessInfo]` and
///   friends, SPI), which names exactly this app's WebKit processes.
@MainActor
enum ProcessProbe {
    private typealias ResponsibleFunction = @convention(c) (pid_t) -> pid_t

    /// `responsibility_get_pid_responsible_for_pid`, private libsystem API.
    private static let responsiblePID: ResponsibleFunction? = {
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let symbol = dlsym(defaultHandle, "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: ResponsibleFunction.self)
    }()

    /// True when this process is its own responsible process (started by `disclaim`).
    static var isSelfResponsible: Bool { responsiblePID?(getpid()) == getpid() }

    /// How many processes each source found at the last attribution, for the results file.
    private(set) static var lastAttribution: [String: Int] = [:]

    /// This process plus every WebKit process working for it.
    static func attributedProcessIDs() -> Set<pid_t> {
        let fromWebKit = webKitProcessIDs()
        let fromResponsibility = isSelfResponsible ? responsibleChildProcessIDs() : []
        lastAttribution = ["webKitSPI": fromWebKit.count, "responsibility": fromResponsibility.count,
                           "onlyResponsibility": fromResponsibility.subtracting(fromWebKit).count]
        return fromWebKit.union(fromResponsibility).union([getpid()])
    }

    private static func responsibleChildProcessIDs() -> Set<pid_t> {
        guard let responsiblePID else { return [] }
        let ownPID = getpid()
        let capacity = Int(proc_listallpids(nil, 0)) + 128
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size))
        return Set(pids.prefix(Int(max(count, 0))).filter { $0 > 0 && $0 != ownPID && responsiblePID($0) == ownPID })
    }

    private static func webKitProcessIDs() -> Set<pid_t> {
        var infos: [_WKProcessInfo] = []
        if WKProcessPool.responds(to: NSSelectorFromString("_webContentProcessInfo")) {
            infos += WKProcessPool._webContentProcessInfo()
        }
        if WKProcessPool.responds(to: NSSelectorFromString("_networkingProcessInfo")) {
            infos += WKProcessPool._networkingProcessInfo()
        }
        if WKProcessPool.responds(to: NSSelectorFromString("_gpuProcessInfo")), let gpu = WKProcessPool._gpuProcessInfo() {
            infos.append(gpu)
        }
        return Set(infos.map(\.pid).filter { $0 > 0 })
    }

    nonisolated static func kind(of sample: ProcessSample) -> String {
        if sample.pid == getpid() { return "host" }
        for role in ["WebContent", "Networking", "GPU"] where sample.executable.contains("WebKit.\(role)") {
            return role
        }
        return "other:" + (sample.executable.split(separator: "/").last.map(String.init) ?? sample.executable)
    }

    /// Measures the attributed processes. Measurement tools are spawned only
    /// after the process list is taken, so they never count themselves.
    static func measure(_ label: String) async -> Measurement {
        let pids = attributedProcessIDs()
        let samples = await sample(pids)
        let (footprint, source) = await totalFootprintMB(samples.map(\.pid))
        return Measurement(label: label, samples: samples, footprintMB: footprint, footprintSource: source,
                           attribution: lastAttribution)
    }

    static func sample(_ pids: Set<pid_t>) async -> [ProcessSample] {
        let output = await runTool("/bin/ps", ["-axo", "pid=,rss=,time=,comm="])
        return output.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard fields.count == 4, let pid = pid_t(fields[0]), pids.contains(pid),
                  let rss = Int(fields[1]) else { return nil }
            return ProcessSample(pid: pid, rssKilobytes: rss, cpuSeconds: parseCPUTime(String(fields[2])),
                                 executable: String(fields[3]))
        }
    }

    /// Seconds to wait for `/usr/bin/footprint` before giving up on it.
    private static let footprintTimeoutSeconds = 12.0
    /// Set after the first timeout so later steps skip the wait; the process lives for one scenario.
    nonisolated(unsafe) private static var footprintToolIsWedged = false

    /// Deduplicated physical footprint of the whole set, from `footprint`, as the Playwright
    /// benchmark measured it. `footprint` can hang when the OS stops answering task-port
    /// requests (seen on 2026-12-17); then the sum of each process's `phys_footprint` from
    /// `proc_pid_rusage` is used, and the source is recorded so the two are never mixed up.
    static func totalFootprintMB(_ pids: [pid_t]) async -> (megabytes: Double?, source: String) {
        guard !pids.isEmpty else { return (0, "footprint") }
        let jsonPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("offstage-footprint-\(getpid()).json").path
        defer { try? FileManager.default.removeItem(atPath: jsonPath) }
        let arguments = ["-f", "bytes", "-j", jsonPath] + pids.flatMap { ["-p", String($0)] }
        if !footprintToolIsWedged {
            _ = await runTool("/usr/bin/footprint", arguments, timeoutSeconds: footprintTimeoutSeconds)
        }
        if let data = FileManager.default.contents(atPath: jsonPath),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let bytes = json["total footprint"] as? Double {
            return (bytes / 1_048_576, "footprint")
        }
        footprintToolIsWedged = true
        let total = pids.compactMap(rusageFootprintBytes).reduce(0, +)
        return (total > 0 ? Double(total) / 1_048_576 : nil, "rusage")
    }

    /// `ri_phys_footprint` of one process, or nil when it cannot be read.
    nonisolated static func rusageFootprintBytes(_ pid: pid_t) -> UInt64? {
        var info = rusage_info_v2()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        return status == 0 ? info.ri_phys_footprint : nil
    }

    /// Average energy-impact score and CPU percent over `seconds`, summed over
    /// `pids`, from two `top` samples. Same method as the Playwright benchmark.
    static func topPower(_ pids: Set<pid_t>, seconds: Int) async -> [String: Double] {
        let output = await runTool("/usr/bin/top", ["-l", "2", "-s", String(seconds), "-n", "3000",
                                                     "-stats", "pid,power,cpu"])
        guard let lastHeader = output.range(of: "PID", options: .backwards) else { return [:] }
        var power = 0.0
        var cpu = 0.0
        for line in output[lastHeader.upperBound...].split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 3, let pid = pid_t(fields[0]), pids.contains(pid),
                  let linePower = Double(fields[1]), let lineCPU = Double(fields[2]) else { continue }
            power += linePower
            cpu += lineCPU
        }
        return ["power": power, "pctCpu": cpu]
    }

    /// Remote endpoints of open internet sockets of `pids` that are not loopback, from `lsof`.
    /// A corpus run should list none: anything here left the local origin.
    static func externalConnections(of pids: Set<pid_t>) async -> (external: [String], socketsSeen: Int) {
        let list = pids.map(String.init).joined(separator: ",")
        let output = await runTool("/usr/sbin/lsof", ["-nP", "-a", "-p", list, "-i", "-Fn"])
        let endpoints = output.split(separator: "\n").filter { $0.hasPrefix("n") }.map { String($0.dropFirst()) }
        let remotes = endpoints.compactMap { $0.components(separatedBy: "->").dropFirst().first }
        let external = remotes.filter { !($0.hasPrefix("127.0.0.1:") || $0.hasPrefix("[::1]:") || $0.hasPrefix("localhost:")) }
        return (Array(Set(external)).sorted(), endpoints.count)
    }

    /// Parses `ps` TIME: `[[dd-]hh:]mm:ss.ss`.
    nonisolated static func parseCPUTime(_ text: String) -> Double {
        let dayParts = text.split(separator: "-")
        let days = dayParts.count == 2 ? Double(dayParts[0]) ?? 0 : 0
        let clock = dayParts.last.map(String.init) ?? text
        let seconds = clock.split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
        return days * 86_400 + seconds
    }

    /// Runs a tool off the main thread so WebKit's UI-process IPC keeps flowing.
    nonisolated static func runTool(_ path: String, _ arguments: [String], timeoutSeconds: Double? = nil) async -> String {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return "" }
            if let timeoutSeconds {
                DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) {
                    if process.isRunning { process.terminate(); kill(process.processIdentifier, SIGKILL) }
                }
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }.value
    }
}
