//
// PrimeGraphCore
//
// The one point every generated package hands an error nobody received.
//
// It lives in the core because the core is the one module a build links once:
// a channel declared per package would split a graph's unhandled errors across
// as many channels as it has packages. It only keeps records, prints them and
// notifies the listeners (by default it keeps one and prints); what happens next
// is the graph's business.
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
}

/// A listener may throw: the failure is printed and the other listeners still run.
public typealias UnhandledErrorListener = @Sendable (UnhandledError) throws -> Void

/// How many records the channel keeps: every one, or the last `count`, which
/// must be positive.
public enum UnhandledErrorKeep: Sendable, Equatable {
    case all
    case last(Int)
}

/// Thrown by `UnhandledErrors.configure` for a `.last(count)` that is not positive.
public struct UnhandledErrorKeepError: Error, Equatable, CustomStringConvertible {
    public let count: Int
    public var description: String {
        return "keep must be a positive whole number, got \(count)"
    }
}

public enum UnhandledErrors {
    private static let state = UnhandledErrorState()
    private static let prefix = "[primegraph]"

    public static func report(_ error: Error, place: String, step: String) {
        let record = UnhandledError(error: arrivedView(error), place: place, step: step, time: Date())
        let (snapshot, printing) = state.record(record)
        if printing {
            let payload = payloadJson(record.error.payload)
            printLine("\(prefix) unhandled \(record.error.code) at \(place) (\(step)): \(payload)")
        }
        notify(snapshot, record)
    }

    public static func last() -> UnhandledError? {
        return state.last()
    }

    /// The kept records, oldest first.
    public static func records() -> [UnhandledError] {
        return state.records()
    }

    /// Changes the settings passed; a setting left nil stays as it is. A limit
    /// that is not positive throws and applies nothing.
    public static func configure(keep: UnhandledErrorKeep? = nil, print: Bool? = nil) throws {
        if case let .some(.last(count)) = keep, count <= 0 {
            throw UnhandledErrorKeepError(count: count)
        }
        state.configure(keep: keep, print: print)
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
    // Oldest first.
    private var kept: [UnhandledError] = []
    private var keep: UnhandledErrorKeep = .last(1)
    private var printing = true
    private var nextToken: UInt64 = 0
    // Keyed by a fresh token per subscription, so the same listener subscribed
    // twice is two subscriptions and each handle removes only its own.
    private var listeners: [(token: UInt64, listener: UnhandledErrorListener)] = []

    func record(_ record: UnhandledError) -> ([UnhandledErrorListener], Bool) {
        lock.lock()
        defer { lock.unlock() }
        kept.append(record)
        trim()
        return (listeners.map { $0.listener }, printing)
    }

    func last() -> UnhandledError? {
        lock.lock()
        defer { lock.unlock() }
        return kept.last
    }

    func records() -> [UnhandledError] {
        lock.lock()
        defer { lock.unlock() }
        return kept
    }

    func configure(keep: UnhandledErrorKeep?, print: Bool?) {
        lock.lock()
        defer { lock.unlock() }
        if let keep {
            self.keep = keep
            trim()
        }
        if let print {
            printing = print
        }
    }

    // Called with the lock held.
    private func trim() {
        if case let .last(count) = keep, kept.count > count {
            kept.removeFirst(kept.count - count)
        }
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
        kept.removeAll()
    }
}
