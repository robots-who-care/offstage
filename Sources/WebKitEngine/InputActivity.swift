import OffstageEngine
import SPIGuard

/// The agent's input actions running now, named for the suppressed-beep log (ofs-sv7): `BeepLog` asks for them when it
/// logs a beep, so a line says which action the beep came during. Names only (the action's kind, whether it carries a
/// secret, whether it is a one-time code); never a target, a text or a key.
@MainActor
enum InputActivity {
    private static var running: [(id: Int, name: String)] = []
    private static var next = 0

    /// What the log says: the running actions, oldest first, or nil when none runs.
    static var summary: String? {
        running.isEmpty ? nil : running.map(\.name).joined(separator: ", ")
    }

    static func name(of action: PageAction, secret: Bool, oneTimeCode: Bool) -> String {
        let kind: String = switch action {
        case .click: "click"
        case .hover: "hover"
        case .fill: "fill"
        case .press: "press"
        case .select: "select"
        case .scroll: "scroll"
        }
        if oneTimeCode && secret { return "\(kind) (one-time code)" }
        return secret ? "\(kind) (secret)" : kind
    }

    /// Marks an action as running until the returned end is called.
    static func begin(_ name: String) -> () -> Void {
        next += 1
        let id = next
        running.append((id, name))
        return { running.removeAll { $0.id == id } }
    }

    /// Makes the beep log read this type. Idempotent.
    static func install() {
        BeepLog.activity = { summary }
    }
}
