import CoreGraphics
import Credentials
import Foundation
import OffstageEngine

// sign_in's form search (ofs-57v.8; docs/architecture.md, "The sign_in tool"): the username and password fields, from a new
// read of the page, and the security origin of their frame, read as the secret fill reads it (`ReaderBridge.securityOrigin`:
// WebKit's `WKFrameInfo.securityOrigin` of the frame's own window, agreed with the frame's `self.origin`). It answers refs
// and an origin only, so it runs while a fill lock holds: a second step's password field is found while the first step's
// username field still holds its value.

extension WebKitEngine {
    /// `BrowserEngine.signInForm`: a new read of the tab (it becomes the tab's held read, as a role or text target's does),
    /// the fields chosen by `SignInForm`'s rules or checked as given, then their frame's origin. It is the first step of
    /// sign_in and fill_totp, so a hidden tab whose page waits on rendering goes live in place before the read (ofs-24d,
    /// `WebKitSession.goLiveForCredential`): a form a page adds from an animation frame is then in the read, and the fill
    /// that follows runs on the page as it renders. The search gets what is left of `timeout`.
    public func signInForm(_ request: SignInFormRequest, in tab: TabID, timeout: Duration) async throws(EngineError) -> SignInFormSearch {
        let (session, page) = try lookup(tab)
        let began = ContinuousClock.now
        await session.goLiveForCredential(page)
        let timeout = max(timeout - began.duration(to: .now), .zero)
        return try await session.whileUnblocked(page, kind: .read) { () async throws(EngineError) in
            try await page.signInForm(request, timeout: timeout)
        }
    }
}

extension WebKitTab {
    /// The tab's half of `WebKitEngine.signInForm`.
    func signInForm(_ request: SignInFormRequest, timeout: Duration) async throws(EngineError) -> SignInFormSearch {
        let deadline = ContinuousClock.now + timeout
        func left() throws(EngineError) -> Duration {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw .timedOut(operation: "sign-in form search") }
            return remaining
        }
        let (read, _) = try await readingAcrossNavigation("read for the sign-in form", timeout: timeout) {
            (remaining: Duration) async throws(EngineError) -> ReaderRead in
            try await reader.read(timeout: remaining)
        }
        let fields = read.lines.compactMap(SignInFormFinder.Field.init)
        let choice: SignInFormFinder.Choice
        if request.namesFields {
            for ref in [request.username, request.password].compactMap({ $0 }) where read.line(for: ref) == nil {
                // Not in the new read: the ref is stale, said as an action says it.
                _ = try await reader.resolve(ref, timeout: try left())
            }
            choice = SignInFormFinder.given(username: request.username, password: request.password, among: fields)
        } else {
            choice = SignInFormFinder.find(among: fields)
        }
        let username: String?, password: String?
        switch choice {
        case .missing(.noFields):
            // A form inside a cross-origin frame the read had to leave out (ofs-285.1): say why, not that there is none.
            if let leftOut = read.degraded.first(where: { $0.hasPrefix(ReaderBridge.crossOriginFrameUnreachable) }) {
                throw .capabilityUnavailable("\(leftOut), so a sign-in form inside one cannot be found; nothing was filled")
            }
            return .missing(.noFields)
        case .missing(let miss): return .missing(miss)
        case .fields(let user, let pass):
            username = user
            password = pass
        }
        guard let ref = password ?? username else { return .missing(.noFields) }
        let target = try await reader.resolve(ref, timeout: try left())
        guard let frame = target.frame else {
            throw .capabilityUnavailable("the read could not tell which frame holds the sign-in form, so its origin is unknown")
        }
        let origin = try await reader.securityOrigin(of: frame, ref: ref, timeout: try left())
        return .found(SignInForm(username: username, password: password, origin: origin, isMainFrame: frame.isMainFrame))
    }
}

/// `SignInForm`'s rules over a read's lines, kept apart from WebKit so they can be tested on their own.
struct SignInFormFinder {
    /// What the rules need of one line with a ref.
    struct Field: Equatable {
        enum Kind: Equatable {
            /// An input of type password.
            case password
            /// A text, email or telephone input, or one with no type.
            case username
            /// Another field that takes text (a text area, a search or number input, editable content): it may be given by
            /// ref, never chosen.
            case otherText
            /// Anything else: a button, a link, a checkbox, a select, a date.
            case other
        }

        var ref: String
        var frameKey: String?
        var kind: Kind
        /// The input's type, lowercased ("" when it names none).
        var controlType: String
        /// The line's shown name: only matched against the username words, never returned.
        var name: String
        var rect: CGRect?
        var isUsable: Bool

        init(ref: String, frameKey: String?, kind: Kind, controlType: String = "", name: String = "", rect: CGRect? = nil,
             isUsable: Bool = true) {
            self.ref = ref
            self.frameKey = frameKey
            self.kind = kind
            self.controlType = controlType
            self.name = name
            self.rect = rect
            self.isUsable = isUsable
        }

        init?(_ line: ReaderLine) {
            guard let ref = line.ref, let element = line.element else { return nil }
            let kind: Kind
            if element.type == "input", element.controlType == "password" {
                kind = .password
            } else if element.type == "input", SignInFormFinder.usernameTypes.contains(element.controlType) {
                kind = .username
            } else if element.fieldKind != nil {
                kind = .otherText
            } else {
                kind = .other
            }
            self.init(ref: ref, frameKey: line.frameKey, kind: kind, controlType: element.controlType, name: line.name,
                      rect: element.rect, isUsable: !element.readState.disabled && !element.readState.readOnly)
        }
    }

    enum Choice: Equatable {
        case fields(username: String?, password: String?)
        case missing(SignInFormMiss)
    }

    /// Input types a username field can have.
    static let usernameTypes: Set<String> = ["", "text", "email", "tel"]
    /// Words in a field's name that say it takes the username, for a first step with several text fields.
    static let usernameWords = ["user", "e-mail", "email", "login", "log in", "account", "identifier", "sign in", "phone"]
    /// How far above the password field, in CSS pixels, the username field may end (a label, a hint, a gap between).
    static let usernameReach: CGFloat = 300
    /// How far to the side of the password field the username field may be (side by side in one row).
    static let usernameSideReach: CGFloat = 480

    /// The fields by `SignInForm`'s rules.
    static func find(among fields: [Field]) -> Choice {
        let usable = fields.filter(\.isUsable)
        let passwords = usable.filter { $0.kind == .password }
        if passwords.count > 1 { return .missing(.severalPasswordFields(passwords.map(\.ref))) }
        if let password = passwords.first {
            guard let at = usable.firstIndex(of: password) else { return .fields(username: nil, password: password.ref) }
            let before = usable[..<at].last { $0.kind == .username && $0.frameKey == password.frameKey && isNear($0, password) }
            return .fields(username: before?.ref, password: password.ref)
        }
        let usernames = usable.filter { $0.kind == .username }
        if usernames.isEmpty { return .missing(.noFields) }
        if usernames.count == 1 { return .fields(username: usernames[0].ref, password: nil) }
        let emails = usernames.filter { $0.controlType == "email" }
        if emails.count == 1 { return .fields(username: emails[0].ref, password: nil) }
        let named = usernames.filter { field in usernameWords.contains { field.name.lowercased().contains($0) } }
        if named.count == 1 { return .fields(username: named[0].ref, password: nil) }
        return .missing(.severalUsernameFields(usernames.map(\.ref)))
    }

    /// The fields the agent gave, checked: each must take text, and both must be in one frame.
    static func given(username: String?, password: String?, among fields: [Field]) -> Choice {
        let given = [username, password].compactMap { $0 }
        var frames: [String?] = []
        for ref in given {
            guard let field = fields.first(where: { $0.ref == ref }), field.kind != .other else { return .missing(.notATextField(ref)) }
            frames.append(field.frameKey)
        }
        if let first = frames.first, frames.contains(where: { $0 != first }) { return .missing(.differentFrames) }
        return .fields(username: username, password: password)
    }

    /// Whether `username` sits where a form's username field does relative to its password field: ending at most
    /// `usernameReach` above it, or beside it in the same row, and not far to either side. A field without a box (the read
    /// gave none) passes.
    static func isNear(_ username: Field, _ password: Field) -> Bool {
        guard let user = username.rect, let pass = password.rect else { return true }
        let gapAbove = pass.minY - user.maxY
        guard gapAbove <= usernameReach, user.minY <= pass.maxY else { return false }
        let sideGap = max(user.minX - pass.maxX, pass.minX - user.maxX, 0)
        return sideGap <= usernameSideReach
    }
}
