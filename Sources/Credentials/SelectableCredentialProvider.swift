import Synchronization

/// The app's credential provider when a build carries more than one (ofs-57v.3): every call goes to the provider
/// selected now, and `select(_:)` changes the selection at runtime. The app gives the tools this one object, so a
/// switch reaches every later call without rebuilding anything.
///
/// - The first provider is the default, selected at construction; the others are alternatives a build may add (a dev
///   build adds the fixture provider; the formula's build adds none, so it can select nothing else).
/// - A call keeps the provider that was selected when it started: a switch while a call runs does not move it.
/// - The selection lives in memory only. A relaunched app starts with the default again.
/// - `name` and `state()` are the selected provider's, so status shows which one answers.
public final class SelectableCredentialProvider: CredentialProvider {
    /// Every provider this build carries, the default first. Names are unique.
    public let providers: [any CredentialProvider]
    private let selectedIndex = Mutex(0)

    /// `alternatives` whose name repeats an earlier provider's are dropped, so a name always selects one provider.
    public init(default defaultProvider: any CredentialProvider, alternatives: [any CredentialProvider] = []) {
        var providers: [any CredentialProvider] = [defaultProvider]
        for alternative in alternatives where !providers.contains(where: { $0.name == alternative.name }) {
            providers.append(alternative)
        }
        self.providers = providers
    }

    /// The names of every provider this build carries, the default first.
    public var availableNames: [String] { providers.map(\.name) }

    /// The provider that answers calls now.
    public var selected: any CredentialProvider { providers[selectedIndex.withLock { $0 }] }

    /// Makes the provider named `name` answer every call from now on, until another is selected or the app quits, and
    /// returns the name of the one it replaced (the same name when it was already selected). Throws, and changes
    /// nothing, when this build carries no provider by that name.
    @discardableResult
    public func select(_ name: String) throws(CredentialSelectionError) -> String {
        guard let index = providers.firstIndex(where: { $0.name == name }) else {
            throw .notInThisBuild(name: name, available: availableNames)
        }
        let previous = selectedIndex.withLock { selected in
            defer { selected = index }
            return selected
        }
        return providers[previous].name
    }

    // MARK: CredentialProvider

    public var name: String { selected.name }

    public func state() -> CredentialProviderState { selected.state() }

    public func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] {
        try await selected.candidates(for: origin)
    }

    public func searchCandidates(for origin: CredentialOrigin) async throws(CredentialError) -> CandidateSearch {
        try await selected.searchCandidates(for: origin)
    }

    public func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue {
        try await selected.resolve(request)
    }

    public func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
        try await selected.oneTimeCode(for: item, boundTo: origin)
    }

    /// Every provider is asked, the selected one first: the error may come from a call that started before a switch.
    public func scrubbedDetail(of error: CredentialError) -> String? {
        let selected = selected
        return selected.scrubbedDetail(of: error)
            ?? providers.lazy.filter { $0.name != selected.name }.compactMap { $0.scrubbedDetail(of: error) }.first
    }
}

/// Why `SelectableCredentialProvider.select(_:)` changed nothing.
public enum CredentialSelectionError: Error, Equatable, Sendable, CustomStringConvertible {
    /// This build carries no provider by that name; `available` lists the ones it does, the default first.
    case notInThisBuild(name: String, available: [String])

    public var description: String {
        switch self {
        case .notInThisBuild(let name, let available):
            "this build has no credential provider named \(name); it has \(available.joined(separator: ", "))"
        }
    }
}
