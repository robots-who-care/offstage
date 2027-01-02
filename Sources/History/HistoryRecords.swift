import Foundation
import OffstageEngine

/// One row the history store writes. Each case carries only what its table holds: none has a place for a form field's
/// value, typed text, a password, a one-time code, a cookie, a header or a body. The store redacts every URL and every
/// piece of free text before it binds it (`HistoryRedaction`).
///
/// A session is named by its Claude session id (a helper with none by its connection key, `connection-<n>`). The store
/// keeps one row per session from its first record to `sessionEnded`; a record for a session with no open row opens one.
/// A Claude session id names the same session after a relaunch and takes its open row again. A connection key counts from
/// 1 again each launch, so the store ends a connection key's rows that a launch left open at the next open (reason
/// `relaunch`), and the next launch's `connection-1` gets a row of its own.
public enum HistoryRecord: Sendable, Equatable {
    case sessionStarted(HistorySessionStart)
    case sessionEnded(HistorySessionEnd)
    case visit(HistoryVisit)
    case toolCall(HistoryToolCall)
    case credentialEvent(HistoryCredentialEvent)
    case handoff(HistoryHandoffEvent)
    case resourceSample(HistoryResourceSample)
}

/// A session began (the `sessions` table). A second start for a session with an open row updates its name and profile.
public struct HistorySessionStart: Sendable, Equatable {
    public var session: String
    /// The session's name as the menu shows it; nil when it has none yet.
    public var name: String?
    /// The profile the session's pages use.
    public var profile: String?
    public var at: Date

    public init(session: String, name: String? = nil, profile: String? = nil, at: Date = Date()) {
        self.session = session
        self.name = name
        self.profile = profile
        self.at = at
    }
}

/// A session ended for good (`sessions.ended_at`, `end_reason`).
public struct HistorySessionEnd: Sendable, Equatable {
    public var session: String
    /// One lowercase word: `cleared`, `expired`, `ended_by_person`, `closed` and the like.
    public var reason: String
    public var at: Date

    public init(session: String, reason: String, at: Date = Date()) {
        self.session = session
        self.reason = reason
        self.at = at
    }
}

/// A main-frame navigation in one tab (the `visits` table, ofs-5mq.7).
public struct HistoryVisit: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// A navigation finished on `url`.
        case visit
        /// The engine reported a redirect from `from` to `url`.
        case redirect(from: URL)
        /// A navigation to `url` failed; the engine's message, which is Offstage's or WebKit's words.
        case failure(String)
    }

    public var session: String
    public var tab: TabID
    public var url: URL
    public var title: String?
    public var kind: Kind
    public var at: Date

    public init(session: String, tab: TabID, url: URL, title: String?, kind: Kind, at: Date = Date()) {
        self.session = session
        self.tab = tab
        self.url = url
        self.title = title
        self.kind = kind
        self.at = at
    }

    /// The visit a `HistoryRecorder` entry describes; nil for an entry with no URL.
    public init?(_ entry: HistoryEntry, session: String, at: Date = Date()) {
        guard let url = entry.url else { return nil }
        let kind: Kind = switch entry.kind {
        case .visit: .visit
        case .redirect(let from): .redirect(from: from)
        case .failure(let message): .failure(message)
        }
        self.init(session: session, tab: entry.tab, url: url, title: entry.title, kind: kind, at: at)
    }
}

/// One tool call, or the start or end of a long one (the `tool_calls` table, ofs-5mq.8).
public struct HistoryToolCall: Sendable, Equatable {
    public enum Outcome: String, Sendable, Equatable, CaseIterable {
        case ok
        case error
        /// Offstage refused the call: paused, read-only, the person holds the page, a lock.
        case refused
        case canceled
        case timedOut = "timed_out"
        /// The start row of a long call (`Phase.start`); its end row has the real outcome.
        case started
    }

    public enum Phase: String, Sendable, Equatable, CaseIterable {
        /// The whole call in one row.
        case call
        /// A long call began (`request_human`); an `end` row with the same session, tool and start time follows.
        case start
        case end
    }

    public var session: String
    public var tab: TabID?
    /// The tool's name from the tool list.
    public var tool: String
    /// The tool's mode where it has one (the read tool's `text`, `snapshot`, `markdown`), one lowercase word.
    public var mode: String?
    /// `<verb> <target> on <page>`, in Offstage's words, never a field's value.
    public var description: String
    public var outcome: Outcome
    public var phase: Phase
    public var startedAt: Date
    public var duration: Duration

    public init(session: String, tab: TabID? = nil, tool: String, mode: String? = nil, description: String,
                outcome: Outcome, phase: Phase = .call, startedAt: Date, duration: Duration) {
        self.session = session
        self.tab = tab
        self.tool = tool
        self.mode = mode
        self.description = description
        self.outcome = outcome
        self.phase = phase
        self.startedAt = startedAt
        self.duration = duration
    }
}

/// A credential fill's audit row (the `credential_events` table, ofs-5mq.10): time, session, origin, item id, outcome.
/// Never the value, the username or the fill's parameters.
public struct HistoryCredentialEvent: Sendable, Equatable {
    public enum Outcome: String, Sendable, Equatable, CaseIterable {
        case filled
        /// Not filled: the origin did not match, the person said no, the provider is locked.
        case refused
        case failed
        case canceled
    }

    public var session: String
    /// The tool that filled (`sign_in`, `fill_totp`).
    public var tool: String
    /// The frame the fill went to; only its origin is stored.
    public var frame: URL
    /// The provider's id of the item, opaque.
    public var itemID: String?
    public var outcome: Outcome
    public var at: Date

    public init(session: String, tool: String, frame: URL, itemID: String?, outcome: Outcome, at: Date = Date()) {
        self.session = session
        self.tool = tool
        self.frame = frame
        self.itemID = itemID
        self.outcome = outcome
        self.at = at
    }
}

/// One event of a handoff to the person (the `handoffs` table): the same events as the handoffs' own history, with no
/// reason, page, site or value.
public struct HistoryHandoffEvent: Sendable, Equatable {
    public enum Event: String, Sendable, Equatable, CaseIterable {
        case requested
        case takenOver = "taken_over"
        case handedBack = "handed_back"
        case couldntDoIt = "couldnt_do_it"
        case timedOut = "timed_out"
        case canceled
        case pageReturned = "page_returned"
    }

    public var session: String
    /// The handoff's number; nil for a page returned with no handoff waiting.
    public var handoff: Int?
    public var event: Event
    /// For a handoff's end, how long it waited; for a page returned, how long the person held it.
    public var duration: Duration?
    /// For a page returned, the agent's actions refused while the person held it.
    public var refusedActions: Int?
    public var at: Date

    public init(session: String, handoff: Int?, event: Event, duration: Duration? = nil, refusedActions: Int? = nil,
                at: Date = Date()) {
        self.session = session
        self.handoff = handoff
        self.event = event
        self.duration = duration
        self.refusedActions = refusedActions
        self.at = at
    }
}

/// A resource sample (the `resource_samples` table): the app's, or one session's when `session` is set.
public struct HistoryResourceSample: Sendable, Equatable {
    public var session: String?
    public var footprintBytes: Int64?
    public var cpuPercent: Double?
    public var processCount: Int?
    public var loadedTabs: Int?
    public var at: Date

    public init(session: String? = nil, footprintBytes: Int64? = nil, cpuPercent: Double? = nil, processCount: Int? = nil,
                loadedTabs: Int? = nil, at: Date = Date()) {
        self.session = session
        self.footprintBytes = footprintBytes
        self.cpuPercent = cpuPercent
        self.processCount = processCount
        self.loadedTabs = loadedTabs
        self.at = at
    }
}
