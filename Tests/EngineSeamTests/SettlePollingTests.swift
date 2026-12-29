import Foundation
import OffstageEngine
import Testing

/// The polling decision (ofs-5uz.29, `SettlePolling.pagePolls`) on outcomes made by hand: a capped wait whose only unmet
/// signal is the network one, with many short requests finishing during it, shows a page that polls; one or two long
/// requests, too few requests, another unmet signal, a wait that settled or ended early, and a wait without the request
/// count do not. Exact at the thresholds.
@Suite("Settle polling decision")
struct SettlePollingTests {
    private static let request = SettleRequest.decided

    /// A wait that reached the cap with navigation and DOM quiet met and the network unmet, unless told otherwise.
    private func capped(met: Set<SettleSignal> = [.navigation, .dom], finished: Int = 50, longest: Duration = .milliseconds(30),
                        inFlight: Int = 0, open: [SettleOpenRequest] = [], request: SettleRequest = Self.request,
                        skipped: [SettleSignal: String] = [:], polling: SettlePolling? = nil, churn: Bool = true) -> SettleOutcome {
        SettleOutcome(reason: .cap, request: request, met: met, skipped: skipped, elapsed: .milliseconds(10_120), inFlight: inFlight,
                      openRequests: open, polling: polling,
                      requestChurn: churn ? RequestChurn(finished: finished, longest: longest) : nil)
    }

    @Test("the thresholds are the coordinator's defaults: at least 3 finished requests, none lasting 2 s")
    func thresholds() {
        #expect(SettlePolling.minimumFinishedRequests == 3)
        #expect(SettlePolling.longestPoll == .seconds(2))
    }

    @Test("churn: requests kept starting and finishing, none long, the network the only unmet signal: the page polls")
    func churn() {
        #expect(SettlePolling.pagePolls(capped()))
        let youngPollOpen = [SettleOpenRequest(kind: "fetch", method: "GET", age: .milliseconds(8))]
        #expect(SettlePolling.pagePolls(capped(longest: .milliseconds(40), inFlight: 1, open: youngPollOpen)),
                "a poll just sent and still open at the cap is still a poll")
        #expect(SettlePolling.pagePolls(capped(finished: 3)), "exactly the minimum")
        #expect(SettlePolling.pagePolls(capped(longest: .milliseconds(1_999))), "just under the longest poll")
    }

    @Test("too few requests finished during the wait: not polling")
    func tooFew() {
        #expect(!SettlePolling.pagePolls(capped(finished: 2)))
        #expect(!SettlePolling.pagePolls(capped(finished: 0, longest: .zero)))
    }

    @Test("a long request: one or two open for the whole cap, or one beside the polls, or one that ended late in the wait: not polling")
    func longRequest() {
        let one = [SettleOpenRequest(kind: "xhr", method: "GET", age: .milliseconds(10_120))]
        #expect(!SettlePolling.pagePolls(capped(finished: 0, longest: .milliseconds(10_120), inFlight: 1, open: one)))
        let two = one + [SettleOpenRequest(kind: "fetch", method: "GET", age: .milliseconds(9_800))]
        #expect(!SettlePolling.pagePolls(capped(finished: 0, longest: .milliseconds(10_120), inFlight: 2, open: two)))
        #expect(!SettlePolling.pagePolls(capped(finished: 48, longest: .milliseconds(10_120), inFlight: 1, open: one)),
                "polls beside a slow data request: the data may still be loading")
        #expect(!SettlePolling.pagePolls(capped(finished: 3, longest: .milliseconds(9_800))),
                "two quick requests and a slow one that ended just before the cap")
        #expect(!SettlePolling.pagePolls(capped(longest: .seconds(2))), "exactly the longest poll is a slow request")
    }

    @Test("another signal unmet as well, or instead: DOM, navigation, or both: not polling")
    func otherSignals() {
        #expect(!SettlePolling.pagePolls(capped(met: [.navigation])), "the DOM kept changing too")
        #expect(!SettlePolling.pagePolls(capped(met: [.dom])), "the page was still loading")
        #expect(!SettlePolling.pagePolls(capped(met: [])))
        #expect(!SettlePolling.pagePolls(capped(met: [.navigation, .network])), "only the DOM unmet")
        #expect(!SettlePolling.pagePolls(capped(met: [.network, .dom])), "only navigation unmet")
    }

    @Test("a wait that settled, or ended for a dialog, a closed tab or no signals: not polling")
    func notCapped() {
        let churn = RequestChurn(finished: 50, longest: .milliseconds(30))
        let settled = SettleOutcome(reason: nil, request: Self.request, met: Self.request.signals, requestChurn: churn)
        #expect(!SettlePolling.pagePolls(settled))
        let dialog = PageDialog(id: 1, tab: TabID("tab-1"), kind: .confirm, message: "m", origin: "https://a.test", isMainFrame: true)
        for reason in [SettleOutcome.Reason.heldDialog(dialog), .tabClosed, .noSignals] {
            let ended = SettleOutcome(reason: reason, request: Self.request, met: [.navigation, .dom], requestChurn: churn)
            #expect(!SettlePolling.pagePolls(ended), "\(reason)")
        }
    }

    @Test("a wait without the request count shows nothing: skipped, already set aside, no churn, or not asked for all three signals")
    func withoutTheCount() {
        #expect(!SettlePolling.pagePolls(capped(met: [.navigation], skipped: [.network: "the resource-load observer is unavailable"])))
        #expect(!SettlePolling.pagePolls(capped(churn: false)))
        let setAside = capped(met: [.navigation], polling: .setAside)
        #expect(setAside.unmet == [.dom], "the set-aside network signal is not unmet")
        #expect(!SettlePolling.pagePolls(setAside))
        let noDOM = SettleRequest(signals: [.navigation, .network])
        #expect(!SettlePolling.pagePolls(capped(met: [.navigation], request: noDOM)), "a wait that never asked for DOM quiet")
        #expect(!SettlePolling.pagePolls(capped(met: [.dom], request: SettleRequest(signals: [.network, .dom]))))
    }

    @Test("the request remembers polling by default; the snapshot leaves the memory alone")
    func requestFlag() {
        #expect(SettleRequest.decided.remembersPolling && SettleRequest().remembersPolling)
        #expect(!SettleRequest.snapshot().remembersPolling)
        #expect(SettleRequest(remembersPolling: false) != SettleRequest.decided)
    }

    @Test("a set-aside wait's unmet leaves out the network signal; any other wait's keeps it")
    func unmetSetAside() {
        let settled = SettleOutcome(reason: nil, request: Self.request, met: [.navigation, .dom], polling: .setAside)
        #expect(settled.unmet.isEmpty)
        #expect(capped().unmet == [.network])
        #expect(capped(polling: .found).unmet == [.network])
    }
}
