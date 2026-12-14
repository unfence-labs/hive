import Foundation

/// Holds an async request open until the test resolves it, so mid-flight
/// state can be asserted deterministically.
@MainActor
final class RequestGate {
    private var continuation: CheckedContinuation<Void, any Error>?
    private var pendingResult: Result<Void, any Error>?
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var hasEntered = false

    func wait() async throws {
        hasEntered = true
        enteredContinuation?.resume()
        enteredContinuation = nil
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            if let result = pendingResult {
                pendingResult = nil
                cont.resume(with: result)
            } else {
                continuation = cont
            }
        }
    }

    /// Suspends until `wait()` has been entered, so tests assert in-flight
    /// state against a guaranteed interleaving instead of arbitrary yields.
    func entered() async {
        if hasEntered { return }
        await withCheckedContinuation { enteredContinuation = $0 }
    }

    func resume(_ result: Result<Void, any Error> = .success(())) {
        if let cont = continuation {
            continuation = nil
            cont.resume(with: result)
        } else {
            pendingResult = result
        }
    }
}
