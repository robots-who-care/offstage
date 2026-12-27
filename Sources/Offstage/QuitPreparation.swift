import Foundation

/// Runs what must happen before the app may terminate, side by side, and calls `onReady` once
/// when every step has finished or the deadline has passed, whichever is first.
///
/// The app's quit has two such steps: telling attached helpers goodbye (at most a second) and
/// writing the persistent stores to disk (bounded by `AppController.storeFlushBudget`;
/// ofs-1t4.22). Running them together keeps the quit as short as the slower one. The deadline is
/// a backstop for a step whose completion never comes: the app still quits.
@MainActor
final class QuitPreparation {
    private var pending: Set<String>
    private var onReady: ((_ unfinished: [String]) -> Void)?
    private var deadlineTask: Task<Void, Never>?

    /// - Parameters:
    ///   - steps: A name for each step; `finish(_:)` takes the same names.
    ///   - deadline: How long to wait for all of them before `onReady` runs anyway.
    ///   - onReady: Called exactly once, with the steps that had not finished (empty normally).
    init(steps: [String], deadline: Duration, onReady: @escaping (_ unfinished: [String]) -> Void) {
        pending = Set(steps)
        self.onReady = onReady
        if pending.isEmpty {
            fire()
            return
        }
        deadlineTask = Task { [weak self] in
            try? await Task.sleep(for: deadline)
            guard !Task.isCancelled else { return }
            self?.fire()
        }
    }

    /// Marks a step done. The last one runs `onReady`; a name that is unknown or already finished
    /// changes nothing.
    func finish(_ step: String) {
        guard pending.remove(step) != nil, pending.isEmpty else { return }
        fire()
    }

    var isReady: Bool { onReady == nil }

    private func fire() {
        guard let onReady else { return }
        self.onReady = nil
        deadlineTask?.cancel()
        deadlineTask = nil
        onReady(pending.sorted())
    }
}
