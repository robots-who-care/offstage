import Foundation

/// The JSON-RPC errors the helper answers with while the app is away.
enum RelayError {
    /// In the implementation-defined server error range. Not -32000, which MCP clients read as
    /// "connection closed" and may answer by restarting the server.
    static let appUnavailableCode = -32050

    /// A response to request `id` saying the call can be retried in a few seconds.
    static func appUnavailable(for id: RequestID, retryAfterSeconds: Int, isStarting: Bool) -> Data {
        let state = isStarting ? "is starting" : "is restarting"
        let message = "Offstage \(state). Nothing was run; retry this call in about \(retryAfterSeconds) seconds."
        return encode(id: id, message: message, retryAfterSeconds: retryAfterSeconds, reason: nil)
    }

    /// A response to tool call `id`, which the app had and had not answered when the connection was lost (ofs-faf.29):
    /// unlike a call that arrives while the app is away, it may have acted (a click may have submitted a form), so a
    /// blind retry could repeat it. Still retryable, once the agent has checked the page.
    static func inFlightLost(for id: RequestID, retryAfterSeconds: Int) -> Data {
        let message = "Offstage stopped while this call was running, so it may have partly run. "
            + mayHaveRunAdvice + " Offstage should be back in about \(retryAfterSeconds) seconds."
        return encode(id: id, message: message, retryAfterSeconds: retryAfterSeconds, reason: "in_flight_lost", mayHaveRun: true)
    }

    /// A response to request `id` saying the user quit Offstage. Retryable: the next tool call
    /// starts the app again. A tool call the app had not answered yet (`wasRunning`) may have partly run.
    static func quitByUser(for id: RequestID, retryAfterSeconds: Int, wasRunning: Bool) -> Data {
        let message = wasRunning
            ? "Offstage was quit by the user while this call was running, so it may have partly run. " + mayHaveRunAdvice
                + " The next tool call starts Offstage again."
            : "Offstage was quit by the user. Nothing was run; the next tool call starts it again."
        return encode(id: id, message: message, retryAfterSeconds: retryAfterSeconds, reason: "quit_by_user", mayHaveRun: wasRunning)
    }

    /// A response to request `id` while the app and this helper refuse each other's code signature
    /// (`AppRefusal`). Not retryable as it stands: retrying works only after the user quits Offstage.
    static func appRefused(for id: RequestID, message: String, refusal: AppRefusal) -> Data {
        encode(id: id, message: message, retryAfterSeconds: nil, reason: "app_refused", retryable: false,
               extra: ["refusal": refusal.name])
    }

    private static let mayHaveRunAdvice =
        "Read the page to see what happened before repeating anything that changes it, such as a click, a fill or a form submission."

    private static func encode(id: RequestID, message: String, retryAfterSeconds: Int?, reason: String?, mayHaveRun: Bool = false,
                               retryable: Bool = true, extra: [String: String] = [:]) -> Data {
        var details: [String: Any] = ["retryable": retryable]
        if let retryAfterSeconds { details["retryAfterSeconds"] = retryAfterSeconds }
        if let reason { details["reason"] = reason }
        if mayHaveRun { details["mayHaveRun"] = true }
        for (key, value) in extra { details[key] = value }
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id.jsonValue,
            "error": ["code": appUnavailableCode, "message": message, "data": details] as [String: Any],
        ]
        // The input is plain JSON types, so encoding cannot fail.
        return (try? JSONSerialization.data(withJSONObject: response, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }
}
