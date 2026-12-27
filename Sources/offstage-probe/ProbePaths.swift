import Foundation

/// Where the probe keeps its socket and default output: `build/probe/` in the repo.
enum ProbePaths {
    /// The repo root. The executable lives in `<root>/build/swiftpm/<configuration>/`; when it
    /// does not, the current directory is taken as the root.
    static var root: URL {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().standardizedFileURL
        let components = executable.pathComponents
        if let build = components.lastIndex(of: "build"), build > 0, build + 1 < components.count,
           components[build + 1] == "swiftpm" {
            return URL(fileURLWithPath: NSString.path(withComponents: Array(components[..<build])), isDirectory: true)
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    }

    /// `build/probe`, which holds every probe's socket.
    static var probeDirectory: URL {
        root.appendingPathComponent("build/probe", isDirectory: true)
    }

    /// The socket of the probe called `name`.
    static func socketPath(probe name: String) -> String {
        probeDirectory.appendingPathComponent("\(name).sock").path
    }

    /// `path` resolved against the current directory when it is relative.
    static func resolve(_ path: String) -> URL {
        URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true))
            .standardizedFileURL
    }
}
