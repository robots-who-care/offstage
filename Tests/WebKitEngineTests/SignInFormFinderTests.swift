import CoreGraphics
import OffstageEngine
import Testing
@testable import WebKitEngine

/// sign_in's choice of fields (ofs-57v.8; `SignInForm`'s rules) over made-up read lines, without a page.
@Suite("Sign-in form rules", .registryIsolated, .timeLimit(.hangBackstop))
struct SignInFormFinderTests {
    private typealias Field = SignInFormFinder.Field

    private static func box(y: CGFloat, x: CGFloat = 20) -> CGRect { CGRect(x: x, y: y, width: 300, height: 24) }

    @Test("one password field: the nearest username field before it in its frame, not a search box, a checkbox or a far field")
    func passwordWithUsername() {
        let fields = [
            Field(ref: "1", frameKey: nil, kind: .otherText, controlType: "search", name: "Search", rect: Self.box(y: 10)),
            Field(ref: "2", frameKey: nil, kind: .username, controlType: "text", name: "Newsletter", rect: Self.box(y: 20, x: 900)),
            Field(ref: "3", frameKey: nil, kind: .username, controlType: "email", name: "Email", rect: Self.box(y: 200)),
            Field(ref: "4", frameKey: nil, kind: .password, controlType: "password", name: "Password", rect: Self.box(y: 260)),
            Field(ref: "5", frameKey: nil, kind: .other, name: "Remember me", rect: Self.box(y: 300)),
        ]
        #expect(SignInFormFinder.find(among: fields) == .fields(username: "3", password: "4"))
    }

    @Test("a username field far above the password field, in another frame, disabled, or below it is not taken: the password alone")
    func passwordAlone() {
        let password = Field(ref: "9", frameKey: nil, kind: .password, controlType: "password", rect: Self.box(y: 900))
        for username in [
            Field(ref: "1", frameKey: nil, kind: .username, rect: Self.box(y: 100)),
            Field(ref: "1", frameKey: "frame-2", kind: .username, rect: Self.box(y: 860)),
            Field(ref: "1", frameKey: nil, kind: .username, rect: Self.box(y: 860), isUsable: false),
        ] {
            #expect(SignInFormFinder.find(among: [username, password]) == .fields(username: nil, password: "9"), "\(username)")
        }
        let below = Field(ref: "10", frameKey: nil, kind: .username, rect: Self.box(y: 960))
        #expect(SignInFormFinder.find(among: [password, below]) == .fields(username: nil, password: "9"))
        let beside = Field(ref: "1", frameKey: nil, kind: .username, rect: Self.box(y: 900, x: 400))
        #expect(SignInFormFinder.find(among: [beside, password]) == .fields(username: "1", password: "9"), "side by side in one row")
        let noBoxes = [Field(ref: "1", frameKey: nil, kind: .username), Field(ref: "2", frameKey: nil, kind: .password)]
        #expect(SignInFormFinder.find(among: noBoxes) == .fields(username: "1", password: "2"), "fields without boxes pass")
    }

    @Test("two password fields (a sign-up or change form) are refused with their refs; a disabled one does not count")
    func severalPasswords() {
        let fields = [
            Field(ref: "1", frameKey: nil, kind: .username),
            Field(ref: "2", frameKey: nil, kind: .password),
            Field(ref: "3", frameKey: nil, kind: .password),
        ]
        #expect(SignInFormFinder.find(among: fields) == .missing(.severalPasswordFields(["2", "3"])))
        var disabled = fields
        disabled[2].isUsable = false
        #expect(SignInFormFinder.find(among: disabled) == .fields(username: "1", password: "2"))
    }

    @Test("no password field: the single username field, else the single email field, else the single one named for a username")
    func usernameStep() {
        #expect(SignInFormFinder.find(among: [Field(ref: "1", frameKey: nil, kind: .username)]) == .fields(username: "1", password: nil))
        let emailAmong = [
            Field(ref: "1", frameKey: nil, kind: .username, controlType: "text", name: "Search"),
            Field(ref: "2", frameKey: nil, kind: .username, controlType: "email", name: "Work address"),
        ]
        #expect(SignInFormFinder.find(among: emailAmong) == .fields(username: "2", password: nil))
        let named = [
            Field(ref: "1", frameKey: nil, kind: .username, controlType: "text", name: "Search the docs"),
            Field(ref: "2", frameKey: nil, kind: .username, controlType: "text", name: "Username or phone"),
        ]
        #expect(SignInFormFinder.find(among: named) == .fields(username: "2", password: nil))
        let unclear = [
            Field(ref: "1", frameKey: nil, kind: .username, controlType: "text", name: "First name"),
            Field(ref: "2", frameKey: nil, kind: .username, controlType: "text", name: "Last name"),
        ]
        #expect(SignInFormFinder.find(among: unclear) == .missing(.severalUsernameFields(["1", "2"])))
        #expect(SignInFormFinder.find(among: [Field(ref: "1", frameKey: nil, kind: .other)]) == .missing(.noFields))
        #expect(SignInFormFinder.find(among: []) == .missing(.noFields))
    }

    @Test("refs the agent gives: each must take text, both in one frame; a text area or other text field may be given")
    func given() {
        let fields = [
            Field(ref: "1", frameKey: nil, kind: .otherText),
            Field(ref: "2", frameKey: nil, kind: .password),
            Field(ref: "3", frameKey: nil, kind: .other),
            Field(ref: "4", frameKey: "frame-2", kind: .password),
        ]
        #expect(SignInFormFinder.given(username: "1", password: "2", among: fields) == .fields(username: "1", password: "2"))
        #expect(SignInFormFinder.given(username: nil, password: "4", among: fields) == .fields(username: nil, password: "4"))
        #expect(SignInFormFinder.given(username: "1", password: "3", among: fields) == .missing(.notATextField("3")))
        #expect(SignInFormFinder.given(username: "1", password: "4", among: fields) == .missing(.differentFrames))
        #expect(SignInFormFinder.given(username: "8", password: nil, among: fields) == .missing(.notATextField("8")))
    }
}
