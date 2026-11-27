//
// PrimeGraphCore
//
// The one point every generated package hands an error nobody received.
//
// It lives in the core because the core is the one module a build links once:
// a channel declared per package would split a graph's unhandled errors across
// as many channels as it has packages. It only keeps the last record, prints it
// and notifies the listeners; what happens next is the graph's business.
// Nothing is installed when the module loads — the channel receives only what
// PrimeGraph code reports to it.
//

import Foundation

extension DslErrorView: Sendable where Payload: Sendable {}

/// What the channel keeps of an error nobody received: the `{ code, payload }`
/// view with the payload as JSON (the one form every report can carry, whatever
/// type the raise wrote), the graph element it escaped from, the step that was
/// running, and when.
public struct UnhandledError: Sendable {
    public let error: DslErrorView<AnyCodable>
    public let place: String
    public let step: String
    public let time: Date
    public init(error: DslErrorView<AnyCodable>, place: String, step: String, time: Date) {
        self.error = error
        self.place = place
        self.step = step
        self.time = time
    }
}

/// A listener may throw: the failure is printed and the other listeners still run.
public typealias UnhandledErrorListener = @Sendable (UnhandledError) throws -> Void

public enum UnhandledErrors {
    private static let state = UnhandledErrorState()
    private static let prefix = "[primegraph]"

    public static func report(_ error: Error, place: String, step: String) {
        let record = UnhandledError(error: arrivedView(error), place: place, step: step, time: Date())
        let snapshot = state.record(record)
        let payload = payloadJson(record.error.payload)
        printLine("\(prefix) unhandled \(record.error.code) at \(place) (\(step)): \(payload)")
        notify(snapshot, record)
    }

    public static func last() -> UnhandledError? {
        return state.last()
    }

    /// Returns the handle that removes this one subscription; calling it again does nothing.
    @discardableResult
    public static func subscribe(_ listener: @escaping UnhandledErrorListener) -> @Sendable () -> Void {
        let token = state.add(listener)
        return { state.remove(token) }
    }

    public static func clear() {
        state.clear()
    }

    // Runs outside the lock, so a listener may report, subscribe or block
    // without holding up another thread. A listener failure is printed rather
    // than reported, so a listener that keeps failing cannot feed the channel
    // its own failures.
    private static func notify(_ snapshot: [UnhandledErrorListener], _ record: UnhandledError) {
        for listener in snapshot {
            do {
                try listener(record)
            } catch {
                printLine("\(prefix) unhandled error listener failed: \(error)")
            }
        }
    }

    // The same JSON the error would contribute to a catch: a DSL raise its own
    // payload's wire form, anything else the standard error object of its code.
    private static func arrivedView(_ error: Error) -> DslErrorView<AnyCodable> {
        let code = dslArrivedCode(error)
        if let x1 = error as? AnyDslError {
            return DslErrorView(code: code, payload: AnyCodable(x1.payloadJson))
        }
        let standard: [String: Any] = ["code": code, "message": defaultErrorMessage(code)]
        return DslErrorView(code: code, payload: AnyCodable(standard))
    }

    private static func payloadJson(_ payload: AnyCodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let x1 = try? encoder.encode(payload), let x2 = String(data: x1, encoding: .utf8) else {
            return "null"
        }
        return x2
    }

    private static func printLine(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}

private final class UnhandledErrorState: @unchecked Sendable {
    private let lock = NSLock()
    private var lastRecord: UnhandledError?
    private var nextToken: UInt64 = 0
    // Keyed by a fresh token per subscription, so the same listener subscribed
    // twice is two subscriptions and each handle removes only its own.
    private var listeners: [(token: UInt64, listener: UnhandledErrorListener)] = []

    func record(_ record: UnhandledError) -> [UnhandledErrorListener] {
        lock.lock()
        defer { lock.unlock() }
        lastRecord = record
        return listeners.map { $0.listener }
    }

    func last() -> UnhandledError? {
        lock.lock()
        defer { lock.unlock() }
        return lastRecord
    }

    func add(_ listener: @escaping UnhandledErrorListener) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let token = nextToken
        nextToken += 1
        listeners.append((token: token, listener: listener))
        return token
    }

    func remove(_ token: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        listeners.removeAll { $0.token == token }
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        lastRecord = nil
    }
}
