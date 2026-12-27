import Foundation

/// A small lock-protected value, for state read from synchronous code.
final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    /// Replace the value with one built from the current value, atomically.
    @discardableResult
    func update(_ body: (Value) -> Value) -> Value {
        lock.withLock {
            stored = body(stored)
            return stored
        }
    }
}

/// Opens the HTTPS connection to a cloud provider while the user is still
/// speaking, so the upload at Fn-up doesn't pay for DNS, TCP and TLS after an
/// idle spell. The request carries no key, no audio and no text; its response is
/// ignored, and a failure changes nothing (the real request reports its own).
final class ConnectionWarmer: Sendable {
    /// Presses closer together than this reuse the connection already open.
    static let interval: TimeInterval = 20

    private let url: URL
    private let session: URLSession
    private let lastWarmed = LockedBox<Date?>(nil)

    init(url: URL, session: URLSession) {
        self.url = url
        self.session = session
    }

    func warm(now: Date = .init()) async {
        var due = false
        lastWarmed.update { last in
            if let last, now.timeIntervalSince(last) < Self.interval { return last }
            due = true
            return now
        }
        guard due else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 5
        _ = try? await session.data(for: request)
    }
}
