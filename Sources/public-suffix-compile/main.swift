// public-suffix-compile: compiles the pinned public suffix list into a Swift source file (ofs-57v.4).
//
// Usage: public-suffix-compile <public_suffix_list.dat> <pin.json> <output.swift>
// Run by PublicSuffixListPlugin on every build of Credentials, so the list ships inside the binary (no bundle resource,
// no download). The output is never checked in.
//
// It fails the build when the list does not match the SHA-256 that pin.json records (refresh with
// scripts/refresh-public-suffix-list.zsh; never edit the list by hand), when its VERSION or COMMIT line differs from
// the pin's, when a section marker is missing, or when a rule has a shape the matcher's algorithm does not handle: a
// `*` anywhere but as the whole leftmost label, a `!` rule of one label, an empty label, or a name that does not
// convert to ASCII letters, digits and hyphens.
//
// Output: `enum PublicSuffixData` with the version, commit, checksum, the rule counts per section and the rules, one
// per line, each converted to its ASCII (punycode) form and lowercased, ICANN's section first, duplicates dropped.

import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("public-suffix-compile: \(message)\n".utf8))
    exit(1)
}

/// The ASCII form of a domain name, as the Credentials module's `HostName.asciiDomain` computes it (UTS 46 through
/// Foundation's URL support); CredentialsTests checks that the compiled rules equal the module's conversion of the file.
func asciiDomain(_ text: String) -> String? {
    if text.utf8.allSatisfy({ $0 < 0x80 }) { return text.lowercased() }
    var components = URLComponents()
    components.host = text
    guard let encoded = components.encodedHost, !encoded.isEmpty, encoded.utf8.allSatisfy({ $0 < 0x80 }),
          !encoded.contains("%") else { return nil }
    return encoded.lowercased()
}

/// Whether every label is 1 to 63 lowercase ASCII letters, digits or hyphens.
func hasValidLabels(_ name: String) -> Bool {
    name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
        (1...63).contains(label.utf8.count)
            && label.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D }
    }
}

/// One rule in its compiled form, or a reason it cannot be compiled.
func compile(_ rule: String) -> Result<String, CompileError> {
    var prefix = ""
    var body = Substring(rule)
    if body.hasPrefix("!") {
        prefix = "!"
        body = body.dropFirst()
    } else if body.hasPrefix("*.") {
        prefix = "*."
        body = body.dropFirst(2)
    }
    guard !body.contains("*"), !body.contains("!") else { return .failure(CompileError("a '*' that is not the whole leftmost label, or a misplaced '!'")) }
    guard let ascii = asciiDomain(String(body)) else { return .failure(CompileError("a name that does not convert to ASCII")) }
    guard hasValidLabels(ascii) else { return .failure(CompileError("a label that is empty, longer than 63, or not letters, digits and hyphens")) }
    if prefix == "!", !ascii.contains(".") { return .failure(CompileError("an exception rule of one label")) }
    return .success(prefix + ascii)
}

struct CompileError: Error {
    var reason: String
    init(_ reason: String) { self.reason = reason }
}

let arguments = CommandLine.arguments
guard arguments.count == 4 else { fail("usage: public-suffix-compile <public_suffix_list.dat> <pin.json> <output.swift>") }
let listURL = URL(fileURLWithPath: arguments[1])
let pinURL = URL(fileURLWithPath: arguments[2])
let outputURL = URL(fileURLWithPath: arguments[3])

let listData: Data
do { listData = try Data(contentsOf: listURL) } catch { fail("cannot read \(listURL.path): \(error)") }
let pinData: Data
do { pinData = try Data(contentsOf: pinURL) } catch { fail("cannot read \(pinURL.path): \(error)") }

guard let pin = (try? JSONSerialization.jsonObject(with: pinData)) as? [String: Any],
      let pinnedSHA = pin["sha256"] as? String, let pinnedVersion = pin["version"] as? String,
      let pinnedCommit = pin["commit"] as? String else {
    fail("\(pinURL.lastPathComponent) is not an object with string \"sha256\", \"version\" and \"commit\"")
}
let sha = SHA256.hash(data: listData).map { String(format: "%02x", $0) }.joined()
guard sha == pinnedSHA else {
    fail("\(listURL.lastPathComponent) has SHA-256 \(sha), not the \(pinnedSHA) that \(pinURL.lastPathComponent) records; refresh the list with scripts/refresh-public-suffix-list.zsh instead of editing it")
}
guard let text = String(data: listData, encoding: .utf8) else { fail("\(listURL.lastPathComponent) is not UTF-8") }
guard !text.contains("\r") else { fail("\(listURL.lastPathComponent) has carriage returns") }

enum Section { case before, icann, betweenSections, privateDomains, after }
var section = Section.before
var version: String?
var commit: String?
var seen = Set<String>()
var icann: [String] = []
var privateRules: [String] = []
for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
    switch line {
    case "// ===BEGIN ICANN DOMAINS===":
        guard section == .before else { fail("line \(index + 1): the ICANN section begins out of order") }
        section = .icann
        continue
    case "// ===END ICANN DOMAINS===":
        guard section == .icann else { fail("line \(index + 1): the ICANN section ends out of order") }
        section = .betweenSections
        continue
    case "// ===BEGIN PRIVATE DOMAINS===":
        guard section == .betweenSections else { fail("line \(index + 1): the private section begins out of order") }
        section = .privateDomains
        continue
    case "// ===END PRIVATE DOMAINS===":
        guard section == .privateDomains else { fail("line \(index + 1): the private section ends out of order") }
        section = .after
        continue
    default:
        break
    }
    if line.hasPrefix("// VERSION: ") { version = String(line.dropFirst("// VERSION: ".count)) }
    if line.hasPrefix("// COMMIT: ") { commit = String(line.dropFirst("// COMMIT: ".count)) }
    // publicsuffix.org's format: a line is read up to its first white space; `//` starts a comment line.
    let rule = String(line.prefix { !$0.isWhitespace })
    if rule.isEmpty || rule.hasPrefix("//") { continue }
    guard section == .icann || section == .privateDomains else { fail("line \(index + 1): a rule outside both sections") }
    switch compile(rule) {
    case .success(let compiled):
        guard seen.insert(compiled).inserted else { continue }
        if section == .icann { icann.append(compiled) } else { privateRules.append(compiled) }
    case .failure(let error):
        fail("line \(index + 1): \(error.reason)")
    }
}
guard section == .after else { fail("\(listURL.lastPathComponent) does not have both sections, begun and ended in order") }
guard version == pinnedVersion, commit == pinnedCommit else {
    fail("the list's VERSION and COMMIT lines are not the ones \(pinURL.lastPathComponent) records")
}
guard !icann.isEmpty, !privateRules.isEmpty else { fail("a section has no rules") }

func quoted(_ value: String) -> String {
    guard value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_:.".contains($0)) }) else {
        fail("a pinned value has characters a version, commit or checksum does not have")
    }
    return "\"\(value)\""
}

let source = """
// Generated by public-suffix-compile from \(listURL.lastPathComponent) and \(pinURL.lastPathComponent). Do not edit:
// refresh the list with scripts/refresh-public-suffix-list.zsh.

/// The public suffix list compiled into this build (Sources/Credentials/PublicSuffixData), MPL-2.0.
enum PublicSuffixData {
    /// The list's VERSION line, as publicsuffix.org published it.
    static let version = \(quoted(pinnedVersion))
    /// The list's COMMIT line: the publicsuffix/list commit it was published from.
    static let commit = \(quoted(pinnedCommit))
    /// The SHA-256 of the checked-in copy compiled here.
    static let sha256 = \(quoted(sha))
    /// Rules from the ICANN section.
    static let icannRuleCount = \(icann.count)
    /// Rules from the private section.
    static let privateRuleCount = \(privateRules.count)
    /// Every rule, one per line, in ASCII (punycode) and lowercase: ICANN's first, then the private ones.
    static let rules = #\"\"\"
\((icann + privateRules).joined(separator: "\n"))
\"\"\"#
}

"""
do { try source.write(to: outputURL, atomically: true, encoding: .utf8) } catch { fail("cannot write \(outputURL.path): \(error)") }
