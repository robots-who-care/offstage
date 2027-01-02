import Foundation
import Testing

/// The loopback fixture server under a burst of connections (ofs-4ys): many clients at once all get an answer, and
/// servers and pairs started at the same moment, as parallel tests do, never share a port.
///
/// The regular run keeps the bursts small, so the parallel unit run gets no wave of loopback connections from here.
/// `OFFSTAGE_STRESS_FIXTURE_SERVER=1` runs them at stress size: 300 clients at once, and 24 starts at once.
@Suite("Fixture server bursts", .registryIsolated, .timeLimit(.hangBackstop))
struct FixtureServerBurstTests {
    private static let stress = ProcessInfo.processInfo.environment["OFFSTAGE_STRESS_FIXTURE_SERVER"] == "1"
    private static let clients = stress ? 300 : 24
    private static let starts = stress ? 24 : 8

    /// The status of a GET of each URL, all sent at once through one session.
    private static func fetchAll(_ urls: [URL]) async throws -> [Int] {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = max(urls.count, 1)
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        return try await withThrowingTaskGroup(of: Int.self) { group in
            for url in urls {
                group.addTask {
                    let (_, response) = try await session.data(from: url)
                    return (response as? HTTPURLResponse)?.statusCode ?? 0
                }
            }
            return try await group.reduce(into: [Int]()) { $0.append($1) }
        }
    }

    /// An integer sysctl, nil when it cannot be read.
    private static func sysctlInteger(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? Int(value) : nil
    }

    @Test("a burst of connections at once to one server is answered in full", .runLimit(.minutes(1)))
    func burst() async throws {
        let server = try await FixtureServer.start()
        defer { server.stop() }
        let statuses = try await Self.fetchAll(Array(repeating: server.url("fixture-config.js"), count: Self.clients))
        #expect(statuses.count == Self.clients && statuses.allSatisfy { $0 == 200 }, "statuses \(Set(statuses))")
        #expect(server.isListening)
    }

    @Test("a pair's ports lie below the kernel's ephemeral range, so no port the kernel hands out can take its second one")
    func pairPortsOutsideEphemeralRange() throws {
        let first = try #require(Self.sysctlInteger("net.inet.ip.portrange.first"))
        let hifirst = try #require(Self.sysctlInteger("net.inet.ip.portrange.hifirst"))
        // The last first port's pair partner is upperBound (the range is half open).
        #expect(Int(FixtureServer.pairPorts.upperBound) < min(first, hifirst), "ephemeral range starts at \(min(first, hifirst))")
    }

    @Test("servers and pairs started together get distinct ports that all answer, and stopping one leaves the others accepting",
          .runLimit(.minutes(1)))
    func concurrentStarts() async throws {
        let servers = try await withThrowingTaskGroup(of: [FixtureServer].self) { group in
            for index in 0..<Self.starts {
                group.addTask {
                    if index.isMultiple(of: 2) {
                        let (a, b) = try await FixtureServer.startPair()
                        #expect(FixtureServer.pairPorts.contains(a.port) && b.port == a.port + 1, "pair \(a.port), \(b.port)")
                        return [a, b]
                    }
                    return [try await FixtureServer.start()]
                }
            }
            return try await group.reduce(into: [FixtureServer]()) { $0 += $1 }
        }
        defer { servers.forEach { $0.stop() } }
        let ports = servers.map(\.port)
        #expect(Set(ports).count == ports.count, "ports shared: \(ports.sorted())")
        let statuses = try await Self.fetchAll(servers.map { $0.url("fixture-config.js") })
        #expect(statuses.allSatisfy { $0 == 200 }, "statuses \(statuses)")

        // Stopping one server leaves every other one accepting.
        servers[0].stop()
        let others = Array(servers.dropFirst())
        #expect(others.allSatisfy { $0.isListening })
        let after = try await Self.fetchAll(others.map { $0.url("fixture-config.js") })
        #expect(after.allSatisfy { $0 == 200 })
    }
}
