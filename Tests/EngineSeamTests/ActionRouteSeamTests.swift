import Foundation
import MCP
import MCPTools
import OffstageEngine
import Testing

/// The route an action outcome names (ofs-vhe.9) and the reply's `input:` line it becomes.
@Suite("Action routes at the seam")
struct ActionRouteSeamTests {
    @Test("each engine route maps to the reply's input route, and the script route says untrusted in both places")
    func routes() {
        #expect(InputRoute(ActionRoute.spi) == .spi)
        #expect(InputRoute(ActionRoute.nsevent) == .nsevent)
        #expect(InputRoute(ActionRoute.script) == .js)
        #expect(InputRoute(of: ActionOutcome(summary: nil)) == nil, "an engine that does not say gives no route")
        #expect(InputRoute(of: ActionOutcome(summary: "x", route: .script)) == .js)
        #expect(ActionRoute.allCases.map(\.rawValue) == ["spi", "nsevent", "script", "script-editing"])
        #expect(ActionRoute.script.summary.contains("untrusted") && !ActionRoute.script.isTrusted)
        for route in [ActionRoute.spi, .nsevent] { #expect(!route.summary.contains("untrusted") && route.isTrusted) }
        // The script route's editing command (ofs-vhe.11): trusted input events, delivered by the script route's driver,
        // and its own reply route, which says there were no key or pointer events.
        #expect(ActionRoute.scriptEditing.isTrusted && ActionRoute.scriptEditing.driverRoute == .script)
        #expect(ActionRoute.allCases.filter { $0 != .scriptEditing }.allSatisfy { $0.driverRoute == $0 })
        #expect(InputRoute(ActionRoute.scriptEditing) == .jsEdit && InputRoute.jsEdit.rawValue == "js-edit")
        #expect(InputRoute(of: ActionOutcome(summary: "x", route: .scriptEditing)) == .jsEdit)

        let outcome = ActionOutcome(summary: "Clicked.", route: .script)
        let reply = ToolReply.action("Clicked the button.", url: "http://127.0.0.1:8000/", title: "Fixture", pageChanged: false,
                                     input: InputRoute(of: outcome))
        let result = ResponseContract(redaction: RedactionSet())
            .render(reply, tool: .click, caller: CallerIdentity(claudeSessionID: nil, projectDirectory: nil, connectionID: 1))
        guard case .text(let text, _, _)? = result.content.first else { Issue.record("no text in \(result.content)"); return }
        #expect(text.contains("input: js (script events; the page sees them as untrusted input)"), "\(text)")
        #expect(result.isError != true)
    }

    @Test("delivered(by:) names the route and keeps the summary and the held dialog")
    func delivered() {
        let dialog = PageDialog(id: 3, tab: TabID("t"), kind: .confirm, message: "Sure?", defaultText: nil, origin: nil, isMainFrame: true)
        let outcome = ActionOutcome(summary: "done", openedDialog: dialog).delivered(by: .spi)
        #expect(outcome == ActionOutcome(summary: "done", openedDialog: dialog, route: .spi))
        #expect(outcome.failedRoutes.isEmpty)
        #expect(ActionOutcome(summary: ActionOutcome.filledSummary, route: .script).summary == "filled")
        let failed = [RouteFailure(route: .spi, reason: .refusedByWebKit)]
        let fellThrough = ActionOutcome(summary: "Clicked.").delivered(by: .script, after: failed)
        #expect(fellThrough.route == .script && fellThrough.failedRoutes == failed)
        #expect(fellThrough.withClipboardWrites([]).failedRoutes == failed, "the clipboard step keeps the failed routes")
    }

    @Test("after a fallthrough the reply's input line names the route that ran and the route that failed first, with why (ofs-vhe.10)")
    func fallthroughLine() {
        func line(_ outcome: ActionOutcome) -> String? {
            let reply = ToolReply.action("Clicked the button.", url: "http://127.0.0.1:8000/", title: "Fixture", pageChanged: false)
                .withInput(from: outcome)
            let result = ResponseContract(redaction: RedactionSet())
                .render(reply, tool: .click, caller: CallerIdentity(claudeSessionID: nil, projectDirectory: nil, connectionID: 1))
            guard case .text(let text, _, _)? = result.content.first else { return nil }
            return text.split(separator: "\n").first { $0.hasPrefix("input: ") }.map(String.init)
        }
        let first = ActionOutcome(summary: "x", route: .spi)
        #expect(line(first) == "input: spi", "no fallthrough, no note")
        let after = ActionOutcome(summary: "x", route: .script, failedRoutes: [RouteFailure(route: .spi, reason: .refusedByWebKit)])
        #expect(line(after) == "input: js (script events; the page sees them as untrusted input); "
            + "spi failed first: WebKit refused the interaction before anything reached the page")
        let two = ActionOutcome(summary: "x", route: .script, failedRoutes: [
            RouteFailure(route: .spi, reason: .unavailable("input.interaction.click")),
            RouteFailure(route: .nsevent, reason: .timedOutBeforeSending),
        ])
        #expect(line(two) == "input: js (script events; the page sees them as untrusted input); "
            + "spi failed first: input.interaction.click is unavailable; then nsevent failed: it timed out before sending anything")
        let reasons: [RouteFailure.Reason] = [.unavailable("text extraction on this web view"), .refusedByWebKit, .targetUnaddressable,
                                              .timedOutBeforeSending, .notOnRoute("a date field takes no per-key entry")]
        for reason in reasons {
            let text = RouteFailure(route: .spi, reason: reason).reasonText
            #expect(!text.isEmpty && !text.contains("\n"), "\(reason): \(text)")
        }
        // A route's own limit is told in its own words (ofs-5uz.3).
        #expect(RouteFailure(route: .nsevent, reason: .notOnRoute("a date field takes no per-key entry")).reasonText
                == "a date field takes no per-key entry")
        // A tool that sends no input says nothing about routes.
        #expect(ToolReply.note("Done.").failedInputRoutes.isEmpty)
    }

    @Test("capabilityUnavailable carries a typed gap: the menu gate, a route's own limit and no route are told apart without the text")
    func capabilityGaps() {
        let menu = EngineError.capabilityUnavailable("popups.menu-gate is unavailable", gap: .menuGate)
        let script = EngineError.capabilityUnavailable("press is not available on the script route", gap: .notOnRoute(.script))
        let system = EngineError.capabilityUnavailable("input.interaction.click is unavailable")
        guard case .capabilityUnavailable(_, .system) = system else { Issue.record("the default gap is .system"); return }
        #expect(menu != EngineError.capabilityUnavailable("popups.menu-gate is unavailable"), "the gap is part of the error")
        #expect(menu.description == "capability unavailable: popups.menu-gate is unavailable", "the text is unchanged")
        #expect(script.description.hasPrefix("capability unavailable: press"))
        #expect(SecretActionFailure.category(of: menu) == .unavailable && SecretActionFailure.category(of: script) == .unavailable)
    }
}
