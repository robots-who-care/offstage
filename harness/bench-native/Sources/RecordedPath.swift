import Foundation

/// How a path is written into a result row: relative to the repository root when the file is inside it, else the file
/// name only. An absolute path would put the home folder into committed rows.
func recordedPath(_ path: String, repositoryRoot: String?) -> String {
    let file = URL(fileURLWithPath: path).standardizedFileURL.path
    if let repositoryRoot {
        let root = URL(fileURLWithPath: repositoryRoot).standardizedFileURL.path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        if file.hasPrefix(prefix) { return String(file.dropFirst(prefix.count)) }
    }
    return URL(fileURLWithPath: path).lastPathComponent
}

/// The repository root of a benchmark binary built by build.zsh: the binary is <root>/build/bench-native/memory-bench.
func benchRepositoryRoot(executablePath: String?) -> String? {
    guard let executablePath else { return nil }
    let directory = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().deletingLastPathComponent()
    guard directory.lastPathComponent == "bench-native", directory.deletingLastPathComponent().lastPathComponent == "build"
    else { return nil }
    return directory.deletingLastPathComponent().deletingLastPathComponent().path
}
