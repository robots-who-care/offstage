import Credentials
#if DevFixtureProvider
import FixtureCredentials
#endif

/// The credential providers a build adds beside 1Password (ofs-57v.3). A dev build (the `DevFixtureProvider` trait,
/// which scripts/swiftpm.zsh enables) adds the fixture provider; the formula's build adds nothing, and nothing here
/// names the fixture provider's type outside the trait's code, so its binary does not either
/// (scripts/check-no-fixture-provider.zsh).
///
/// The app still starts with 1Password: only the dev hook `dev-credential-provider` (Apple Development signatures
/// only, `DevHooks`) selects the fixture provider, and the selection lasts until the app quits.
enum DevCredentialProviders {
    /// The fixture provider's name, which the dev hook takes and its answers use in a build without it.
    static let fixtureName = "fixture"

    /// True when this build carries the fixture provider.
    static var buildHasFixture: Bool {
        #if DevFixtureProvider
        true
        #else
        false
        #endif
    }

    /// The alternatives to hand `SelectableCredentialProvider`: the fixture provider in a dev build, none otherwise.
    /// Constructing it reads nothing.
    static func alternatives() -> [any CredentialProvider] {
        #if DevFixtureProvider
        let fixture = FixtureCredentialProvider()
        assert(fixture.name == fixtureName, "the fixture provider's name changed; update DevCredentialProviders.fixtureName")
        return [fixture]
        #else
        return []
        #endif
    }
}
