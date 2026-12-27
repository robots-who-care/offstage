import Dispatch
import Foundation
import Synchronization

/// The end of a call that may never answer.
enum Timed<Value: Sendable>: Sendable {
    case value(Value)
    case failure(any Error)
    case timedOut
}

/// Starts a completion-handler call and waits for its answer for at most `seconds`. The call is left
/// running when the time is up (ScreenCaptureKit calls cannot be cancelled), and a late answer is
/// dropped. `start` runs at once, in the caller's isolation, and must call its argument at most once.
nonisolated(nonsending) func awaitCompletion<Value: Sendable>(
    timeout seconds: Double,
    _ start: (@escaping @Sendable (Result<Value, any Error>) -> Void) -> Void
) async -> Timed<Value> {
    await withCheckedContinuation { (continuation: CheckedContinuation<Timed<Value>, Never>) in
        let once = ResumeOnce(continuation)
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { once.resume(.timedOut) }
        start { result in
            switch result {
            case .success(let value): once.resume(.value(value))
            case .failure(let error): once.resume(.failure(error))
            }
        }
    }
}

/// Resumes a continuation the first time only.
private final class ResumeOnce<Value: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<Timed<Value>, Never>?>

    init(_ continuation: CheckedContinuation<Timed<Value>, Never>) {
        self.continuation = Mutex(continuation)
    }

    func resume(_ value: Timed<Value>) {
        let pending = continuation.withLock { stored -> CheckedContinuation<Timed<Value>, Never>? in
            defer { stored = nil }
            return stored
        }
        pending?.resume(returning: value)
    }
}
