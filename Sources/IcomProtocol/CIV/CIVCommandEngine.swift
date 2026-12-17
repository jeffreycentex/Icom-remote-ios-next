// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Single-flight serialized CI-V command engine with retry, pacing, and clean cancellation.
public actor CIVCommandEngine {
    public typealias SendHandler = @Sendable (Data) async throws -> Void

    private struct BusWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct PendingAttempt {
        let id: UUID
        let matchReply: @Sendable (CIVFrame) -> Bool
        var earlyReply: CIVFrame?
    }

    private struct ActiveWaiter {
        let id: UUID
        let matchReply: @Sendable (CIVFrame) -> Bool
        let timeoutTask: Task<Void, Never>
        let continuation: CheckedContinuation<CIVFrame?, Error>
    }

    public private(set) var hasPendingTransaction: Bool = false

    private let retryInterval: Duration
    private let maxAttempts: Int
    private let minimumPace: Duration

    private var isBusBusy = false
    private var busWaiters: [BusWaiter] = []
    private var pendingAttempt: PendingAttempt?
    private var activeWaiter: ActiveWaiter?
    private var cancelledIDs: Set<UUID> = []
    private var cancelGeneration: UInt64 = 0
    private var lastSendTime: ContinuousClock.Instant?

    public init(
        retryInterval: Duration = .milliseconds(500),
        maxAttempts: Int = 3,
        minimumPace: Duration = .milliseconds(20)
    ) {
        self.retryInterval = retryInterval
        self.maxAttempts = max(1, maxAttempts)
        self.minimumPace = minimumPace
    }

    public func ingest(_ frame: CIVFrame) {
        if let active = activeWaiter {
            if frame.isNak || active.matchReply(frame) {
                activeWaiter = nil
                active.timeoutTask.cancel()
                active.continuation.resume(returning: frame)
            }
            return
        }

        if var pending = pendingAttempt,
           pending.earlyReply == nil,
           frame.isNak || pending.matchReply(frame)
        {
            pending.earlyReply = frame
            pendingAttempt = pending
        }
    }

    public func execute(
        command: [UInt8],
        radioAddress: UInt8,
        send: SendHandler,
        matchReply: @escaping @Sendable (CIVFrame) -> Bool
    ) async throws -> CIVFrame {
        try await acquireBus()
        let generation = cancelGeneration
        hasPendingTransaction = true
        defer {
            hasPendingTransaction = false
            releaseBus()
        }

        let encoded = CIVCodec.encode(command: command, radioAddress: radioAddress)
        let commandHex = String(format: "%02X", command.first ?? 0)

        for _ in 0..<maxAttempts {
            try Task.checkCancellation()
            if cancelGeneration != generation {
                throw RadioClientError.cancelled
            }

            try await enforcePace(generation: generation)

            let attemptID = UUID()
            pendingAttempt = PendingAttempt(id: attemptID, matchReply: matchReply, earlyReply: nil)
            do {
                try await send(encoded)
            } catch {
                if pendingAttempt?.id == attemptID {
                    pendingAttempt = nil
                }
                throw error
            }

            let earlyReply: CIVFrame?
            if pendingAttempt?.id == attemptID {
                earlyReply = pendingAttempt?.earlyReply
                pendingAttempt = nil
            } else {
                earlyReply = nil
            }

            try Task.checkCancellation()
            if cancelGeneration != generation {
                throw RadioClientError.cancelled
            }

            let reply: CIVFrame?
            if let earlyReply {
                reply = earlyReply
            } else {
                reply = try await awaitSingleAttempt(matchReply: matchReply)
            }

            if let reply {
                if reply.isNak {
                    throw RadioClientError.protocolError("Radio rejected CI-V command 0x\(commandHex)")
                }
                return reply
            }
        }

        throw RadioClientError.commandTimeout("Timed out waiting for CI-V reply to 0x\(commandHex)")
    }

    public func sendFireAndForget(
        command: [UInt8],
        radioAddress: UInt8,
        send: SendHandler
    ) async throws {
        try await acquireBus()
        let generation = cancelGeneration
        defer {
            releaseBus()
        }

        try await enforcePace(generation: generation)
        let encoded = CIVCodec.encode(command: command, radioAddress: radioAddress)
        try await send(encoded)
    }

    public func cancelAll() {
        cancelGeneration &+= 1
        pendingAttempt = nil

        if let active = activeWaiter {
            activeWaiter = nil
            active.timeoutTask.cancel()
            active.continuation.resume(throwing: RadioClientError.cancelled)
        }

        let pending = busWaiters
        busWaiters.removeAll()
        for waiter in pending {
            waiter.continuation.resume(throwing: RadioClientError.cancelled)
        }
    }

    // MARK: - Private Bus Serialization & Waiter Lifecycle

    private func acquireBus() async throws {
        try Task.checkCancellation()
        if !isBusBusy {
            isBusBusy = true
            return
        }

        let waiterID = UUID()
        defer { cancelledIDs.remove(waiterID) }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enqueueBusWaiter(id: waiterID, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelBusWaiter(id: waiterID) }
        }
    }

    private func enqueueBusWaiter(id: UUID, continuation: CheckedContinuation<Void, Error>) {
        if cancelledIDs.remove(id) != nil || Task.isCancelled {
            continuation.resume(throwing: CancellationError())
            return
        }
        busWaiters.append(BusWaiter(id: id, continuation: continuation))
    }

    private func cancelBusWaiter(id: UUID) {
        if let index = busWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = busWaiters.remove(at: index)
            waiter.continuation.resume(throwing: CancellationError())
        } else {
            cancelledIDs.insert(id)
        }
    }

    private func releaseBus() {
        if !busWaiters.isEmpty {
            let next = busWaiters.removeFirst()
            next.continuation.resume()
        } else {
            isBusBusy = false
        }
    }

    private func enforcePace(generation: UInt64) async throws {
        if let lastSendTime, minimumPace > .zero {
            let elapsed = ContinuousClock.now - lastSendTime
            if elapsed < minimumPace {
                try await Task.sleep(for: minimumPace - elapsed)
                try Task.checkCancellation()
                if cancelGeneration != generation {
                    throw RadioClientError.cancelled
                }
            }
        }
        lastSendTime = .now
    }

    private func awaitSingleAttempt(
        matchReply: @escaping @Sendable (CIVFrame) -> Bool
    ) async throws -> CIVFrame? {
        let attemptID = UUID()
        let interval = retryInterval
        defer { cancelledIDs.remove(attemptID) }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CIVFrame?, Error>) in
                installActiveWaiter(
                    id: attemptID,
                    interval: interval,
                    matchReply: matchReply,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { await self.cancelActiveWaiter(id: attemptID) }
        }
    }

    private func installActiveWaiter(
        id: UUID,
        interval: Duration,
        matchReply: @escaping @Sendable (CIVFrame) -> Bool,
        continuation: CheckedContinuation<CIVFrame?, Error>
    ) {
        if cancelledIDs.remove(id) != nil || Task.isCancelled {
            continuation.resume(throwing: CancellationError())
            return
        }

        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: interval)
            } catch {
                return
            }
            await self?.timeoutActiveWaiter(id: id)
        }

        activeWaiter = ActiveWaiter(
            id: id,
            matchReply: matchReply,
            timeoutTask: timeoutTask,
            continuation: continuation
        )
    }

    private func timeoutActiveWaiter(id: UUID) {
        guard let active = activeWaiter, active.id == id else { return }
        activeWaiter = nil
        active.continuation.resume(returning: nil)
    }

    private func cancelActiveWaiter(id: UUID) {
        if let active = activeWaiter, active.id == id {
            activeWaiter = nil
            active.timeoutTask.cancel()
            active.continuation.resume(throwing: CancellationError())
        } else {
            cancelledIDs.insert(id)
        }
    }
}
