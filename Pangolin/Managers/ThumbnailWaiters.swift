//
//  ThumbnailWaiters.swift
//  Pangolin
//
//  Bookkeeping for a thumbnail operation that several callers can await.
//
//  These types carry locks rather than actor isolation on purpose: completion
//  arrives from the operation's task, while cancellation arrives from
//  `withTaskCancellationHandler` on whatever executor cancelled the waiter.
//  Both must resolve the same continuation exactly once, so a lock is the
//  honest primitive here.
//

import Foundation

final class ThumbnailWaiterGroup: @unchecked Sendable {
    typealias Lease = UUID

    private enum LeaseState {
        case active
        case canceled
    }

    private let lock = NSLock()
    private let operationCancellation: @Sendable () -> Void
    private var leases: [Lease: LeaseState] = [:]
    private var activeCount = 0
    private var completionResult: Result<Void, Error>?
    private var completionHandlers: [UUID: @Sendable (Result<Void, Error>) -> Void] = [:]

    init(cancelOperation: @escaping @Sendable () -> Void) {
        operationCancellation = cancelOperation
    }

    func acquire() -> Lease {
        lock.lock()
        defer { lock.unlock() }
        let lease = UUID()
        leases[lease] = .active
        activeCount += 1
        return lease
    }

    @discardableResult
    func cancel(
        _ lease: Lease,
        removingCompletionHandler completionToken: UUID
    ) -> Bool {
        var shouldCancelOperation = false
        lock.lock()
        if leases[lease] == .active {
            if activeCount == 1 {
                leases[lease] = .canceled
                activeCount = 0
                shouldCancelOperation = true
            } else {
                leases.removeValue(forKey: lease)
                activeCount -= 1
                completionHandlers.removeValue(forKey: completionToken)
            }
        }
        lock.unlock()
        return shouldCancelOperation
    }

    func cancelOperation() {
        operationCancellation()
    }

    func release(_ lease: Lease) {
        lock.lock()
        defer { lock.unlock() }
        if leases.removeValue(forKey: lease) == .active {
            activeCount -= 1
        }
    }

    func observeCompletion(
        token: UUID,
        _ handler: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        var completedResult: Result<Void, Error>?
        lock.lock()
        if let completionResult {
            completedResult = completionResult
        } else {
            completionHandlers[token] = handler
        }
        lock.unlock()
        if let completedResult {
            handler(completedResult)
        }
    }

    func complete(with result: Result<Void, Error>) {
        var handlers: [@Sendable (Result<Void, Error>) -> Void] = []
        lock.lock()
        if completionResult == nil {
            completionResult = result
            handlers = Array(completionHandlers.values)
            completionHandlers.removeAll()
        }
        lock.unlock()
        for handler in handlers {
            handler(result)
        }
    }

    #if DEBUG
    var debugCounts: (leases: Int, observers: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (leases.count, completionHandlers.count)
    }
    #endif
}

final class ThumbnailWaiter: @unchecked Sendable {
    private enum State {
        case pending
        case canceled
        case canceling
        case completed(Result<Void, Error>)
    }

    private let lock = NSLock()
    private let waiterGroup: ThumbnailWaiterGroup
    private let lease: ThumbnailWaiterGroup.Lease
    private let completionToken = UUID()
    private var state: State = .pending
    private var continuation: CheckedContinuation<Void, Error>?
    private var hasReleasedLease = false

    init(waiterGroup: ThumbnailWaiterGroup) {
        self.waiterGroup = waiterGroup
        lease = waiterGroup.acquire()
    }

    func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                install(continuation)
            }
        } onCancel: {
            cancel()
        }
    }

    func observeCompletion() {
        waiterGroup.observeCompletion(token: completionToken) { [self] result in
            complete(with: result)
        }
    }

    func cancel() {
        var continuationToResume: CheckedContinuation<Void, Error>?
        var shouldCancelOperation = false
        lock.lock()
        if case .pending = state {
            if waiterGroup.cancel(lease, removingCompletionHandler: completionToken) {
                state = .canceling
                shouldCancelOperation = true
            } else {
                state = .canceled
                hasReleasedLease = true
                continuationToResume = continuation
                continuation = nil
            }
        }
        lock.unlock()
        if shouldCancelOperation {
            waiterGroup.cancelOperation()
        }
        continuationToResume?.resume(throwing: CancellationError())
    }

    func complete(with result: Result<Void, Error>) {
        var continuationToResume: CheckedContinuation<Void, Error>?
        var resumeWithCancellation = false
        var shouldReleaseLease = false
        lock.lock()
        if !hasReleasedLease {
            hasReleasedLease = true
            shouldReleaseLease = true
            switch state {
            case .pending:
                state = .completed(result)
                continuationToResume = continuation
                continuation = nil
            case .canceling:
                state = .canceled
                continuationToResume = continuation
                continuation = nil
                resumeWithCancellation = true
            case .canceled, .completed:
                break
            }
        }
        lock.unlock()

        if shouldReleaseLease {
            waiterGroup.release(lease)
            if resumeWithCancellation {
                continuationToResume?.resume(throwing: CancellationError())
            } else {
                continuationToResume?.resume(with: result)
            }
        }
    }

    private func install(_ newContinuation: CheckedContinuation<Void, Error>) {
        var completedResult: Result<Void, Error>?
        var wasCanceled = false
        lock.lock()
        switch state {
        case .pending:
            continuation = newContinuation
        case .canceling:
            continuation = newContinuation
        case .canceled:
            wasCanceled = true
        case let .completed(result):
            completedResult = result
        }
        lock.unlock()

        if wasCanceled {
            newContinuation.resume(throwing: CancellationError())
        } else if let completedResult {
            newContinuation.resume(with: completedResult)
        }
    }
}

final class ThumbnailCancellationSignal: @unchecked Sendable {
    private enum State {
        case pending
        case completed
        case canceled
    }

    private let lock = NSLock()
    private var state: State = .pending
    private var continuation: CheckedContinuation<Void, Error>?

    func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                install(continuation)
            }
        } onCancel: {
            cancel()
        }
    }

    func complete() {
        var continuationToResume: CheckedContinuation<Void, Error>?
        lock.lock()
        if case .pending = state {
            state = .completed
            continuationToResume = continuation
            continuation = nil
        }
        lock.unlock()
        continuationToResume?.resume()
    }

    private func cancel() {
        var continuationToResume: CheckedContinuation<Void, Error>?
        lock.lock()
        if case .pending = state {
            state = .canceled
            continuationToResume = continuation
            continuation = nil
        }
        lock.unlock()
        continuationToResume?.resume(throwing: CancellationError())
    }

    private func install(_ newContinuation: CheckedContinuation<Void, Error>) {
        var completed = false
        var canceled = false
        lock.lock()
        switch state {
        case .pending:
            continuation = newContinuation
        case .completed:
            completed = true
        case .canceled:
            canceled = true
        }
        lock.unlock()

        if completed {
            newContinuation.resume()
        } else if canceled {
            newContinuation.resume(throwing: CancellationError())
        }
    }
}

final class ThumbnailSaveNotificationBox: @unchecked Sendable {
    var notification: Notification?
}