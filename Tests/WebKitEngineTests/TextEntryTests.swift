import AppKit
import ApplicationServices
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Text entry (ofs-vhe.11): paste-style and per-key entry, one-time-code groups, verification, the retry per key, the outcome,
/// in hidden product tabs (`WebKitEngine`, windowless views from `WebViewFactory` with beep and native popup suppression) on
/// the loopback fixtures `text-entry.html` and `text-entry-groups.html`. Each engine pins its route (`InputRouter.spiOnly`,
/// or `.scriptOnly`); none touches the process-wide registry. The pages record every input-related event with `isTrusted`,
/// so each test sees what was typed and how. No test clicks a `<select>`, date or color control.
///
/// Every page test ends by checking that no window or panel of this process appeared, that the app never became active,
/// that the page never beeped, that no menu or popover had to be stopped, and that the system clipboard did not change:
/// the general pasteboard's own change flag, read through HIServices' `PasteboardSynchronize` (metadata only, never the
/// contents), because `NSPasteboard.general` is redirected to a private board in this process once `PasteboardGate` is in
/// (ofs-vhe.32), so its `changeCount` would say nothing about the real one.
@MainActor
@Suite("Text entry", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct TextEntryTests {
    init() { _ = NSApplication.shared }

    // MARK: Rig

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let bridge: ReaderBridge
        let server: FixtureServer
        let global: String
        let menus = MenuWatch()
        let safetyNet = NativePopupSuppression.safetyNetCancellationCount
        let popovers = NativePopupSuppression.suppressedPopoverCount
        let suppressedMenus = NativePopupSuppression.suppressedMenuCount
        let clipboard = SystemClipboardWatch()

        @discardableResult
        func read() async throws -> ReaderRead {
            _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
            return try #require(bridge.held)
        }

        func ref(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
            let held = try #require(bridge.held, sourceLocation: sourceLocation)
            return try #require(held.lines.first { $0.name == name && $0.ref != nil }?.ref,
                                "no line \"\(name)\" with a ref in \(held.lines.compactMap { $0.ref == nil ? nil : "\($0.role) \($0.name)" })",
                                sourceLocation: sourceLocation)
        }

        @discardableResult
        func fill(_ name: String, _ text: String, replacing: Bool = true, entry: TextEntryMode = .automatic,
                  sensitivity: ActionSensitivity = .ordinary) async throws -> ActionOutcome {
            try await engine.perform(.fill(.ref(try ref(name)), text: text, replacing: replacing, entry: entry), sensitivity: sensitivity,
                                     in: tab, timeout: .seconds(20))
        }

        /// The fill's error; nil (and an issue) when it went through.
        func failure(_ name: String, _ text: String, replacing: Bool = true, entry: TextEntryMode = .automatic,
                     sensitivity: ActionSensitivity = .ordinary, sourceLocation: SourceLocation = #_sourceLocation) async -> EngineError? {
            do {
                let ref = try self.ref(name, sourceLocation: sourceLocation)
                let outcome = try await engine.perform(.fill(.ref(ref), text: text, replacing: replacing, entry: entry), sensitivity: sensitivity,
                                                       in: tab, timeout: .seconds(20))
                Issue.record("the fill went through: \(outcome)", sourceLocation: sourceLocation)
                return nil
            } catch let error as EngineError {
                return error
            } catch {
                Issue.record("\(error)", sourceLocation: sourceLocation)
                return nil
            }
        }

        func page(_ body: String) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        }

        func json(_ body: String) async throws -> Any {
            let text = try await page("return JSON.stringify(\(body))") as? String ?? "null"
            return try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
        }

        func values() async throws -> [String: Any] { try await json("window.\(global).values()") as? [String: Any] ?? [:] }
        func state() async throws -> [String: Any] { try await json("window.\(global).state") as? [String: Any] ?? [:] }
        func log() async throws -> [[String: Any]] { try await json("window.\(global).log") as? [[String: Any]] ?? [] }
        func reset() async throws { _ = try await page("window.\(global).reset(); document.activeElement && document.activeElement.blur(); return null") }

        /// The trusted keydowns the page saw, as their keys (`nil` for the password fields, which log lengths only).
        func keydowns() async throws -> [String] {
            try await log().filter { $0["type"] as? String == "keydown" && $0["trusted"] as? Bool == true }.map { $0["key"] as? String ?? "#" }
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            server.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible", sourceLocation: sourceLocation)
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created", sourceLocation: sourceLocation)
            #expect(NSApp.modalWindow == nil, sourceLocation: sourceLocation)
            #expect(!NSApp.isActive, sourceLocation: sourceLocation)
            #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "the page beeped", sourceLocation: sourceLocation)
            #expect(menus.trackingStarts == 0, "a menu began to track", sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.safetyNetCancellationCount == safetyNet, sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.suppressedPopoverCount == popovers, "a popover had to be swallowed", sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.suppressedMenuCount == suppressedMenus, "a menu had to be swallowed", sourceLocation: sourceLocation)
            #expect(clipboard.unchanged, "the system clipboard changed during the test", sourceLocation: sourceLocation)
        }
    }

    /// Whether the system's general (and find) pasteboard changed since the watch began, from HIServices' change flag
    /// (`kPasteboardModified`): metadata only, the contents never read.
    final class SystemClipboardWatch {
        private var boards: [Pasteboard] = []

        init() {
            for name in [kPasteboardClipboard, kPasteboardFind] {
                var board: Pasteboard?
                guard PasteboardCreate(name as CFString, &board) == noErr, let board else { continue }
                _ = PasteboardSynchronize(board)
                boards.append(board)
            }
        }

        var unchanged: Bool {
            // kPasteboardModified is 1 << 0 (HIServices/Pasteboard.h).
            !boards.isEmpty && boards.allSatisfy { PasteboardSynchronize($0).rawValue & 1 == 0 }
        }
    }

    private func rig(_ router: InputRouter, page: String = "text-entry.html") async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        engine.inputRouter = router
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        #expect(NativePopupSuppression.menuRoute != nil, "the product view has the popup suppression")
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(server.url(page)), timeout: .seconds(30))
        let rig = Rig(engine: engine, session: session, tab: tab, view: view, bridge: try engine.readerBridge(for: tab), server: server,
                      global: page == "text-entry.html" ? "__te" : "__teg")
        try await rig.read()
        return rig
    }

    /// Runs a page test's body once the registry is checked to be the environment's (the reads join through it, and the
    /// SPI route needs the interaction SPI, key presses included).
    private func exclusive(spi: Bool = true, _ body: () async throws -> Void) async throws {
        try await RegistrySwap.unstubbed {
            if spi {
                try #require(SPIRegistry.isUsable(.interactionByNode))
                try #require(SPIRegistry.isUsable(.interactionKeyPress))
            }
            try await body()
        }
    }

    // MARK: The plan, without a page

    private static func judgment(_ kind: String = "value", maxLength: Int = -1, oneTimeCode: Bool = false, boxes: Int? = nil) -> TextEntryJudgment? {
        var object: [String: Any] = ["status": "ok", "kind": kind, "role": "textbox", "maxLength": maxLength, "old": "", "oldLength": 0,
                                     "oneTimeCode": oneTimeCode]
        if let boxes { object["group"] = ["refs": (0..<boxes).map { "s1.\($0)" }, "index": 0, "count": boxes] }
        return TextEntryJudgment(object)
    }

    @Test("the plan: automatic pastes a field and types a one-time-code target per key; why a mismatch will not be typed again; what is refused first")
    func plans() throws {
        func plan(_ judgment: TextEntryJudgment?, _ text: String, replacing: Bool = true, mode: TextEntryMode = .automatic, keyPress: Bool = true,
                  route: ActionRoute = .spi) throws -> ReaderBridge.EntryPlan {
            try ReaderBridge.plan(try #require(judgment), text: text, replacing: replacing, mode: mode, keyPress: keyPress, route: route)
        }
        #expect(TextEntrySource.text.contains("const VERSION = \(TextEntryScript.version);"), "the script's version and Swift's agree")
        let field = Self.judgment()
        #expect(try plan(field, "hello") == ReaderBridge.EntryPlan(first: .pasteStyle, target: .field, groupRefs: nil, noRetry: nil, retriesPerKey: false))
        #expect(try plan(field, "héllo").noRetry == .textNotTypeable)
        #expect(try plan(field, "hello", keyPress: false).noRetry == .keyPressUnavailable)
        #expect(try plan(field, "hello", route: .script).noRetry == .notOnRoute)
        #expect(try plan(field, "hello", replacing: false).noRetry == .appending)
        #expect(try plan(Self.judgment(maxLength: 3), "hello").noRetry == .maxLength)
        #expect(try plan(Self.judgment("fixed"), "2026-12-24").noRetry == .fixedForm)
        #expect(try plan(field, "hello", mode: .pasteStyle).noRetry == .pasteStyleAsked)
        #expect(try plan(field, "hello", mode: .perKey) == ReaderBridge.EntryPlan(first: .perKey, target: .field, groupRefs: nil, noRetry: nil, retriesPerKey: true))
        #expect(try plan(field, "hello", replacing: false, mode: .perKey).retriesPerKey == false, "an append is not typed twice")
        // Inside a frame the key press does not reach the field: no retry per key, a one-time-code field is pasted.
        #expect(try ReaderBridge.plan(try #require(field), text: "hello", replacing: true, mode: .automatic, keyPress: true, route: .spi, inFrame: true).noRetry == .inFrame)
        #expect(try ReaderBridge.plan(try #require(Self.judgment(oneTimeCode: true)), text: "123456", replacing: true, mode: .automatic, keyPress: true,
                                      route: .spi, inFrame: true).first == .pasteStyle)
        // One-time codes: a field with a short text, a group of at least four boxes.
        let code = Self.judgment(oneTimeCode: true)
        #expect(try plan(code, "123456").first == .perKey && (try plan(code, "123456").target) == .oneTimeCodeField)
        #expect(try plan(code, "1234567890123").first == .pasteStyle, "past 12 characters")
        #expect(try plan(code, "123456", keyPress: false).first == .pasteStyle, "a single field still takes a paste")
        let group = Self.judgment(maxLength: 1, boxes: 6)
        #expect(try plan(group, "123456") == ReaderBridge.EntryPlan(first: .perKey, target: .oneTimeCodeGroup(boxes: 6),
                                                                    groupRefs: (0..<6).map { "s1.\($0)" }, noRetry: nil, retriesPerKey: false))
        #expect(try plan(Self.judgment(maxLength: 1, boxes: 3), "123").target == .field, "three boxes are no group")
        // An empty fill gets a group only to clear a filled code: emptied per key where keys reach the group, else the one box.
        #expect(try plan(group, "") == ReaderBridge.EntryPlan(first: .perKey, target: .oneTimeCodeGroup(boxes: 6),
                                                              groupRefs: (0..<6).map { "s1.\($0)" }, noRetry: nil, retriesPerKey: false))
        #expect(try plan(group, "", keyPress: false).groupRefs == nil && (try plan(group, "", route: .script).groupRefs) == nil)
        #expect(try ReaderBridge.plan(try #require(group), text: "", replacing: true, mode: .automatic, keyPress: true, route: .spi,
                                      inFrame: true).groupRefs == nil)
        // Editable content appended to on the SPI route is typed per key after its content.
        #expect(try plan(Self.judgment("editable"), " more", replacing: false).first == .perKey)
        // Refused before anything is sent.
        func refusal(_ body: () throws -> ReaderBridge.EntryPlan) -> EngineError? {
            do { _ = try body(); return nil } catch let error as EngineError { return error } catch { return nil }
        }
        #expect(refusal { try plan(field, "12€4", mode: .perKey) } == TextEntryRules.perKeyRefusal)
        #expect(refusal { try plan(group, "12345é") } == TextEntryRules.perKeyRefusal)
        guard case .capabilityUnavailable(_, .noInputRoute)? = refusal({ try plan(group, "123456", keyPress: false) }) else { Issue.record("no key press"); return }
        guard case .capabilityUnavailable(_, .noInputRoute)? = refusal({ try plan(group, "123456", route: .script) }) else { Issue.record("script route"); return }
        guard case .invalidRequest(let long)? = refusal({ try plan(group, "1234567") }), long.contains("boxes (6)") else { Issue.record("long code"); return }
        guard case .invalidRequest? = refusal({ try plan(Self.judgment("fixed"), "1", mode: .perKey) }) else { Issue.record("fixed per key"); return }
        guard case .invalidRequest? = refusal({ try plan(Self.judgment("not-text"), "1") }) else { Issue.record("not text"); return }
        guard case .capabilityUnavailable(_, .noInputRoute)? = refusal({ try ReaderBridge.plan(try #require(field), text: "abc", replacing: true, mode: .perKey,
                                                                                               keyPress: true, route: .spi, inFrame: true) }) else { Issue.record("per key in a frame"); return }
        guard case .capabilityUnavailable(let framed, .noInputRoute)? = refusal({ try ReaderBridge.plan(try #require(group), text: "123456", replacing: true,
                                                                                                        mode: .automatic, keyPress: true, route: .spi, inFrame: true) }),
              framed.contains("inside a frame") else { Issue.record("a group in a frame"); return }
    }

    // MARK: One-time codes

    @Test("automatic: a six-box one-time code is typed per key from its first box, the page moving the focus, and verified",
          .runLimit(.minutes(1)))
    func sixBoxGroup() async throws {
        try await exclusive {
            let rig = try await rig(.spiOnly)
            // From the fourth box, over a stale digit: the group is cleared and typed from its first box.
            _ = try await rig.page("document.getElementById('otp2').value = '9'; return null")
            try await rig.reset()
            let outcome = try await rig.fill("Digit 4", "123456")
            #expect(outcome.route == .spi)
            #expect(outcome.textEntry == TextEntryReport(entry: .perKey, target: .oneTimeCodeGroup(boxes: 6), verified: true, fieldKind: .input), "\(String(describing: outcome.textEntry))")
            let values = try await rig.values()
            #expect(values["otp"] as? String == "123456", "\(values)")
            #expect(try await rig.keydowns() == ["1", "2", "3", "4", "5", "6"])
            #expect(outcome.summary?.contains("one-time-code group's 6 boxes") == true, "\(outcome.summary ?? "nil")")
            #expect(try await rig.log().allSatisfy { $0["type"] as? String != "paste" && $0["inputType"] as? String != "insertFromPaste" })
            await rig.stop()
        }
    }

    @Test("automatic: one autocomplete=one-time-code field is typed per key; a long text in it is pasted", .runLimit(.minutes(1)))
    func oneTimeCodeField() async throws {
        try await exclusive {
            let rig = try await rig(.spiOnly)
            let outcome = try await rig.fill("One-time code", "482913")
            #expect(outcome.textEntry == TextEntryReport(entry: .perKey, target: .oneTimeCodeField, verified: true, fieldKind: .input))
            #expect(try await rig.values()["otpField"] as? String == "482913")
            #expect(try await rig.keydowns().count == 6)
            try await rig.reset()
            let long = try await rig.fill("One-time code", "1234567890123")
            #expect(long.textEntry == TextEntryReport(entry: .pasteStyle, verified: true, fieldKind: .input), "past 12 characters it is no code")
            #expect(try await rig.keydowns().isEmpty)
            await rig.stop()
        }
    }

    @Test("group boundaries: a lone box, three boxes, a run split by a field and boxes of two forms are no group; four wrapped boxes and four size-1 boxes are",
          .runLimit(.minutes(1)))
    func groupBoundaries() async throws {
        try await exclusive {
            let rig = try await rig(.spiOnly, page: "text-entry-groups.html")
            // A lone maxlength-1 field takes a paste, kept to its maxlength; not typed again.
            let lone = try await rig.fill("Lone box", "12")
            #expect(lone.textEntry?.target == .field && lone.textEntry?.entry == .pasteStyle)
            #expect(lone.textEntry?.mismatch?.cause == .maxLength(kept: 1) && lone.textEntry?.noRetry == .maxLength, "\(String(describing: lone.textEntry))")
            for name in ["Three 1", "Split 1", "Pair A1"] {
                let outcome = try await rig.fill(name, "12")
                #expect(outcome.textEntry?.target == .field, "\(name): \(String(describing: outcome.textEntry))")
            }
            var values = try await rig.values()
            #expect(values["three1"] as? String == "" && values["split1"] as? String == "" && values["pair1"] as? String == "", "nothing typed past the box: \(values)")
            // Four boxes, each in its own wrapper: a group, typed from the first.
            let wrapped = try await rig.fill("Wrapped 2", "4321")
            #expect(wrapped.textEntry == TextEntryReport(entry: .perKey, target: .oneTimeCodeGroup(boxes: 4), verified: true, fieldKind: .input), "\(String(describing: wrapped.textEntry))")
            // Four size-1 boxes whose page never moves the focus: Offstage moves it after its wait.
            let sized = try await rig.fill("Sized 1", "9876")
            #expect(sized.textEntry == TextEntryReport(entry: .perKey, target: .oneTimeCodeGroup(boxes: 4), verified: true, fieldKind: .input), "\(String(describing: sized.textEntry))")
            values = try await rig.values()
            #expect(["wrapped0", "wrapped1", "wrapped2", "wrapped3"].map { values[$0] as? String ?? "?" } == ["4", "3", "2", "1"], "\(values)")
            #expect(["sized0", "sized1", "sized2", "sized3"].map { values[$0] as? String ?? "?" } == ["9", "8", "7", "6"], "\(values)")
            // A text longer than the group is refused before anything is typed.
            guard case .invalidRequest(let long)? = await rig.failure("Wrapped 1", "12345") else { Issue.record("a long code went through"); return }
            #expect(long.contains("boxes (4)"), "\(long)")
            await rig.stop()
        }
    }

    // MARK: Fields that resist pasting

    @Test("automatic: a keydown-checking field and a paste-blocking field take the text on the per-key retry, and say so",
          .runLimit(.minutes(1)))
    func retryPerKey() async throws {
        try await exclusive {
            let rig = try await rig(.spiOnly)
            let keyed = try await rig.fill("Keyed field", "abc123")
            #expect(keyed.textEntry == TextEntryReport(entry: .pasteStyleThenPerKey, attempts: 2, verified: true, fieldKind: .input), "\(String(describing: keyed.textEntry))")
            #expect(keyed.summary?.contains("typed the text again per key") == true, "\(keyed.summary ?? "nil")")
            let nopaste = try await rig.fill("No paste field", "hello")
            #expect(nopaste.textEntry == TextEntryReport(entry: .pasteStyleThenPerKey, attempts: 2, verified: true, fieldKind: .input), "\(String(describing: nopaste.textEntry))")
            let values = try await rig.values()
            #expect(values["keyed"] as? String == "abc123" && values["nopaste"] as? String == "hello", "\(values)")
            let state = try await rig.state()
            #expect((state["keyedRejected"] as? Int ?? 0) >= 1 && (state["pasteBlocked"] as? Int ?? 0) >= 1, "the paste was tried first: \(state)")
            // Asked for paste-style, the paste-blocking field is reported, never retried.
            let asked = try await rig.fill("No paste field", "again", entry: .pasteStyle)
            #expect(asked.textEntry?.entry == .pasteStyle && asked.textEntry?.verified == false && asked.textEntry?.noRetry == .pasteStyleAsked,
                    "\(String(describing: asked.textEntry))")
            #expect(asked.textEntry?.mismatch?.shownValue == "hello", "the field kept its value")
            await rig.stop()
        }
    }

    @Test("automatic: a phone mask's value differs and is reported with the shown value, as an outcome, not an error", .runLimit(.minutes(1)))
    func phoneMask() async throws {
        try await exclusive {
            let rig = try await rig(.spiOnly)
            let outcome = try await rig.fill("Phone", "5551234567")
            let entry = try #require(outcome.textEntry)
            #expect(entry.entry == .pasteStyleThenPerKey && entry.attempts == 2 && !entry.verified, "\(entry)")
            #expect(entry.mismatch == TextEntryMismatch(shownValue: "(555) 123-4567", expectedLength: 10, cause: .pageChanged), "\(entry)")
            #expect(try await rig.values()["phone"] as? String == "(555) 123-4567")
            await rig.stop()
        }
    }

    @Test("React-style controlled input, maxlength, editable content and a Lexical-style editor", .runLimit(.minutes(1)))
    func otherFields() async throws {
        try await exclusive {
            let rig = try await rig(.spiOnly)
            #expect(try await rig.fill("React field", "tracked").textEntry?.verified == true)
            let state = try await rig.state()
            #expect(state["reactChanges"] as? Int == 1 && state["reactSetterCalls"] as? Int == 0, "\(state)")
            let limited = try await rig.fill("Limited field", "abcdefg")
            #expect(limited.textEntry?.mismatch == TextEntryMismatch(shownValue: "abcde", expectedLength: 7, cause: .maxLength(kept: 5)))
            #expect(limited.textEntry?.noRetry == .maxLength && limited.textEntry?.attempts == 1)
            #expect(try await rig.fill("Editable", "hello there").textEntry?.verified == true)
            #expect(try await rig.fill("Lexical editor", "hello").textEntry?.verified == true, "the page canceled beforeinput and made the change itself")
            let values = try await rig.values()
            #expect(values["editable"] as? String == "hello there" && values["lexical"] as? String == "hello", "\(values)")
            #expect((try await rig.state()["lexicalHandled"] as? Int ?? 0) >= 1)
            await rig.stop()
        }
    }

    @Test("a field the page replaces on input cannot be read back: reported unreadable, not an error, not retried; a secret's summary says not verified",
          .runLimit(.minutes(1)))
    func replacedField() async throws {
        try await exclusive {
            let rig = try await rig(.spiOnly)
            let outcome = try await rig.fill("Replaced field", "abc")
            #expect(outcome.textEntry == TextEntryReport(entry: .pasteStyle, verified: false, unreadable: .replaced, fieldKind: .input), "\(String(describing: outcome.textEntry))")
            #expect(try await rig.values()["replaced"] as? String == "abc", "the text went in")
            // A secret: not an error, but never the plain "filled" of a verified secret fill, and no value anywhere.
            let secret = try await rig.fill("Replaced password", "fx-Replaced-5", sensitivity: .carriesSecret)
            #expect(secret.summary == ActionOutcome.unverifiedFillSummary, "\(secret.summary ?? "nil")")
            #expect(secret.textEntry == TextEntryReport(entry: .pasteStyle, verified: false, unreadable: .replaced, fieldKind: .input), "\(String(describing: secret.textEntry))")
            #expect(!String(describing: secret).contains("fx-Replaced"))
            #expect(try await rig.values()["replacedSecretLength"] as? Int == 13, "the secret went in")
            await rig.stop()
        }
    }

    @Test("frames: per key into a field of a frame is refused, nothing typed; paste-style is verified; a frame that removes itself on input leaves a secret fill unverified",
          .runLimit(.minutes(1)))
    func frames() async throws {
        try await exclusive {
            let rig = try await rig(.spiOnly)
            try await rig.reset()
            // Measured: WebKit's key press with no node id goes to the main frame's document even when the frame's field has the
            // focus (the keys landed on the main page's body), so per-key entry inside a frame is refused before anything is
            // typed, and a one-time-code field there is pasted.
            guard case .capabilityUnavailable(let detail, .noInputRoute)? = await rig.failure("Frame field", "frame-42", entry: .perKey) else {
                Issue.record("per-key entry went ahead inside a frame"); await rig.stop(); return
            }
            #expect(detail.contains("inside a frame"), "\(detail)")
            var values = try await rig.values()
            #expect(values["frameField"] as? String == "" && (values["frameKeys"] as? [Any])?.isEmpty == true, "\(values)")
            #expect(try await rig.log().allSatisfy { !($0["type"] as? String ?? "").hasPrefix("key") }, "no key reached the main page either")
            let pasted = try await rig.fill("Frame field", "frame-42")
            #expect(pasted.textEntry == TextEntryReport(entry: .pasteStyle, verified: true, fieldKind: .input), "\(String(describing: pasted.textEntry))")
            values = try await rig.values()
            #expect(values["frameField"] as? String == "frame-42", "\(values)")
            let left = try await rig.fill("Leaving password", "fx-Leaving-8", sensitivity: .carriesSecret)
            #expect(left.summary == ActionOutcome.unverifiedFillSummary, "\(left.summary ?? "nil")")
            #expect(left.textEntry == TextEntryReport(entry: .pasteStyle, verified: false, unreadable: .pageLeft, fieldKind: .input), "\(String(describing: left.textEntry))")
            #expect(!String(describing: left).contains("fx-Leaving"))
            values = try await rig.values()
            #expect(values["leavingFrameGone"] as? Bool == true, "\(values)")
            await rig.stop()
        }
    }

    @Test("per-key: the page moving the focus away after a key ends the entry; the field it moved to gets nothing", .runLimit(.minutes(1)))
    func focusLeft() async throws {
        try await exclusive {
            let rig = try await rig(.spiOnly)
            let outcome = try await rig.fill("Jumpy field", "abcd", entry: .perKey)
            #expect(outcome.textEntry?.mismatch?.cause == .focusLeft(afterKeys: 2) && outcome.textEntry?.attempts == 1,
                    "\(String(describing: outcome.textEntry))")
            let values = try await rig.values()
            #expect(values["jumpy"] as? String == "ab" && values["jumpTarget"] as? String == "", "\(values)")
            await rig.stop()
        }
    }

    @Test("per key: a page that takes the focus as a key is sent gets nothing from it; the key guard cancels the key in the field's frame",
          .runLimit(.minutes(1)))
    func keyGuard() async throws {
        try await exclusive {
            let rig = try await rig(.spiOnly)
            try await rig.reset()
            // The page moves the focus inside the third key's keydown handler, after Offstage's focus check for it: WebKit would
            // send that key's character to the thief target.
            let keyed = try await rig.fill("Key thief field", "abcdef", entry: .perKey)
            #expect(keyed.textEntry?.mismatch?.cause == .focusLeft(afterKeys: 2) && keyed.textEntry?.attempts == 1, "\(String(describing: keyed.textEntry))")
            #expect(keyed.summary?.contains("canceled 1 key that reached another element") == true, "\(keyed.summary ?? "nil")")
            var values = try await rig.values()
            #expect(values["keythief"] as? String == "ab" && values["thiefTargetLength"] as? Int == 0, "\(values)")
            let reached = try await rig.log().filter { $0["id"] as? String == "thiefTarget" && ["keypress", "beforeinput", "input", "keyup"].contains($0["type"] as? String ?? "") }
            #expect(reached.isEmpty, "the stolen key reached the thief target: \(reached)")
            // A secret: fails with no value, and the thief target got nothing.
            try await rig.reset()
            let secret = await rig.failure("Thief password", "fx-Thief-99", entry: .perKey, sensitivity: .carriesSecret)
            #expect(secret == .actionFailed("fill failed: value not accepted"), "\(String(describing: secret))")
            #expect(!String(describing: secret).contains("fx-Thief"))
            values = try await rig.values()
            #expect(values["thiefSecretLength"] as? Int == 2 && values["thiefTargetLength"] as? Int == 0, "\(values)")
            // A timer that moves the focus back and forth every 3 ms from the first character on: whatever went in went into the
            // field, in order, and the thief target got nothing.
            try await rig.reset()
            let text = "abcdefghij"
            let timed = try await rig.fill("Timer thief field", text, entry: .perKey)
            values = try await rig.values()
            let state = try await rig.state()
            try await rig.reset()
            #expect(values["thiefTargetLength"] as? Int == 0, "\(values)")
            let typed = values["timerthief"] as? String ?? "?"
            var rest = Substring(text)
            #expect(typed.allSatisfy { character in
                guard let at = rest.firstIndex(of: character) else { return false }
                rest = rest[rest.index(after: at)...]
                return true
            }, "\(typed) is not drawn from \(text) in order")
            if timed.textEntry?.verified != true {
                guard case .focusLeft? = timed.textEntry?.mismatch?.cause else {
                    Issue.record("\(String(describing: timed.textEntry))"); await rig.stop(); return
                }
            }
            print("TEXT-ENTRY-TIMER-THIEF typed \(typed.count) of \(text.count), steals \(state["timerSteals"] ?? "?"), summary: \(timed.summary ?? "nil")")
            // The page moves the focus into a frame's field inside the third key's keydown handler: WebKit sends that key no
            // further (the focused frame changed), the frame's field gets nothing, and no more keys are sent.
            try await rig.reset()
            let framed = try await rig.fill("Frame thief field", "abcdef", entry: .perKey)
            values = try await rig.values()
            #expect(values["framethief"] as? String == "ab" && values["frameField"] as? String == "" && (values["frameKeys"] as? [Any])?.isEmpty == true, "\(values)")
            guard case .focusLeft? = framed.textEntry?.mismatch?.cause else { Issue.record("\(String(describing: framed.textEntry))"); await rig.stop(); return }
            print("TEXT-ENTRY-FRAME-THIEF \(String(describing: framed.textEntry?.mismatch?.cause)) summary: \(framed.summary ?? "nil")")
            await rig.stop()
        }
    }

    // MARK: Per-key limits

    @Test("per-key: text outside printable ASCII is refused before anything is typed, the field unchanged; paste-style types it",
          .runLimit(.minutes(1)))
    func perKeyRefusal() async throws {
        try await exclusive {
            let rig = try await rig(.spiOnly)
            try await rig.reset()
            for text in ["12€4", "café", "año", "Straße", "a\tb"] {
                guard case .invalidRequest(let message)? = await rig.failure("Prefilled field", text, entry: .perKey) else {
                    Issue.record("\(text) went through per key"); continue
                }
                #expect(message.hasPrefix("per-key entry unsupported for this text"), "\(message)")
                #expect(!message.contains(text), "the refusal does not quote the text")
            }
            // A secret's refusal keeps the same words and nothing of the text.
            guard case .invalidRequest(let secret)? = await rig.failure("Password", "pässword", entry: .perKey, sensitivity: .carriesSecret) else {
                Issue.record("a secret went through per key"); return
            }
            #expect(secret.hasPrefix("per-key entry unsupported for this text") && !secret.contains("pässword"))
            // A one-time-code group in automatic mode refuses such text the same way.
            guard case .invalidRequest(let group)? = await rig.failure("Digit 1", "12345é") else { Issue.record("the group took it"); return }
            #expect(group.hasPrefix("per-key entry unsupported for this text"))
            let values = try await rig.values()
            #expect(values["prefilled"] as? String == "hello" && values["otp"] as? String == "" && values["secretLength"] as? Int == 0, "\(values)")
            let seen = try await rig.log().filter { $0["type"] as? String != "focusin" && $0["type"] as? String != "focusout" }
            #expect(seen.isEmpty, "nothing was typed or cleared: \(seen)")
            // Accented Latin-1 letters go in paste-style, verified.
            let accents = try await rig.fill("Plain field", "café año Straße")
            #expect(accents.textEntry == TextEntryReport(entry: .pasteStyle, verified: true, fieldKind: .input))
            #expect(try await rig.values()["plain"] as? String == "café año Straße")
            await rig.stop()
        }
    }

    @Test("per-key: every printable ASCII character types as itself, verified", .runLimit(.minutes(1)))
    func perKeyASCII() async throws {
        try await exclusive {
            let rig = try await rig(.spiOnly)
            // Every printable character once, then quotes and dashes in context, where the Mac's smart quotes and dashes would
            // change them if the substitutions were on in this process (TextSubstitution).
            #expect(TextSubstitution.isDisabled, "the product view's factory switches WebKit's text substitutions off for the process")
            let text = "Az09 !\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~ He said \"it's done\" -- 'ok'"
            let outcome = try await rig.fill("Plain field", text, entry: .perKey)
            #expect(outcome.textEntry == TextEntryReport(entry: .perKey, verified: true, fieldKind: .input), "\(String(describing: outcome.textEntry))")
            #expect(try await rig.values()["plain"] as? String == text)
            #expect(try await rig.keydowns().count == text.count)
            await rig.stop()
        }
    }

    // MARK: Append

    @Test("append: the old value followed by the text is verified, in a field and in editable content", .runLimit(.minutes(1)))
    func append() async throws {
        try await exclusive {
            let rig = try await rig(.spiOnly)
            let field = try await rig.fill("Prefilled field", " world", replacing: false)
            #expect(field.textEntry == TextEntryReport(entry: .pasteStyle, verified: true, fieldKind: .input), "\(String(describing: field.textEntry))")
            #expect(try await rig.values()["prefilled"] as? String == "hello world")
            try await rig.fill("Editable", "first")
            let editable = try await rig.fill("Editable", " second", replacing: false)
            #expect(editable.textEntry == TextEntryReport(entry: .perKey, verified: true, fieldKind: .editable), "typed after the content: \(String(describing: editable.textEntry))")
            #expect(try await rig.values()["editable"] as? String == "first second")
            // An append whose value differs is not typed again: emptying the field would lose its old value.
            let phone = try await rig.fill("Phone", "555", replacing: false)
            #expect(phone.textEntry?.noRetry == .appending && phone.textEntry?.attempts == 1, "\(String(describing: phone.textEntry))")
            await rig.stop()
        }
    }

    // MARK: Secrets

    @Test("a secret fill is verified with no value in any output; a secret the page does not keep fails with no value", .runLimit(.minutes(1)))
    func secrets() async throws {
        try await exclusive {
            let rig = try await rig(.spiOnly)
            let secret = "fx-Secret-7Qz\"\\path"
            let outcome = try await rig.fill("Password", secret, sensitivity: .carriesSecret)
            #expect(outcome.summary == ActionOutcome.filledSummary)
            #expect(outcome.textEntry == TextEntryReport(entry: .pasteStyle, verified: true, fieldKind: .input))
            #expect(!String(describing: outcome).contains("fx-Secret"))
            #expect(try await rig.values()["secretLength"] as? Int == secret.count)
            let failed = await rig.failure("Short password", secret, sensitivity: .carriesSecret)
            #expect(failed == .actionFailed("fill failed: value not accepted"), "\(String(describing: failed))")
            #expect(!String(describing: failed).contains("fx-Secret"))
            #expect(!String(describing: try await rig.log()).contains("fx-Secret"), "the page's log holds lengths only")
            // Typed per key, verified the same way.
            let keyed = try await rig.fill("Password", "fx-Typed-42", entry: .perKey, sensitivity: .carriesSecret)
            #expect(keyed.summary == ActionOutcome.filledSummary && keyed.textEntry == TextEntryReport(entry: .perKey, verified: true, fieldKind: .input))
            // Automatic mode retries a secret per key too: a password field that refuses pastes takes it on the retry. Both entries
            // go by the SPI route into the same field (one route, no route failed), and the page saw keys by length only.
            let blocked = try await rig.fill("No paste password", "fx-Blocked-31", sensitivity: .carriesSecret)
            #expect(blocked.summary == ActionOutcome.filledSummary)
            #expect(blocked.textEntry == TextEntryReport(entry: .pasteStyleThenPerKey, attempts: 2, verified: true, fieldKind: .input), "\(String(describing: blocked.textEntry))")
            #expect(blocked.route == .spi && blocked.failedRoutes.isEmpty, "\(blocked)")
            #expect(!String(describing: blocked).contains("fx-Blocked"))
            #expect(try await rig.values()["nopasteSecretLength"] as? Int == 13)
            #expect((try await rig.state()["pasteBlocked"] as? Int ?? 0) >= 1, "the paste was tried first")
            let blockedKeys = try await rig.log().filter { $0["id"] as? String == "nopastesecret" && $0["type"] as? String == "keydown" && $0["trusted"] as? Bool == true }
            #expect(blockedKeys.count == 13 && blockedKeys.allSatisfy { $0["key"] == nil }, "\(blockedKeys.count) keydowns")
            // The text entry script's source never holds a fill's text: it arrives as an argument.
            #expect(!TextEntryScript.expression("paste(ref, text, replacing, secret)").contains("fx-"))
            await rig.stop()
        }
    }

    @Test("a secret one-time code: typed per key into the six boxes from any box, verified, with the code in no output; the single field the same",
          .runLimit(.minutes(1)))
    func secretGroup() async throws {
        try await exclusive {
            let rig = try await rig(.spiOnly)
            try await rig.reset()
            // Per key, from the fourth box: the boxes' maxlength of 1 is no refusal, the group's size is the limit.
            let code = "804317"
            let keyed = try await rig.fill("Digit 4", code, entry: .perKey, sensitivity: .carriesSecret)
            #expect(keyed.summary == ActionOutcome.filledSummary)
            #expect(keyed.textEntry == TextEntryReport(entry: .perKey, target: .oneTimeCodeGroup(boxes: 6), verified: true, fieldKind: .input), "\(String(describing: keyed.textEntry))")
            #expect(!String(describing: keyed).contains(code))
            #expect(try await rig.values()["otp"] as? String == code)
            #expect(try await rig.keydowns() == code.map(String.init), "six trusted keydowns, one per digit, from the first box")
            #expect(try await rig.log().allSatisfy { $0["type"] as? String != "paste" && $0["inputType"] as? String != "insertFromPaste" }, "nothing pasted")
            // Automatic mode, from the first box, over the old code.
            try await rig.reset()
            let automatic = try await rig.fill("Digit 1", "590261", sensitivity: .carriesSecret)
            #expect(automatic.summary == ActionOutcome.filledSummary)
            #expect(automatic.textEntry == TextEntryReport(entry: .perKey, target: .oneTimeCodeGroup(boxes: 6), verified: true, fieldKind: .input), "\(String(describing: automatic.textEntry))")
            let automaticKeys = try await rig.keydowns()
            #expect(try await rig.values()["otp"] as? String == "590261" && automaticKeys.count == 6, "\(automaticKeys.count) keydowns")
            // A code longer than the group: refused before anything is typed, as a category only.
            try await rig.reset()
            #expect(await rig.failure("Digit 2", "1234567", sensitivity: .carriesSecret) == .actionFailed(SecretActionFailure.invalidRequest.message))
            let refusedKeys = try await rig.keydowns()
            #expect(try await rig.values()["otp"] as? String == "590261" && refusedKeys.isEmpty, "\(refusedKeys.count) keydowns")
            // The single autocomplete=one-time-code field.
            let field = try await rig.fill("One-time code", "771205", sensitivity: .carriesSecret)
            #expect(field.summary == ActionOutcome.filledSummary && field.textEntry == TextEntryReport(entry: .perKey, target: .oneTimeCodeField, verified: true, fieldKind: .input))
            #expect(try await rig.values()["otpField"] as? String == "771205")
            await rig.stop()
        }
    }

    @Test("a dev pin's whole-text-key-press fault (ofs-57v.10): a secret's per-key entry goes as one key press, which WebKit types character by character; verified, with the text in no output",
          .runLimit(.minutes(1)))
    func wholeTextKeyPressFault() async throws {
        try await exclusive {
            var router = InputRouter.spiOnly
            router.faults = [.wholeTextKeyPress]
            let rig = try await rig(router)
            try await rig.reset()
            let fired = InputFaultLog.wholeTextKeyPresses
            // The single autocomplete=one-time-code field: typed per key, so the whole code goes as one key press.
            let code = "804317"
            let field = try await rig.fill("One-time code", code, sensitivity: .carriesSecret)
            #expect(field.summary == ActionOutcome.filledSummary)
            #expect(field.textEntry == TextEntryReport(entry: .perKey, target: .oneTimeCodeField, verified: true, fieldKind: .input),
                    "\(String(describing: field.textEntry))")
            #expect(!String(describing: field).contains(code))
            #expect(try await rig.values()["otpField"] as? String == code)
            #expect(InputFaultLog.wholeTextKeyPresses == fired + 1, "the fault fired once")
            #expect(try await rig.keydowns().count == code.count, "WebKit typed each character with a trusted key press")
            // A password field that refuses pastes: the per-key retry goes as one key press too, and is verified.
            let blocked = try await rig.fill("No paste password", "fx-Blocked-31", sensitivity: .carriesSecret)
            #expect(blocked.summary == ActionOutcome.filledSummary)
            #expect(blocked.textEntry == TextEntryReport(entry: .pasteStyleThenPerKey, attempts: 2, verified: true, fieldKind: .input),
                    "\(String(describing: blocked.textEntry))")
            #expect(!String(describing: blocked).contains("fx-Blocked"))
            #expect(try await rig.values()["nopasteSecretLength"] as? Int == 13)
            #expect(InputFaultLog.wholeTextKeyPresses == fired + 2, "the fault fired on the retry")
            await rig.stop()
        }
    }

    @Test("without the fault, per-key entry sends one key press per character and the fault never fires", .runLimit(.minutes(1)))
    func noFaultByDefault() async throws {
        try await exclusive {
            let rig = try await rig(.spiOnly)
            try await rig.reset()
            let fired = InputFaultLog.wholeTextKeyPresses
            let field = try await rig.fill("One-time code", "771205", sensitivity: .carriesSecret)
            #expect(field.textEntry == TextEntryReport(entry: .perKey, target: .oneTimeCodeField, verified: true, fieldKind: .input))
            #expect(InputFaultLog.wholeTextKeyPresses == fired)
            #expect(InputRouter.standard.faults.isEmpty && WebKitEngine.router(pinnedBy: InputRoutePin(route: .spi, missing: []), from: .standard).faults.isEmpty)
            #expect(WebKitEngine.router(pinnedBy: InputRoutePin(route: .spi, missing: [], faults: [.wholeTextKeyPress]), from: .standard).faults
                    == [.wholeTextKeyPress])
            await rig.stop()
        }
    }

    // MARK: The script route

    @Test("script route: paste-style through WebKit's editing command (trusted input events, its own label); per-key has no input route",
          .runLimit(.minutes(1)))
    func scriptRoute() async throws {
        try await exclusive(spi: false) {
            let rig = try await rig(.scriptOnly)
            try await rig.reset()
            let outcome = try await rig.fill("Plain field", "hello")
            #expect(outcome.route == .scriptEditing && outcome.textEntry == TextEntryReport(entry: .pasteStyle, verified: true, fieldKind: .input), "\(outcome)")
            let log = try await rig.log().filter { $0["id"] as? String == "plain" }
            let inputs = log.filter { ["beforeinput", "input"].contains($0["type"] as? String ?? "") }
            #expect(inputs.count == 2 && inputs.allSatisfy { $0["trusted"] as? Bool == true && $0["inputType"] as? String == "insertText" }, "\(log)")
            #expect(!log.contains { ["keydown", "pointerdown", "click", "paste"].contains($0["type"] as? String ?? "") }, "\(log)")
            // Not a paste, so the paste-blocking field takes it; the mask is reported, not retried.
            #expect(try await rig.fill("No paste field", "hello").textEntry?.verified == true)
            let phone = try await rig.fill("Phone", "5551234567")
            #expect(phone.textEntry?.mismatch?.shownValue == "(555) 123-4567" && phone.textEntry?.noRetry == .notOnRoute)
            let append = try await rig.fill("Prefilled field", " world", replacing: false)
            let prefilled = try await rig.values()["prefilled"] as? String
            #expect(append.textEntry?.verified == true && prefilled == "hello world")
            // Per-key, and a one-time-code group in automatic mode, have no input route here.
            guard case .capabilityUnavailable(let perKey, .noInputRoute)? = await rig.failure("Plain field", "x", entry: .perKey) else {
                Issue.record("a per-key fill went through on the script route"); return
            }
            #expect(perKey.contains("per key"), "\(perKey)")
            guard case .capabilityUnavailable(let group, .noInputRoute)? = await rig.failure("Digit 1", "123456") else {
                Issue.record("a one-time-code group was pasted on the script route"); return
            }
            #expect(group.contains("one-time-code group"), "\(group)")
            #expect(try await rig.values()["otp"] as? String == "", "nothing went into the boxes")
            // A secret: verified, and the fixed summary.
            let secret = try await rig.fill("Password", "fx-Script-9", sensitivity: .carriesSecret)
            #expect(secret.summary == ActionOutcome.filledSummary && secret.textEntry?.verified == true && secret.route == .scriptEditing)
            #expect(await rig.failure("Short password", "fx-Script-9", sensitivity: .carriesSecret) == .actionFailed("fill failed: value not accepted"))
            await rig.stop()
        }
    }
}
