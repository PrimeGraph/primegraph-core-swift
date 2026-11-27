import Foundation
import XCTest

#if canImport(Glibc)
import Glibc
#endif

@testable import PrimeGraphCore

private struct SkuPayload: Codable, Sendable, Equatable {
    let sku: String
}

private struct ForeignFailure: Error {
    let reason: String
}

private struct ListenerFailure: Error, CustomStringConvertible {
    var description: String { "listener broke" }
}

/// A lock-guarded log the `@Sendable` listeners append to.
private final class Recorder<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []

    func append(_ value: Value) {
        lock.lock()
        defer { lock.unlock() }
        stored.append(value)
    }

    var values: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// Runs `body` with the process's standard error redirected into a pipe, and
/// returns the lines it wrote there.
private func capturedStderr(_ body: () -> Void) -> [String] {
    let pipe = Pipe()
    let saved = dup(STDERR_FILENO)
    dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)
    body()
    dup2(saved, STDERR_FILENO)
    close(saved)
    pipe.fileHandleForWriting.closeFile()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let text = String(data: data, encoding: .utf8) ?? ""
    return text.split(separator: "\n").map(String.init)
}

/// The subscriptions one test makes, cancelled together with the last record
/// when the test ends, so the shared channel starts every test empty.
private final class Subscriptions {
    private var handles: [@Sendable () -> Void] = []

    @discardableResult
    func add(_ listener: @escaping UnhandledErrorListener) -> @Sendable () -> Void {
        let handle = UnhandledErrors.subscribe(listener)
        handles.append(handle)
        return handle
    }

    func cancelAll() {
        handles.forEach { $0() }
        handles.removeAll()
        try? UnhandledErrors.configure(keep: .last(1), print: true)
        UnhandledErrors.clear()
    }
}

final class UnhandledErrorsTests: XCTestCase {
    func testHoldsNothingUntilSomethingIsReported() {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        XCTAssertNil(UnhandledErrors.last())
    }

    func testRecordsADslErrorWithCodePayloadPlaceStepAndTime() throws {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        let before = Date()
        _ = capturedStderr {
            UnhandledErrors.report(
                DslError(code: "not-found", payload: SkuPayload(sku: "A-1")),
                place: "Checkout",
                step: "fetchCart"
            )
        }
        let after = Date()

        let record = try XCTUnwrap(UnhandledErrors.last())
        XCTAssertEqual(record.error.code, "not-found")
        XCTAssertEqual(record.error.payload, AnyCodable(.object(["sku": AnyCodable(.string("A-1"))])))
        XCTAssertEqual(record.place, "Checkout")
        XCTAssertEqual(record.step, "fetchCart")
        XCTAssertTrue(record.time >= before && record.time <= after)
    }

    func testRecordsAForeignErrorAsTheStandardErrorObject() {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        _ = capturedStderr {
            UnhandledErrors.report(ForeignFailure(reason: "socket closed"), place: "Cart", step: "load")
        }

        XCTAssertEqual(UnhandledErrors.last()?.error.code, "INTERNAL_ERROR")
        XCTAssertEqual(
            UnhandledErrors.last()?.error.payload,
            AnyCodable(.object([
                "code": AnyCodable(.string("INTERNAL_ERROR")),
                "message": AnyCodable(.string("Internal server error")),
            ]))
        )
    }

    func testPrintsOneLineOfTheFixedShapeToTheStandardErrorOutput() {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        let lines = capturedStderr {
            UnhandledErrors.report(
                DslError(code: "not-found", payload: SkuPayload(sku: "A-1")),
                place: "Checkout",
                step: "fetchCart"
            )
        }

        XCTAssertEqual(lines, [#"[primegraph] unhandled not-found at Checkout (fetchCart): {"sku":"A-1"}"#])
    }

    func testKeepsOnlyTheLastReport() {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        _ = capturedStderr {
            UnhandledErrors.report(DslError(code: "aborted", payload: "first"), place: "A", step: "one")
            UnhandledErrors.report(DslError(code: "cancelled", payload: "second"), place: "B", step: "two")
        }

        XCTAssertEqual(UnhandledErrors.last()?.error.code, "cancelled")
        XCTAssertEqual(UnhandledErrors.last()?.place, "B")
    }

    func testDropsTheLastReportOnClear() {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        _ = capturedStderr {
            UnhandledErrors.report(DslError(code: "aborted", payload: "x"), place: "A", step: "one")
        }

        UnhandledErrors.clear()

        XCTAssertNil(UnhandledErrors.last())
    }

    func testNotifiesAListenerSynchronouslyAfterTheReportIsRecorded() {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        let seen = Recorder<(String, String?)>()
        subscriptions.add { record in
            seen.append((record.error.code, UnhandledErrors.last()?.step))
        }

        _ = capturedStderr {
            UnhandledErrors.report(DslError(code: "aborted", payload: "x"), place: "A", step: "one")
        }

        XCTAssertEqual(seen.values.count, 1)
        XCTAssertEqual(seen.values.first?.0, "aborted")
        XCTAssertEqual(seen.values.first?.1, "one")
    }

    func testStopsNotifyingAfterUnsubscribeAndASecondUnsubscribeIsHarmless() {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        let calls = Recorder<Int>()
        let unsubscribe = subscriptions.add { _ in calls.append(1) }

        _ = capturedStderr {
            UnhandledErrors.report(DslError(code: "aborted", payload: "x"), place: "A", step: "one")
            unsubscribe()
            unsubscribe()
            UnhandledErrors.report(DslError(code: "aborted", payload: "y"), place: "A", step: "two")
        }

        XCTAssertEqual(calls.values.count, 1)
    }

    func testTreatsEachSubscriptionOfTheSameListenerOnItsOwn() {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        let calls = Recorder<Int>()
        let listener: UnhandledErrorListener = { _ in calls.append(1) }
        let first = subscriptions.add(listener)
        subscriptions.add(listener)

        first()
        _ = capturedStderr {
            UnhandledErrors.report(DslError(code: "aborted", payload: "x"), place: "A", step: "one")
        }

        XCTAssertEqual(calls.values.count, 1)
    }

    func testIsolatesAThrowingListener() {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        let order = Recorder<String>()
        subscriptions.add { _ in order.append("first") }
        subscriptions.add { _ in throw ListenerFailure() }
        subscriptions.add { _ in order.append("third") }

        let lines = capturedStderr {
            UnhandledErrors.report(DslError(code: "aborted", payload: "x"), place: "A", step: "one")
        }

        XCTAssertEqual(order.values, ["first", "third"])
        XCTAssertEqual(lines, [
            #"[primegraph] unhandled aborted at A (one): "x""#,
            "[primegraph] unhandled error listener failed: listener broke",
        ])
        XCTAssertEqual(UnhandledErrors.last()?.error.code, "aborted")
    }

    func testLetsAListenerUnsubscribeItselfWhileItIsBeingNotified() {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        let order = Recorder<String>()
        let handle = Recorder<@Sendable () -> Void>()
        handle.append(subscriptions.add { _ in
            order.append("self")
            handle.values.first?()
        })
        subscriptions.add { _ in order.append("other") }

        _ = capturedStderr {
            UnhandledErrors.report(DslError(code: "aborted", payload: "x"), place: "A", step: "one")
            UnhandledErrors.report(DslError(code: "aborted", payload: "y"), place: "A", step: "two")
        }

        XCTAssertEqual(order.values, ["self", "other", "other"])
    }

    func testCallsListenersOutsideTheLock() {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let otherDone = DispatchSemaphore(value: 0)
        let blockedDone = DispatchSemaphore(value: 0)
        subscriptions.add { record in
            if record.place == "blocking" {
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
            }
        }

        _ = capturedStderr {
            DispatchQueue.global().async {
                UnhandledErrors.report(
                    DslError(code: "aborted", payload: "x"),
                    place: "blocking",
                    step: "one"
                )
                blockedDone.signal()
            }
            XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)

            DispatchQueue.global().async {
                _ = UnhandledErrors.last()
                let handle = UnhandledErrors.subscribe { _ in }
                handle()
                UnhandledErrors.report(
                    DslError(code: "cancelled", payload: "y"),
                    place: "free",
                    step: "two"
                )
                otherDone.signal()
            }
            let otherFinished = otherDone.wait(timeout: .now() + 5)
            release.signal()
            _ = blockedDone.wait(timeout: .now() + 5)

            XCTAssertEqual(otherFinished, .success)
        }
    }

    func testNotifiesEveryListenerOncePerReportUnderConcurrentReports() {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        let calls = Recorder<Int>()
        subscriptions.add { _ in calls.append(1) }
        let threads = 8
        let perThread = 25

        _ = capturedStderr {
            DispatchQueue.concurrentPerform(iterations: threads) { index in
                for _ in 0..<perThread {
                    UnhandledErrors.report(
                        DslError(code: "aborted", payload: "\(index)"),
                        place: "P\(index)",
                        step: "s"
                    )
                }
            }
        }

        XCTAssertEqual(calls.values.count, threads * perThread)
        XCTAssertNotNil(UnhandledErrors.last())
    }

    func testTheRecordIsSendable() {
        requireSendable(UnhandledError.self)
    }

    private func reportSteps(_ steps: String...) {
        for step in steps {
            UnhandledErrors.report(DslError(code: "aborted", payload: step), place: "A", step: step)
        }
    }

    private func keptSteps() -> [String] {
        return UnhandledErrors.records().map { $0.step }
    }

    func testKeepsOneRecordAndPrintsByDefault() {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        let lines = capturedStderr { reportSteps("one", "two") }

        XCTAssertEqual(keptSteps(), ["two"])
        XCTAssertEqual(lines.count, 2)
    }

    func testKeepsTheLastNRecordsOldestFirstUnderALimit() throws {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        try UnhandledErrors.configure(keep: .last(2))

        _ = capturedStderr { reportSteps("one", "two", "three") }

        XCTAssertEqual(keptSteps(), ["two", "three"])
        XCTAssertEqual(UnhandledErrors.last()?.step, "three")
    }

    func testKeepsEveryRecordUnderAllAndClearDropsThemAll() throws {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        try UnhandledErrors.configure(keep: .all)

        _ = capturedStderr { reportSteps("s0", "s1", "s2", "s3", "s4") }

        XCTAssertEqual(UnhandledErrors.records().count, 5)
        UnhandledErrors.clear()
        XCTAssertTrue(UnhandledErrors.records().isEmpty)
        XCTAssertNil(UnhandledErrors.last())
    }

    func testTrimsTheOldestRecordsAtOnceWhenTheLimitIsLowered() throws {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        try UnhandledErrors.configure(keep: .all)
        _ = capturedStderr { reportSteps("one", "two", "three") }

        try UnhandledErrors.configure(keep: .last(1))

        XCTAssertEqual(keptSteps(), ["three"])
    }

    func testWithPrintOffWritesNothingButStillRecordsAndNotifies() throws {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        try UnhandledErrors.configure(print: false)
        let seen = Recorder<String>()
        subscriptions.add { record in seen.append(record.step) }

        let lines = capturedStderr { reportSteps("one") }

        XCTAssertEqual(lines, [])
        XCTAssertEqual(UnhandledErrors.last()?.step, "one")
        XCTAssertEqual(seen.values, ["one"])
    }

    func testWithPrintOffStillPrintsAFailingListener() throws {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        try UnhandledErrors.configure(print: false)
        subscriptions.add { _ in throw ListenerFailure() }

        let lines = capturedStderr { reportSteps("one") }

        XCTAssertEqual(lines, ["[primegraph] unhandled error listener failed: listener broke"])
    }

    func testChangesOneSettingWithoutTouchingTheOther() throws {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        try UnhandledErrors.configure(keep: .last(3))
        try UnhandledErrors.configure(print: false)
        try UnhandledErrors.configure(keep: .last(2))

        let lines = capturedStderr { reportSteps("one", "two", "three") }

        XCTAssertEqual(lines, [])
        XCTAssertEqual(keptSteps(), ["two", "three"])
    }

    func testRejectsALimitThatIsNotPositiveAndAppliesNothing() {
        let subscriptions = Subscriptions()
        defer { subscriptions.cancelAll() }
        for count in [0, -1] {
            XCTAssertThrowsError(try UnhandledErrors.configure(keep: .last(count), print: false)) { error in
                XCTAssertEqual(error as? UnhandledErrorKeepError, UnhandledErrorKeepError(count: count))
            }
        }

        let lines = capturedStderr { reportSteps("one", "two") }

        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(keptSteps(), ["two"])
    }
}
