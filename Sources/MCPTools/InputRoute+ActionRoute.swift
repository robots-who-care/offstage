import OffstageEngine

extension InputRoute {
    /// The reply's route for an engine outcome's (ofs-vhe.9): the action tools (ofs-vhe.18-20) set it, with the routes
    /// that failed first, through `ToolReply.withInput(from:)`, so the reply's `input:` line says when the page saw
    /// untrusted script events and why.
    public init(_ route: ActionRoute) {
        switch route {
        case .spi: self = .spi
        case .nsevent: self = .nsevent
        case .script: self = .js
        case .scriptEditing: self = .jsEdit
        }
    }

    /// The route an outcome names, or nil when the engine did not say.
    public init?(of outcome: ActionOutcome) {
        guard let route = outcome.route else { return nil }
        self.init(route)
    }
}
