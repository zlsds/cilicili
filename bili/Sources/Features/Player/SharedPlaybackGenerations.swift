import Foundation

/// Value state for one serial playback owner. Adapters associate native events with the
/// operation that produced them and check tokens again wherever observations are committed.
nonisolated struct SharedPlaybackGenerations: Sendable {
    enum Seek: Equatable, Sendable {
        case absolute(Double)
        case relative(Double)

        fileprivate var isValid: Bool {
            switch self {
            case .absolute(let seconds): seconds.isFinite && seconds >= 0
            case .relative(let seconds): seconds.isFinite
            }
        }
    }

    enum Operation: Equatable, Sendable {
        case coldStart
        case resume(at: Double)
        case seek(Seek)
        case routeRevalidation(resumeAt: Double)
        case reload(resumeAt: Double)

        fileprivate var isValid: Bool {
            switch self {
            case .coldStart: true
            case .seek(let seek): seek.isValid
            case .resume(let time), .routeRevalidation(let time), .reload(let time):
                time.isFinite && time >= 0
            }
        }
    }

    struct OperationToken: Equatable, Sendable {
        fileprivate let ownerID: UUID
        let mediaGeneration, operationGeneration: UInt64
        let operation: Operation
    }

    struct CacheToken: Equatable, Sendable {
        let operation: OperationToken
        let revision: UInt64
    }

    private enum Phase: Sendable {
        case idle, awaitingLoad, ready, awaitingSeekSubmission, awaitingSeekStart, awaitingSeekRestart
    }

    private let ownerID: UUID
    private var phase = Phase.idle
    private var mediaGeneration: UInt64 = 0
    private var operationGeneration: UInt64 = 0
    private var cacheRevision: UInt64 = 0
    private(set) var currentOperation: OperationToken?

    init(ownerID: UUID) {
        self.ownerID = ownerID
    }

    @discardableResult mutating func begin(_ operation: Operation) -> OperationToken? {
        guard operation.isValid else { return nil }
        if case .seek = operation {
            guard phase != .idle, phase != .awaitingLoad else { return nil }
            phase = .awaitingSeekSubmission
        } else {
            mediaGeneration += 1
            phase = .awaitingLoad
        }
        operationGeneration += 1
        cacheRevision += 1
        let token = OperationToken(ownerID: ownerID, mediaGeneration: mediaGeneration,
            operationGeneration: operationGeneration, operation: operation)
        currentOperation = token
        return token
    }

    func isCurrent(_ token: OperationToken) -> Bool {
        currentOperation == token
    }

    @discardableResult mutating func mediaLoaded(_ token: OperationToken) -> Bool {
        guard isCurrent(token), phase == .awaitingLoad else { return false }
        phase = .ready
        return true
    }

    @discardableResult mutating func seekSubmitted(_ token: OperationToken, succeeded: Bool) -> Bool {
        guard isCurrent(token), phase == .awaitingSeekSubmission else { return false }
        phase = succeeded ? .awaitingSeekStart : .ready
        return true
    }

    @discardableResult mutating func seekStarted(_ token: OperationToken) -> Bool {
        guard isCurrent(token), phase == .awaitingSeekStart else { return false }
        phase = .awaitingSeekRestart
        cacheRevision += 1
        return true
    }

    @discardableResult mutating func seekRestarted(_ token: OperationToken) -> Bool {
        guard isCurrent(token), phase == .awaitingSeekRestart else { return false }
        phase = .ready
        return true
    }

    var cacheToken: CacheToken? {
        guard let currentOperation, phase == .ready else { return nil }
        return CacheToken(operation: currentOperation, revision: cacheRevision)
    }

    func acceptsCache(_ token: CacheToken) -> Bool {
        cacheToken == token
    }

    @discardableResult mutating func invalidateCache(for token: OperationToken) -> Bool {
        guard isCurrent(token) else { return false }
        cacheRevision += 1
        return true
    }

    mutating func invalidate() {
        currentOperation = nil
        cacheRevision += 1
        phase = .idle
    }
}
