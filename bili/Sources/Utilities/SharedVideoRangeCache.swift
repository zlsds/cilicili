import CryptoKit
import Foundation
import QuartzCore
import os

nonisolated enum VideoRangeFetchLeaseError: Error, Equatable, Sendable { case invalidSlice(offset: Int, length: Int?) }

nonisolated private final class VideoRangeFetchWaiter: @unchecked Sendable {
    enum State { case prepared, waiting, cancelled, finished }
    let id = UUID()
    let leaseID: UUID
    let offset: Int
    let length: Int?
    var state: State = .prepared
    var continuation: CheckedContinuation<Data, Error>?
    var resolvedResult: Result<Data, Error>?
    init(leaseID: UUID, offset: Int, length: Int?) {
        self.leaseID = leaseID
        self.offset = offset
        self.length = length
    }
}

/// The exact range admission outlives detached loaders, actor hops and
/// external fetch tokens. Absence of a new TaskLocal never revives it.
nonisolated struct VideoRangeScopedAuthorization:Equatable,Sendable {
    let id=UUID()
    let authorization:@Sendable()->Bool
    static func ==(lhs:Self,rhs:Self)->Bool{lhs.id==rhs.id}
    static func effective(_ retained:Self?)->(@Sendable()->Bool)? {
        let ambient=ReferenceStandbyNetworkAuthorization.current
        switch (retained,ambient) {
        case (nil,nil):return nil
        case (let retained?,nil):return retained.authorization
        case (nil,let ambient?):return ambient
        case (let retained?,let ambient?):return {retained.authorization() && ambient()}
        }
    }
}

nonisolated final class VideoRangeSharedFetch: @unchecked Sendable {
    private typealias Completion = @Sendable (Result<Data, Error>) async -> Void
    private let lock = NSLock()
    private let hasExternalOwner: Bool
    private let networkAuthorization:(@Sendable()->Bool)?
    var isScopedProducer:Bool{networkAuthorization != nil}
    var hasRevokedScopedProducer:Bool {networkAuthorization?()==false}
    private var registeredLeases = Set<UUID>()
    private var waiters: [UUID: VideoRangeFetchWaiter] = [:]
    private var publishedResult: Result<Data, Error>?
    private var isFinishing = false, startWasCalled = false, cancellationRequested = false, isInvalidated = false
    private var publicationEpoch: UInt64 = 0
    private var activeFinishingEpoch: UInt64?
    private var producerTask: Task<Void, Never>?
    private var completionHandler: Completion?
    init(hasExternalOwner: Bool = false,
        networkAuthorization:(@Sendable()->Bool)?=ReferenceStandbyNetworkAuthorization.current) {
        self.hasExternalOwner=hasExternalOwner;self.networkAuthorization=networkAuthorization
    }
    var isJoinable: Bool {
        lock.withLock {
            publishedResult == nil && !cancellationRequested && !isInvalidated
                && (hasExternalOwner || !registeredLeases.isEmpty)
        }
    }
    var isInvalidatedState: Bool {
        lock.withLock { isInvalidated || cancellationRequested }
    }
    func makeLease(offset: Int = 0, length: Int? = nil,
        authorization:(@Sendable()->Bool)?=ReferenceStandbyNetworkAuthorization.current) -> VideoRangeFetchLease {
        let leaseID = UUID()
        lock.withLock {
            if publishedResult == nil, !cancellationRequested, !isInvalidated { registeredLeases.insert(leaseID) }
        }
        return VideoRangeFetchLease(fetch:self,leaseID:leaseID,offset:offset,length:length,authorization:authorization)
    }
    func joinLease(offset: Int = 0, length: Int? = nil,
        authorization:(@Sendable()->Bool)?=ReferenceStandbyNetworkAuthorization.current) -> VideoRangeFetchLease? {
        let leaseID = UUID()
        let joined = lock.withLock { () -> Bool in
            guard publishedResult == nil, !cancellationRequested, !isInvalidated,
                hasExternalOwner || !registeredLeases.isEmpty
            else {
                return false
            }
            registeredLeases.insert(leaseID)
            return true
        }
        return joined ? VideoRangeFetchLease(fetch:self,leaseID:leaseID,offset:offset,length:length,authorization:authorization) : nil
    }
    func start(loader: @escaping @Sendable () async throws -> Data,
        onComplete: @escaping @Sendable (Result<Data, Error>) async -> Void) {
        enum StartAction {
            case alreadyStarted
            case scheduleCallback(Completion, Result<Data, Error>, UInt64)
            case cancelImmediately
            case runLoader
        }
        let action: StartAction = lock.withLock {
            guard !startWasCalled else { return .alreadyStarted }
            startWasCalled = true
            completionHandler = onComplete
            if let publishedResult, let callback = completionHandler {
                completionHandler = nil
                return .scheduleCallback(callback, publishedResult, publicationEpoch)
            }
            if !cancellationRequested, !isInvalidated {
                if hasExternalOwner || !registeredLeases.isEmpty { return .runLoader }
                cancellationRequested = true
            }
            return .cancelImmediately
        }
        switch action {
        case .alreadyStarted: return
        case .scheduleCallback(let cb, let res, let epoch):
            scheduleCompletionCallback(cb, result: res, publicationEpoch: epoch)
            return
        case .cancelImmediately:
            beginCompletion(.failure(CancellationError()))
            return
        case .runLoader: break
        }
        let authorization=networkAuthorization
        let task = Task.detached(priority: .userInitiated) { [weak self, loader] in
            guard let self, self.shouldRunProducer() else { return }
            let result: Result<Data, Error>
            do {
                if let authorization {
                    result = .success(try await ReferenceStandbyNetworkAuthorization.$current.withValue(authorization){
                        try ReferenceStandbyNetworkAuthorization.check()
                        let data=try await loader()
                        try ReferenceStandbyNetworkAuthorization.check()
                        return data
                    })
                }else{result = .success(try await loader())}
            }catch{result = .failure(error)}
            self.beginCompletion(result)
        }
        let attached = lock.withLock { () -> Bool in
            if publishedResult == nil, !isFinishing, !cancellationRequested, !isInvalidated,
                hasExternalOwner || !registeredLeases.isEmpty {
                producerTask = task
                return true
            }
            if publishedResult == nil, !isFinishing { cancellationRequested = true }
            return false
        }
        guard !attached else { return }
        task.cancel()
        beginCompletion(.failure(CancellationError()))
    }
    func complete(_ result: Result<Data, Error>) { beginCompletion(result) }
    func cancel() {
        let action: (
            shouldBeginCompletion: Bool,
            taskToCancel: Task<Void, Never>?,
            immediateWaiters: [(CheckedContinuation<Data, Error>, Result<Data, Error>)]
        ) = lock.withLock {
            guard publishedResult == nil else { return (false, nil, []) }
            cancellationRequested = true
            isInvalidated = true
            publicationEpoch &+= 1
            let task = producerTask
            producerTask = nil
            if isFinishing {
                isFinishing = false
                activeFinishingEpoch = nil
                let cancelled: Result<Data, Error> = .failure(CancellationError())
                publishedResult = cancelled
                registeredLeases.removeAll(keepingCapacity: false)
                return (false, task, resolveAllWaitersLocked(with: cancelled))
            }
            return (true, task, [])
        }
        action.taskToCancel?.cancel()
        for (continuation, waiterResult) in action.immediateWaiters {
            continuation.resume(with: waiterResult)
        }
        if action.shouldBeginCompletion {
            beginCompletion(.failure(CancellationError()))
        }
    }
    private func shouldRunProducer() -> Bool {
        lock.withLock {
            publishedResult == nil && !isFinishing && !cancellationRequested && !isInvalidated
                && (hasExternalOwner || !registeredLeases.isEmpty)
        }
    }
    private func beginCompletion(_ proposedResult: Result<Data, Error>) {
        let outcome: (Bool, Result<Data, Error>, Completion?, UInt64) = lock.withLock {
            guard publishedResult == nil, !isFinishing else { return (false, proposedResult, nil, 0) }
            let finalResult = (cancellationRequested || isInvalidated || hasRevokedScopedProducer) ? .failure(CancellationError()) : proposedResult
            let capturedEpoch = publicationEpoch
            isFinishing = true
            activeFinishingEpoch = capturedEpoch
            producerTask = nil
            let callback = completionHandler
            completionHandler = nil
            return (true, finalResult, callback, capturedEpoch)
        }
        guard outcome.0 else { return }
        if let callback = outcome.2 {
            scheduleCompletionCallback(callback, result: outcome.1, publicationEpoch: outcome.3)
        } else { publish(outcome.1, expectedEpoch: outcome.3) }
    }
    private func effectiveCompletionResult(
        _ proposed: Result<Data, Error>,
        expectedEpoch: UInt64
    ) -> Result<Data, Error> {
        lock.withLock {
            if isInvalidated || cancellationRequested || hasRevokedScopedProducer || publicationEpoch != expectedEpoch {
                return .failure(CancellationError())
            }
            return proposed
        }
    }
    private func scheduleCompletionCallback(
        _ callback: @escaping Completion,
        result: Result<Data, Error>,
        publicationEpoch capturedEpoch: UInt64
    ) {
        Task.detached(priority: nil) { [weak self] in
            let callbackResult = self?.effectiveCompletionResult(result, expectedEpoch: capturedEpoch)
                ?? .failure(CancellationError())
            await callback(callbackResult)
            guard let self else { return }
            let publishResult = self.effectiveCompletionResult(callbackResult, expectedEpoch: capturedEpoch)
            self.publish(publishResult, expectedEpoch: capturedEpoch)
        }
    }
    private func resolveAllWaitersLocked(
        with result: Result<Data, Error>
    ) -> [(CheckedContinuation<Data, Error>, Result<Data, Error>)] {
        var list: [(CheckedContinuation<Data, Error>, Result<Data, Error>)] = []
        for waiter in waiters.values {
            let waiterResult = slicedResult(result, offset: waiter.offset, length: waiter.length)
            switch waiter.state {
            case .prepared:
                waiter.state = .finished
                waiter.resolvedResult = waiterResult
            case .waiting:
                waiter.state = .finished
                if let cont = waiter.continuation { list.append((cont, waiterResult)) }
                waiter.continuation = nil
            case .cancelled, .finished: break
            }
        }
        waiters.removeAll(keepingCapacity: false)
        return list
    }
    fileprivate func publishCompletionResult(_ result: Result<Data, Error>) -> Result<Data, Error> {
        let (finalResult, continuations): (
            Result<Data, Error>,
            [(CheckedContinuation<Data, Error>, Result<Data, Error>)]
        ) = lock.withLock {
            isFinishing = false
            let expectedEpoch = activeFinishingEpoch
            activeFinishingEpoch = nil
            if let existing = publishedResult { return (existing, []) }
            let resolved: Result<Data, Error>
            if isInvalidated || cancellationRequested || hasRevokedScopedProducer
                || (expectedEpoch != nil && publicationEpoch != expectedEpoch)
            {
                resolved = .failure(CancellationError())
            } else {
                resolved = result
            }
            publishedResult = resolved
            producerTask = nil
            completionHandler = nil
            registeredLeases.removeAll(keepingCapacity: false)
            return (resolved, resolveAllWaitersLocked(with: resolved))
        }
        for (continuation, waiterResult) in continuations { continuation.resume(with: waiterResult) }
        return finalResult
    }
    private func publish(_ result: Result<Data, Error>, expectedEpoch: UInt64) {
        let continuations: [(CheckedContinuation<Data, Error>, Result<Data, Error>)] = lock.withLock {
            isFinishing = false
            activeFinishingEpoch = nil
            guard publishedResult == nil else { return [] }
            let finalResult: Result<Data, Error>
            if isInvalidated || cancellationRequested || hasRevokedScopedProducer || publicationEpoch != expectedEpoch {
                finalResult = .failure(CancellationError())
            } else {
                finalResult = result
            }
            publishedResult = finalResult
            producerTask = nil
            completionHandler = nil
            registeredLeases.removeAll(keepingCapacity: false)
            return resolveAllWaitersLocked(with: finalResult)
        }
        for (continuation, waiterResult) in continuations { continuation.resume(with: waiterResult) }
    }
    fileprivate func prepare(_ waiter: VideoRangeFetchWaiter) -> Bool {
        let taskWasCancelled = Task.isCancelled
        let shouldCancelProducer = lock.withLock { () -> Bool in
            if taskWasCancelled {
                waiter.state = .cancelled
                return removeLeaseIfUnusedLocked(waiter.leaseID)
            }
            if publishedResult == nil, !cancellationRequested, !isInvalidated { registeredLeases.insert(waiter.leaseID) }
            waiters[waiter.id] = waiter
            return false
        }
        if shouldCancelProducer { cancel() }
        return taskWasCancelled
    }
    fileprivate func awaitValue(_ waiter: VideoRangeFetchWaiter) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let outcome: (Result<Data, Error>?, Bool) = lock.withLock {
                switch waiter.state {
                case .cancelled: return (.failure(CancellationError()), false)
                case .finished: return (waiter.resolvedResult ?? .failure(CancellationError()), false)
                case .prepared, .waiting:
                    if Task.isCancelled {
                        waiter.state = .cancelled
                        waiter.continuation = nil
                        waiters.removeValue(forKey: waiter.id)
                        return (.failure(CancellationError()), removeLeaseIfUnusedLocked(waiter.leaseID))
                    } else if let publishedResult {
                        waiter.state = .finished
                        waiters.removeValue(forKey: waiter.id)
                        return (slicedResult(publishedResult, offset: waiter.offset, length: waiter.length), false)
                    } else {
                        waiter.state = .waiting
                        waiter.continuation = continuation
                        return (nil, false)
                    }
                }
            }
            guard let immediateResult = outcome.0 else { return }
            if outcome.1 { cancel() }
            continuation.resume(with: immediateResult)
        }
    }
    fileprivate func cancel(_ waiter: VideoRangeFetchWaiter) {
        let (continuation, shouldCancelProducer) = lock.withLock {
            () -> (CheckedContinuation<Data, Error>?, Bool) in
            guard waiter.state == .prepared || waiter.state == .waiting else { return (nil, false) }
            waiter.state = .cancelled
            let cont = waiter.continuation
            waiter.continuation = nil
            waiters.removeValue(forKey: waiter.id)
            return (cont, removeLeaseIfUnusedLocked(waiter.leaseID))
        }
        continuation?.resume(throwing: CancellationError())
        if shouldCancelProducer { cancel() }
    }
    fileprivate func releaseLease(_ leaseID: UUID) {
        let shouldCancel = lock.withLock {
            hasWaitingWaiterLocked(for: leaseID) ? false : removeLeaseIfUnusedLocked(leaseID)
        }
        if shouldCancel { cancel() }
    }
    private func hasWaitingWaiterLocked(for leaseID: UUID) -> Bool {
        waiters.values.contains { $0.leaseID == leaseID && ($0.state == .prepared || $0.state == .waiting) }
    }
    private func removeLeaseIfUnusedLocked(_ leaseID: UUID) -> Bool {
        guard !hasWaitingWaiterLocked(for: leaseID), registeredLeases.remove(leaseID) != nil else { return false }
        let shouldCancel = publishedResult == nil && !isFinishing && !hasExternalOwner && registeredLeases.isEmpty
        if shouldCancel { cancellationRequested = true }
        return shouldCancel
    }
    private func slicedResult(_ result: Result<Data, Error>, offset: Int, length: Int?) -> Result<Data, Error> {
        result.flatMap { data in
            guard offset >= 0, offset <= data.count, length.map({ $0 >= 0 }) ?? true else {
                return .failure(VideoRangeFetchLeaseError.invalidSlice(offset: offset, length: length))
            }
            let available = data.count - offset
            let sliceLength = length ?? available
            guard sliceLength <= available else {
                return .failure(VideoRangeFetchLeaseError.invalidSlice(offset: offset, length: length))
            }
            return (offset == 0 && sliceLength == data.count)
                ? .success(data) : .success(data.subdata(in: offset..<(offset + sliceLength)))
        }
    }
}

nonisolated final class VideoRangeFetchLease: @unchecked Sendable {
    private let fetch: VideoRangeSharedFetch
    private let leaseID: UUID
    private let offset: Int
    private let length: Int?
    private let authorization:(@Sendable()->Bool)?
    fileprivate init(fetch: VideoRangeSharedFetch, leaseID: UUID, offset: Int, length: Int?,
        authorization:(@Sendable()->Bool)?) {
        self.fetch=fetch;self.leaseID=leaseID;self.offset=offset;self.length=length;self.authorization=authorization
    }
    deinit { fetch.releaseLease(leaseID) }
    var hasRevokedScopedProducer:Bool {fetch.hasRevokedScopedProducer}
    var isScopedProducer:Bool{fetch.isScopedProducer}
    var value: Data {
        get async throws {
            guard authorization?() != false,ReferenceStandbyNetworkAuthorization.current?() != false else{
                fetch.releaseLease(leaseID);throw CancellationError()
            }
            let waiter = VideoRangeFetchWaiter(leaseID: leaseID, offset: offset, length: length)
            if fetch.prepare(waiter) { throw CancellationError() }
            let data=try await withTaskCancellationHandler(
                operation: { try await fetch.awaitValue(waiter) }, onCancel: { fetch.cancel(waiter) })
            try Task.checkCancellation()
            // Both producer and consumer must still be live at actual return,
            // even if a successful publication raced owner retirement.
            guard !fetch.hasRevokedScopedProducer,authorization?() != false,
                  ReferenceStandbyNetworkAuthorization.current?() != false else{throw CancellationError()}
            return data
        }
    }
}

nonisolated struct VideoRangeCacheStatistics: Sendable {
    let entryCount, estimatedBytes, byteCapacity: Int
}

nonisolated struct BoundedLRUDictionary<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private struct Node: Sendable {
        var key: Key
        var value: Value
        var prev: Int?
        var next: Int?
    }

    private var nodes: [Node?] = []
    private var freeIndices: [Int] = []
    private var indexByKey: [Key: Int] = [:]
    private var head: Int?
    private var tail: Int?
    private(set) var count: Int = 0
    var maxCount: Int?

    init(maxCount: Int? = nil, minimumCapacity: Int = 0) {
        self.maxCount = maxCount
        if minimumCapacity > 0 {
            nodes.reserveCapacity(minimumCapacity)
            indexByKey.reserveCapacity(minimumCapacity)
        }
    }

    var isEmpty: Bool { count == 0 }
    var oldestKey: Key? { head.flatMap { nodes[$0]?.key } }
    var oldest: (key: Key, value: Value)? {
        guard let head, let node = nodes[head] else { return nil }
        return (node.key, node.value)
    }

    func peek(_ key: Key) -> Value? {
        guard let idx = indexByKey[key] else { return nil }
        return nodes[idx]?.value
    }

    func contains(_ key: Key) -> Bool {
        indexByKey[key] != nil
    }

    @discardableResult
    mutating func value(forKey key: Key) -> Value? {
        guard let idx = indexByKey[key], let value = nodes[idx]?.value else { return nil }
        moveToTail(idx)
        return value
    }

    mutating func touch(_ key: Key) {
        guard let idx = indexByKey[key] else { return }
        moveToTail(idx)
    }

    @discardableResult
    mutating func setValue(_ value: Value, forKey key: Key) -> [(key: Key, value: Value)] {
        if let idx = indexByKey[key] {
            nodes[idx]?.value = value
            moveToTail(idx)
            return []
        }
        let newIndex: Int
        if let recycled = freeIndices.popLast() {
            newIndex = recycled
            nodes[newIndex] = Node(key: key, value: value, prev: tail, next: nil)
        } else {
            newIndex = nodes.count
            nodes.append(Node(key: key, value: value, prev: tail, next: nil))
        }
        if let oldTail = tail {
            nodes[oldTail]?.next = newIndex
        } else {
            head = newIndex
        }
        tail = newIndex
        indexByKey[key] = newIndex
        count += 1
        guard let maxCount else { return [] }
        let clampedMax = max(0, maxCount)
        if count <= clampedMax { return [] }
        return evictOldest(untilCountAtMost: clampedMax)
    }

    @discardableResult
    mutating func removeValue(forKey key: Key) -> Value? {
        guard let idx = indexByKey.removeValue(forKey: key), let node = nodes[idx] else { return nil }
        unlink(idx)
        nodes[idx] = nil
        freeIndices.append(idx)
        count -= 1
        return node.value
    }

    @discardableResult
    mutating func removeOldest() -> (key: Key, value: Value)? {
        guard let idx = head, let node = nodes[idx] else { return nil }
        indexByKey.removeValue(forKey: node.key)
        unlink(idx)
        nodes[idx] = nil
        freeIndices.append(idx)
        count -= 1
        return (node.key, node.value)
    }

    @discardableResult
    mutating func evictOldest(untilCountAtMost targetCount: Int) -> [(key: Key, value: Value)] {
        let clamped = max(0, targetCount)
        guard count > clamped else { return [] }
        var evicted: [(key: Key, value: Value)] = []
        evicted.reserveCapacity(count - clamped)
        while count > clamped, let entry = removeOldest() {
            evicted.append(entry)
        }
        return evicted
    }

    mutating func removeAll(keepingCapacity: Bool = false) {
        nodes.removeAll(keepingCapacity: keepingCapacity)
        freeIndices.removeAll(keepingCapacity: keepingCapacity)
        indexByKey.removeAll(keepingCapacity: keepingCapacity)
        head = nil
        tail = nil
        count = 0
    }

    private mutating func unlink(_ idx: Int) {
        guard let node = nodes[idx] else { return }
        if let prev = node.prev {
            nodes[prev]?.next = node.next
        } else {
            head = node.next
        }
        if let next = node.next {
            nodes[next]?.prev = node.prev
        } else {
            tail = node.prev
        }
        nodes[idx]?.prev = nil
        nodes[idx]?.next = nil
    }

    private mutating func moveToTail(_ idx: Int) {
        guard idx != tail else { return }
        unlink(idx)
        nodes[idx]?.prev = tail
        nodes[idx]?.next = nil
        if let oldTail = tail {
            nodes[oldTail]?.next = idx
        } else {
            head = idx
        }
        tail = idx
    }
}

actor VideoRangeCache {
    static let shared = VideoRangeCache()
    private struct CachedRangeEntry: Sendable {
        let range: HTTPByteRange
        let fileURL: URL
        let writeGeneration: UInt64
    }
    private struct HotMemoryEntry: Sendable {
        let range: HTTPByteRange
        let mediaHash: String
        let data: Data
    }
    private struct DiskFileMeta: Sendable {
        let url: URL
        var bytes: Int64
        var lastAccess: TimeInterval
        var writeGeneration: UInt64 = 0
    }
    private struct DiskIndexState: Sendable {
        var isIndexed: Bool = false
        var files: [String: DiskFileMeta] = [:]
        var totalBytes: Int64 = 0
        var globalEpoch: UInt64 = 0
        var invalidatedGenerationByHash: [String: UInt64] = [:]
    }
    private struct PendingRangeEntry: Sendable {
        let range: HTTPByteRange
        let fetch: VideoRangeSharedFetch
    }
    private let maxCacheBytes: Int64 = 512 * 1024 * 1024
    private let maxHotMemoryBytes: Int = 48 * 1024 * 1024
    private let maxHotMemoryEntries: Int = 256
    private let maxSingleHotMemoryEntryBytes: Int = 8 * 1024 * 1024
    private let fileManager = FileManager.default
    private let rootURL: URL
    private let diskIOQueue = DispatchQueue(label: "cc.bili.video-range-disk-io", qos: .utility)
    private let hasPreparedDirectory = OSAllocatedUnfairLock(initialState: false)
    private let diskIndexLock = OSAllocatedUnfairLock(initialState: DiskIndexState())
    private var cacheEpoch: UInt64 = 0
    private var nextGeneration: UInt64 = 0
    private var invalidatedGenerationByHash: [String: UInt64] = [:]
    private var hotMemoryEntries = BoundedLRUDictionary<String, HotMemoryEntry>()
    private var hotMemoryKeysByMediaHash: [String: Set<String>] = [:]
    private var hotMemoryBytes = 0
    private var hotMemoryHits = 0
    private var pendingFetches: [String: VideoRangeSharedFetch] = [:]
    #if DEBUG && os(iOS)
        private var recoveryTaskOwners: [String: RecoveryRangeTaskOwner] = [:]
    #endif
    private var cachedRangesByURLHash: [String: [CachedRangeEntry]] = [:]
    private var pendingRangesByURLHash: [String: [PendingRangeEntry]] = [:]
    private var storeCountSinceTrim = 0
    private var trimTask: Task<Void, Never>?
    #if DEBUG
        private var beforeFinishBufferedFetchHook: (@Sendable () async -> Void)?
        private var scopedPendingJoinHook:(@Sendable()->Void)?
        func debugSetScopedPendingJoin(_ hook:@escaping @Sendable()->Void){scopedPendingJoinHook=hook}
        private var afterEnterFinishBufferedFetchHook: (@Sendable () async -> Void)?
        private var afterAwaitBufferedLeaseHook: (@Sendable () async -> Void)?
    #endif
    init(rootURL: URL? = nil) {
        self.rootURL = rootURL ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VideoRangeCache", isDirectory: true)
        let targetRoot = self.rootURL
        let lock = self.diskIndexLock
        diskIOQueue.async {
            Self.buildInitialDiskIndex(at: targetRoot, into: lock)
        }
    }
    nonisolated static func canonicalMediaIdentity(for url: URL) -> String {
        guard let host = url.host?.lowercased(),
            host.contains(".bilivideo.") || host.contains(".acgvideo.") || host.contains(".akamaized.")
        else { return url.absoluteString }
        let path = url.path
        let lowerPath = path.lowercased()
        let isStableMediaPath =
            path.count > 16
            && (lowerPath.contains("/upgcxcode/") || lowerPath.contains("/v1/resource/")
                || lowerPath.hasSuffix(".m4s") || lowerPath.hasSuffix(".mp4") || lowerPath.hasSuffix(".flv"))
        return isStableMediaPath ? "bili-media:\(path)" : url.absoluteString
    }
    func data(url: URL, range: HTTPByteRange) -> Data? {
        let authorization=ReferenceStandbyNetworkAuthorization.current
        guard authorization?() != false else{return nil}
        let mHash = mediaHash(for: url)
        let rawHash = Self.stableCacheHash(url.absoluteString)
        let storageKey = "\(mHash)-\(range.start)-\(range.endInclusive)"
        let now = CFAbsoluteTimeGetCurrent()
        if let hot = hotMemoryEntries.value(forKey: storageKey) {
            hotMemoryHits += 1
            return authorization?() != false ? hot.data:nil
        }
        if let hotSubrange = containingHotMemoryData(url: url, range: range, now: now) {
            hotMemoryHits += 1
            return authorization?() != false ? hotSubrange:nil
        }
        let fileURL = cacheFileURL(forStorageKey: storageKey)
        let fileName = fileURL.lastPathComponent
        let diskCheck: (indexed: Bool, found: Bool, invalidated: Bool, writeGeneration: UInt64) =
            diskIndexLock.withLock { state in
                if let meta = state.files[fileName] {
                    state.files[fileName]?.lastAccess = now
                    return (state.isIndexed, true, false, meta.writeGeneration)
                }
                let isInvalidated = state.globalEpoch > 0
                    || (state.invalidatedGenerationByHash[mHash] ?? 0) > 0
                    || (state.invalidatedGenerationByHash[rawHash] ?? 0) > 0
                return (state.isIndexed, false, isInvalidated, 0)
            }
        if diskCheck.found
            || (!diskCheck.indexed && !diskCheck.invalidated && fileManager.fileExists(atPath: fileURL.path))
        {
            if let mapped = try? Data(contentsOf: fileURL, options: .mappedIfSafe), !mapped.isEmpty {
                if Int64(mapped.count) == range.length {
                    storeInHotMemory(mapped, storageKey: storageKey, mediaHash: mHash, range: range, now: now)
                    return authorization?() != false ? mapped:nil
                } else {
                    let removedGen = diskCheck.writeGeneration
                    diskIndexLock.withLock { state in
                        if let existing = state.files[fileName], existing.writeGeneration <= removedGen {
                            state.files.removeValue(forKey: fileName)
                            state.totalBytes = max(0, state.totalBytes - existing.bytes)
                        }
                    }
                    pruneIndexedRanges(forRemovedWriteGenerations: [fileURL.path: removedGen])
                    let lock = diskIndexLock
                    diskIOQueue.async {
                        let canDelete = lock.withLock { state in
                            guard let current = state.files[fileName] else { return true }
                            return current.writeGeneration <= removedGen
                        }
                        guard canDelete else { return }
                        try? FileManager.default.removeItem(at: fileURL)
                    }
                }
            }
        }
        let contained=containingCachedData(url:url,range:range,now:now)
        return authorization?() != false ? contained:nil
    }
    func cachedOrFetch(url: URL, range: HTTPByteRange, loader: @escaping @Sendable () async throws -> Data) async throws
        -> Data { try await cachedOrFetchWithSource(url: url, range: range, loader: loader).data }
    func cachedOrFetchWithSource(
        url: URL,
        range: HTTPByteRange,
        admission: VideoRangeCacheAdmissionReceipt? = nil,
        allowRevokedScopedRetry:Bool=true,
        loader: @escaping @Sendable () async throws -> Data
    ) async throws -> (data:Data,source:VideoRangeCacheFetchSource,allowsLegacyCachePublication:Bool) {
        let authorization=VideoRangeScopedAuthorization.effective(admission?.networkScope)
        guard authorization?() != false else{throw CancellationError()}
        if let admission, !isAdmissionCurrent(admission, for: url) {
            throw CancellationError()
        }
        #if DEBUG && os(iOS)
            let recoveryContext = RecoveryRangeTaskContext.current
        #endif
        if let cached = data(url: url, range: range) {
            #if DEBUG && os(iOS)
                recoveryContext?.record("rangeTaskCacheHit", url: url, range: range)
            #endif
            guard authorization?() != false else{throw CancellationError()}
            return (cached,.cache,authorization==nil)
        }
        try Task.checkCancellation()
        let capturedGlobalEpoch = cacheEpoch
        let capturedMediaGeneration = currentInvalidationGeneration(for: url)
        let key = pendingKey(url: url, range: range)
        if let pendingFetch = pendingFetches[key], let lease = pendingFetch.joinLease(authorization:authorization) {
            #if DEBUG
            scopedPendingJoinHook?()
            #endif
            #if DEBUG && os(iOS)
                recoveryContext?.record("rangeTaskJoined", owner: recoveryTaskOwners[key], url: url, range: range,
                    fields: ["joinKind": "exact"])
            #endif
            do {
                let data=try await lease.value
                try await validatePostAwaitBufferedLease(globalEpoch:capturedGlobalEpoch,mediaGeneration:capturedMediaGeneration,
                    url:url,admission:admission)
                guard !lease.hasRevokedScopedProducer else{throw CancellationError()}
                return (data,.pending,authorization==nil && !lease.isScopedProducer)
            }catch{
                // A now-retired scoped producer must not make a current
                // confirmed consumer fail. Only retry once after that exact
                // shared lease resolves; existing valid producers still join.
                guard allowRevokedScopedRetry,lease.hasRevokedScopedProducer else{throw error}
                try Task.checkCancellation();try ReferenceStandbyNetworkAuthorization.check()
                try await validatePostAwaitBufferedLease(globalEpoch:capturedGlobalEpoch,mediaGeneration:capturedMediaGeneration,
                    url:url,admission:admission)
                return try await cachedOrFetchWithSource(url:url,range:range,admission:admission,
                    allowRevokedScopedRetry:false,loader:loader)
            }
        }
        if let pendingLease = containingPendingFetch(url:url,range:range,authorization:authorization) {
            do {
                let data=try await pendingLease.value
                try await validatePostAwaitBufferedLease(globalEpoch:capturedGlobalEpoch,mediaGeneration:capturedMediaGeneration,
                    url:url,admission:admission)
                guard !pendingLease.hasRevokedScopedProducer else{throw CancellationError()}
                return (data,.pending,authorization==nil && !pendingLease.isScopedProducer)
            }catch{
                // A now-retired scoped producer must not make a current
                // confirmed consumer fail. Only retry once after that exact
                // shared lease resolves; existing valid producers still join.
                guard allowRevokedScopedRetry,pendingLease.hasRevokedScopedProducer else{throw error}
                try Task.checkCancellation();try ReferenceStandbyNetworkAuthorization.check()
                try await validatePostAwaitBufferedLease(globalEpoch:capturedGlobalEpoch,mediaGeneration:capturedMediaGeneration,
                    url:url,admission:admission)
                return try await cachedOrFetchWithSource(url:url,range:range,admission:admission,
                    allowRevokedScopedRetry:false,loader:loader)
            }
        }
        let pendingFetch = VideoRangeSharedFetch(networkAuthorization:authorization)
        let lease=pendingFetch.makeLease(authorization:authorization)
        #if DEBUG && os(iOS)
            let recoveryOwner = RecoveryRangeTaskOwner(context: recoveryContext)
            recoveryTaskOwners[key] = recoveryOwner
            recoveryContext?.record("rangeTaskCreated", owner: recoveryOwner, url: url, range: range)
        #endif
        pendingFetches[key] = pendingFetch
        indexPendingRange(url: url, range: range, fetch: pendingFetch)
        #if DEBUG && os(iOS)
            let completionContext = recoveryContext
        #endif
        #if DEBUG
            let beforeFinishHook = beforeFinishBufferedFetchHook
        #endif
        pendingFetch.start(loader: loader) { result in
            #if DEBUG
                if let beforeFinishHook {
                    await beforeFinishHook()
                }
            #endif
            #if DEBUG && os(iOS)
                await RecoveryRangeTaskContext.$current.withValue(completionContext) {
                    await self.finishBufferedFetch(
                        pendingFetch, url: url, range: range,
                        globalEpoch: capturedGlobalEpoch, mediaGeneration: capturedMediaGeneration,
                        admission: admission, result: result)
                }
            #else
                await self.finishBufferedFetch(
                    pendingFetch, url: url, range: range,
                    globalEpoch: capturedGlobalEpoch, mediaGeneration: capturedMediaGeneration,
                    admission: admission, result: result)
            #endif
        }
        let data = try await lease.value
        try await validatePostAwaitBufferedLease(
            globalEpoch: capturedGlobalEpoch, mediaGeneration: capturedMediaGeneration,
            url: url, admission: admission)
        guard !lease.hasRevokedScopedProducer,authorization?() != false else{throw CancellationError()}
        return (data,.remote,authorization==nil && !lease.isScopedProducer)
    }
    private func validatePostAwaitBufferedLease(
        globalEpoch: UInt64, mediaGeneration: UInt64,
        url: URL, admission: VideoRangeCacheAdmissionReceipt?
    ) async throws {
        #if DEBUG
            if let afterAwaitHook = afterAwaitBufferedLeaseHook {
                await afterAwaitHook()
            }
        #endif
        try Task.checkCancellation()
        guard ReferenceStandbyNetworkAuthorization.current?() != false,
              isEpochCurrent(globalEpoch: globalEpoch, mediaGeneration: mediaGeneration, url: url) else {
            throw CancellationError()
        }
        if let admission, !isAdmissionCurrent(admission, for: url) {
            throw CancellationError()
        }
    }
    private func finishBufferedFetch(
        _ fetch: VideoRangeSharedFetch, url: URL, range: HTTPByteRange,
        globalEpoch: UInt64, mediaGeneration: UInt64,
        admission: VideoRangeCacheAdmissionReceipt? = nil,
        result: Result<Data, Error>
    ) async {
        let key = pendingKey(url: url, range: range)
        guard pendingFetches[key] === fetch else {
            fetch.cancel()
            return
        }
        #if DEBUG
            if let afterEnterHook = afterEnterFinishBufferedFetchHook {
                await afterEnterHook()
                guard pendingFetches[key] === fetch else {
                    fetch.cancel()
                    return
                }
            }
        #endif
        let admissionCurrent = admission.map { isAdmissionCurrent($0, for: url) } ?? true
        let canPublish = !fetch.isInvalidatedState && !fetch.hasRevokedScopedProducer
            && isEpochCurrent(globalEpoch: globalEpoch, mediaGeneration: mediaGeneration, url: url)
            && admissionCurrent
        let finalResult: Result<Data, Error>
        if canPublish {
            finalResult = fetch.publishCompletionResult(result)
            // Scoped preview/promoted bytes may satisfy authorized current
            // waiters but cannot publish to the old path-alias cache (hot or
            // delayed disk writes). Ordinary nil authorization is unchanged.
            if case .success(let data) = finalResult,!fetch.isScopedProducer,admission?.networkScope==nil {
                store(
                    data, url: url, range: range,
                    expectedGlobalEpoch: globalEpoch, expectedMediaGeneration: mediaGeneration)
            }
        } else {
            fetch.cancel()
            finalResult = .failure(CancellationError())
        }
        #if DEBUG && os(iOS)
            let owner = recoveryTaskOwners.removeValue(forKey: key)
            switch finalResult {
            case .success(let data):
                RecoveryRangeTaskContext.current?.record(
                    "rangeTaskCompleted", owner: owner, url: url, range: range, fields: ["bytes": String(data.count)])
            case .failure(let error):
                RecoveryRangeTaskContext.current?.record(
                    RecoveryTraceDiagnostics.rangeFailureEvent(error) == "rangeCancelled"
                        ? "rangeTaskCancelled" : "rangeTaskFailed", owner: owner, url: url, range: range)
            }
        #endif
        pendingFetches[key] = nil
        removePendingRange(url: url, range: range)
    }
    func reserveExternalFetch(
        url: URL,
        range: HTTPByteRange,
        maxCacheBytes: Int64,
        admission: VideoRangeCacheAdmissionReceipt
    ) throws -> VideoRangeExternalFetchReservation {
        guard isAdmissionCurrent(admission, for:url) else{throw CancellationError()}
        let authorization=VideoRangeScopedAuthorization.effective(admission.networkScope)
        guard authorization?() != false else{throw CancellationError()}
        return reserveExternalFetch(url:url,range:range,maxCacheBytes:maxCacheBytes,authorization:authorization)
    }
    func reserveExternalFetch(url: URL, range: HTTPByteRange, maxCacheBytes: Int64)
        -> VideoRangeExternalFetchReservation {
        reserveExternalFetch(url:url,range:range,maxCacheBytes:maxCacheBytes,
            authorization:ReferenceStandbyNetworkAuthorization.current)
    }
    private func reserveExternalFetch(url:URL,range:HTTPByteRange,maxCacheBytes:Int64,
        authorization:(@Sendable()->Bool)?) -> VideoRangeExternalFetchReservation {
        // The legacy nonthrow overload must also fail closed rather than
        // return an unreserved request that could launch without authority.
        func retired()->VideoRangeExternalFetchReservation {
            let denied=VideoRangeSharedFetch(networkAuthorization:authorization)
            let lease=denied.makeLease(authorization:authorization)
            denied.complete(.failure(CancellationError()))
            return .pending(lease)
        }
        guard authorization?() != false else{return retired()}
        #if DEBUG && os(iOS)
            let recoveryContext = RecoveryRangeTaskContext.current
        #endif
        if let cached = data(url: url, range: range) {
            #if DEBUG && os(iOS)
                recoveryContext?.record("rangeTaskCacheHit", url: url, range: range)
            #endif
            guard authorization?() != false else{return retired()}
            return .cached(cached)
        }
        guard authorization?() != false else{return retired()}
        let key = pendingKey(url: url, range: range)
        if let pendingFetch = pendingFetches[key], let lease = pendingFetch.joinLease(authorization:authorization) {
            #if DEBUG && os(iOS)
                recoveryContext?.record("rangeTaskJoined", owner: recoveryTaskOwners[key], url: url, range: range,
                    fields: ["joinKind": "exact"])
            #endif
            return .pending(lease)
        }
        if let pendingFetch=containingPendingFetch(url:url,range:range,authorization:authorization){return .pending(pendingFetch)}
        guard range.length <= maxCacheBytes else {
            #if DEBUG && os(iOS)
                recoveryContext?.record(
                    "rangeTaskUnreserved", url: url, range: range, fields: ["reason": "rangeExceedsReservationLimit"])
            #endif
            return .unreserved
        }
        let capturedGlobalEpoch = cacheEpoch
        let capturedMediaGeneration = currentInvalidationGeneration(for: url)
        let capturedGeneration = nextGeneration
        let pendingFetch=VideoRangeSharedFetch(hasExternalOwner:true,networkAuthorization:authorization)
        #if DEBUG && os(iOS)
            let recoveryOwner = RecoveryRangeTaskOwner(context: recoveryContext)
            recoveryTaskOwners[key] = recoveryOwner
            recoveryContext?.record("rangeTaskCreated", owner: recoveryOwner, url: url, range: range)
        #endif
        pendingFetches[key] = pendingFetch
        indexPendingRange(url: url, range: range, fetch: pendingFetch)
        return .reserved(
            VideoRangeExternalFetchToken(
                key: key, url: url, range: range, completion: pendingFetch,
                globalEpoch: capturedGlobalEpoch, mediaGeneration: capturedMediaGeneration,
                capturedGeneration: capturedGeneration))
    }
    @discardableResult
    func finishExternalFetch(
        _ token: VideoRangeExternalFetchToken,
        data: Data,
        aliasURL: URL? = nil,
        aliasAdmission: VideoRangeCacheAdmissionReceipt? = nil
    ) -> Bool {
        completeExternalFetch(
            token, result: .success(data), debugEvent: "rangeTaskCompleted",
            aliasURL: aliasURL, aliasAdmission: aliasAdmission)
    }
    func failExternalFetch(_ token: VideoRangeExternalFetchToken, error: Error) {
        _ = completeExternalFetch(token, result: .failure(error), debugEvent: "rangeTaskFailed")
    }
    private func completeExternalFetch(
        _ token: VideoRangeExternalFetchToken,
        result: Result<Data, Error>,
        debugEvent: String,
        aliasURL: URL? = nil,
        aliasAdmission: VideoRangeCacheAdmissionReceipt? = nil
    ) -> Bool {
        guard pendingFetches[token.key] === token.completion else {
            token.completion.cancel()
            return false
        }
        let nominalValid = !token.completion.isInvalidatedState && !token.completion.hasRevokedScopedProducer
            && ReferenceStandbyNetworkAuthorization.current?() != false
            && isEpochCurrent(
                globalEpoch: token.globalEpoch, mediaGeneration: token.mediaGeneration, url: token.url)
        let responderValid: Bool
        let admissionValid: Bool
        if case .success = result {
            if let aliasURL {
                responderValid = token.globalEpoch == cacheEpoch
                    && currentInvalidationGeneration(for: aliasURL) <= token.capturedGeneration
            } else {
                responderValid = true
            }
            if let aliasAdmission {
                let actualURL = aliasURL ?? token.url
                admissionValid = isAdmissionCurrent(aliasAdmission, for: actualURL)
                    && isAdmissionCurrent(aliasAdmission, for: token.url)
            } else {
                admissionValid = true
            }
        } else {
            responderValid = true
            admissionValid = true
        }
        guard nominalValid && responderValid && admissionValid else {
            #if DEBUG && os(iOS)
                RecoveryRangeTaskContext.current?.record("rangeTaskCancelled",
                    owner: recoveryTaskOwners.removeValue(forKey: token.key), url: token.url, range: token.range)
            #endif
            token.completion.cancel()
            pendingFetches[token.key] = nil
            removePendingRange(url: token.url, range: token.range)
            return false
        }
        let accepted=token.completion.publishCompletionResult(result)
        #if DEBUG && os(iOS)
            let event:String
            switch accepted {
            case .success:event=debugEvent
            case .failure(let error):
                event=RecoveryTraceDiagnostics.rangeFailureEvent(error)=="rangeCancelled" ? "rangeTaskCancelled":"rangeTaskFailed"
            }
            RecoveryRangeTaskContext.current?.record(event,
                owner:recoveryTaskOwners.removeValue(forKey:token.key),url:token.url,range:token.range)
        #endif
        pendingFetches[token.key] = nil
        removePendingRange(url: token.url, range: token.range)
        guard case .success(let data)=accepted else{
            if case .success=result{return false}
            return !token.completion.hasRevokedScopedProducer && ReferenceStandbyNetworkAuthorization.current?() != false
        }
        guard !token.completion.hasRevokedScopedProducer,
              ReferenceStandbyNetworkAuthorization.current?() != false,
              aliasAdmission.map({isAdmissionCurrent($0,for:aliasURL ?? token.url)}) != false else{return false}
        // No scoped producer may add globally path-aliased memory/disk bytes.
        // Completing its live waiters is successful without a persistent store.
        if token.completion.isScopedProducer || aliasAdmission?.networkScope != nil ||
            ReferenceStandbyNetworkAuthorization.current != nil{return true}
        let storedPrimary = store(
            data, url: token.url, range: token.range,
            expectedGlobalEpoch: token.globalEpoch, expectedMediaGeneration: token.mediaGeneration)
        guard storedPrimary else { return false }
        if let aliasURL, aliasURL != token.url {
            let primaryMediaHash = mediaHash(for: token.url)
            let aliasMediaHash = mediaHash(for: aliasURL)
            if aliasMediaHash != primaryMediaHash {
                if let aliasAdmission {
                    _ = store(data, url: aliasURL, range: token.range, admission: aliasAdmission)
                } else {
                    _ = store(
                        data, url: aliasURL, range: token.range,
                        expectedGlobalEpoch: token.globalEpoch,
                        expectedMediaGeneration: currentInvalidationGeneration(for: aliasURL))
                }
            }
        }
        return true
    }
    func captureAdmissionReceipt(for url: URL) -> VideoRangeCacheAdmissionReceipt {
        captureAdmissionReceipt(for: [url])
    }
    func captureAdmissionReceipt(for urls: [URL]) -> VideoRangeCacheAdmissionReceipt {
        var generations: [String: UInt64] = [:]
        generations.reserveCapacity(urls.count * 2)
        for url in urls {
            let mHash = mediaHash(for: url)
            let rawHash = Self.stableCacheHash(url.absoluteString)
            generations[mHash] = invalidatedGenerationByHash[mHash] ?? 0
            generations[rawHash] = invalidatedGenerationByHash[rawHash] ?? 0
        }
        return VideoRangeCacheAdmissionReceipt(
            globalEpoch: cacheEpoch,
            capturedGeneration:nextGeneration,mediaGenerationByHash:generations,
            networkScope:ReferenceStandbyNetworkAuthorization.current.map{VideoRangeScopedAuthorization(authorization:$0)})
    }
    @discardableResult
    func store(
        _ data: Data,
        url: URL,
        range: HTTPByteRange,
        admission: VideoRangeCacheAdmissionReceipt
    ) -> Bool {
        guard isAdmissionCurrent(admission,for:url),admission.networkScope==nil,
              ReferenceStandbyNetworkAuthorization.current==nil else{return false}
        return commitStore(data, url: url, range: range, expectedGlobalEpoch: admission.globalEpoch)
    }
    func store(_ data: Data, url: URL, range: HTTPByteRange) {
        _ = store(
            data, url: url, range: range,
            expectedGlobalEpoch: cacheEpoch,
            expectedMediaGeneration: currentInvalidationGeneration(for: url))
    }
    @discardableResult
    private func store(
        _ data: Data, url: URL, range: HTTPByteRange,
        expectedGlobalEpoch: UInt64, expectedMediaGeneration: UInt64
    ) -> Bool {
        guard isEpochCurrent(
            globalEpoch: expectedGlobalEpoch, mediaGeneration: expectedMediaGeneration, url: url)
        else { return false }
        return commitStore(data, url: url, range: range, expectedGlobalEpoch: expectedGlobalEpoch)
    }
    @discardableResult
    private func commitStore(
        _ data: Data, url: URL, range: HTTPByteRange, expectedGlobalEpoch: UInt64
    ) -> Bool {
        guard ReferenceStandbyNetworkAuthorization.current==nil,
              !data.isEmpty,Int64(data.count)==range.length else{return false}
        guard expectedGlobalEpoch == cacheEpoch else { return false }
        let now = CFAbsoluteTimeGetCurrent()
        let mHash = mediaHash(for: url)
        let rawHash = Self.stableCacheHash(url.absoluteString)
        nextGeneration &+= 1
        let writeGeneration = nextGeneration
        let capturedGlobalEpoch = expectedGlobalEpoch
        let storageKey = "\(mHash)-\(range.start)-\(range.endInclusive)"
        let fileURL = cacheFileURL(forStorageKey: storageKey)
        storeInHotMemory(data, storageKey: storageKey, mediaHash: mHash, range: range, now: now)
        indexCachedRange(mediaHash: mHash, range: range, fileURL: fileURL, writeGeneration: writeGeneration)
        let rootURL = rootURL
        let lock = diskIndexLock
        let preparedDirectoryLock = hasPreparedDirectory
        let fileName = fileURL.lastPathComponent
        let byteCount = Int64(data.count)
        diskIOQueue.async {
            let stillValidBeforeWrite = lock.withLock { state in
                Self.isWriteGenerationValid(
                    state: state,
                    globalEpoch: capturedGlobalEpoch,
                    writeGeneration: writeGeneration,
                    mediaHash: mHash,
                    rawHash: rawHash)
            }
            guard stillValidBeforeWrite else { return }
            do {
                if !preparedDirectoryLock.withLock({ $0 }) {
                    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
                    Self.markExcludedFromBackup(rootURL)
                    preparedDirectoryLock.withLock { $0 = true }
                }
                try data.write(to: fileURL, options: .atomic)
                let committed = lock.withLock { state -> Bool in
                    guard Self.isWriteGenerationValid(
                        state: state,
                        globalEpoch: capturedGlobalEpoch,
                        writeGeneration: writeGeneration,
                        mediaHash: mHash,
                        rawHash: rawHash)
                    else { return false }
                    if let prev = state.files[fileName] { state.totalBytes = max(0, state.totalBytes - prev.bytes) }
                    state.files[fileName] = DiskFileMeta(
                        url: fileURL, bytes: byteCount, lastAccess: now, writeGeneration: writeGeneration)
                    state.totalBytes += byteCount
                    return true
                }
                if !committed {
                    let canCleanup = lock.withLock { state in
                        guard let current = state.files[fileName] else { return true }
                        return current.writeGeneration <= writeGeneration
                    }
                    if canCleanup {
                        try? FileManager.default.removeItem(at: fileURL)
                    }
                }
            } catch {
                preparedDirectoryLock.withLock { $0 = false }
            }
        }
        scheduleTrimIfNeeded()
#if os(iOS)
        ResourceCacheAutoTrim.schedule()
#endif
        return true
    }
    func clearHotMemoryCache() {
        hotMemoryEntries.removeAll(keepingCapacity: false)
        hotMemoryKeysByMediaHash.removeAll(keepingCapacity: false)
        hotMemoryBytes = 0
    }
    func hotMemoryStatistics() -> (entryCount: Int, bytes: Int, hits: Int) {
        (hotMemoryEntries.count, hotMemoryBytes, hotMemoryHits)
    }
    func waitForPendingDiskWrites() async {
        await withCheckedContinuation { continuation in diskIOQueue.async { continuation.resume() } }
    }
    #if DEBUG
        func _enqueueDiskIOForTesting(_ work: @escaping @Sendable () -> Void) {
            diskIOQueue.async(execute: work)
        }
        func _setBeforeFinishBufferedFetchHookForTesting(_ hook: (@Sendable () async -> Void)?) {
            beforeFinishBufferedFetchHook = hook
        }
        func _setAfterEnterFinishBufferedFetchHookForTesting(_ hook: (@Sendable () async -> Void)?) {
            afterEnterFinishBufferedFetchHook = hook
        }
        func _setAfterAwaitBufferedLeaseHookForTesting(_ hook: (@Sendable () async -> Void)?) {
            afterAwaitBufferedLeaseHook = hook
        }
    #endif
    func statistics() -> VideoRangeCacheStatistics {
        let snapshot = diskIndexLock.withLock { ($0.files.count, $0.totalBytes, $0.isIndexed) }
        if snapshot.2 {
            return VideoRangeCacheStatistics(
                entryCount: max(snapshot.0, hotMemoryEntries.count),
                estimatedBytes: Int(min(Int64(Int.max), snapshot.1)),
                byteCapacity: Int(min(Int64(Int.max), maxCacheBytes)))
        }
        let entries = cacheEntries()
        let totalSize = entries.reduce(Int64(0)) { $0 + $1.size }
        return VideoRangeCacheStatistics(entryCount: max(entries.count, hotMemoryEntries.count),
            estimatedBytes: Int(min(Int64(Int.max), totalSize)), byteCapacity: Int(min(Int64(Int.max), maxCacheBytes)))
    }
    func clear() {
        trimTask?.cancel()
        trimTask = nil
        cacheEpoch &+= 1
        nextGeneration &+= 1
        let clearedGlobalEpoch = cacheEpoch
        invalidatedGenerationByHash.removeAll(keepingCapacity: true)
        let activeFetches = pendingFetches
        pendingFetches.removeAll(keepingCapacity: false)
        pendingRangesByURLHash.removeAll(keepingCapacity: false)
        #if DEBUG && os(iOS)
            recoveryTaskOwners.removeAll(keepingCapacity: false)
        #endif
        for fetch in activeFetches.values {
            fetch.cancel()
        }
        clearHotMemoryCache()
        cachedRangesByURLHash.removeAll(keepingCapacity: true)
        storeCountSinceTrim = 0
        let rootURL = rootURL
        let lock = diskIndexLock
        let preparedDirectoryLock = hasPreparedDirectory
        lock.withLock { state in
            state.files.removeAll()
            state.totalBytes = 0
            state.globalEpoch = clearedGlobalEpoch
            state.invalidatedGenerationByHash.removeAll()
            state.isIndexed = true
        }
        diskIOQueue.sync {
            try? FileManager.default.removeItem(at: rootURL)
            preparedDirectoryLock.withLock { $0 = false }
            lock.withLock { state in
                guard state.globalEpoch == clearedGlobalEpoch else { return }
                state.files.removeAll()
                state.totalBytes = 0
                state.invalidatedGenerationByHash.removeAll()
                state.isIndexed = true
            }
        }
    }
    func invalidate(urls: Set<String>) {
        guard !urls.isEmpty else { return }
        trimTask?.cancel()
        trimTask = nil
        nextGeneration &+= 1
        let invalidationGeneration = nextGeneration
        let capturedGlobalEpoch = cacheEpoch
        var mediaHashesToPurge = Set<String>()
        for urlString in urls {
            guard let url = URL(string: urlString) else { continue }
            let mHash = mediaHash(for: url)
            let rawHash = Self.stableCacheHash(url.absoluteString)
            for hash in Set([mHash, rawHash]) {
                invalidatedGenerationByHash[hash] = invalidationGeneration
                for pendingEntry in pendingRangesByURLHash.removeValue(forKey: hash) ?? [] {
                    let key = "\(hash)-\(pendingEntry.range.start)-\(pendingEntry.range.endInclusive)"
                    #if DEBUG && os(iOS)
                        recoveryTaskOwners[key] = nil
                    #endif
                    pendingFetches[key]?.cancel()
                    pendingFetches[key] = nil
                }
            }
            mediaHashesToPurge.insert(mHash)
            mediaHashesToPurge.insert(rawHash)
            for hash in Set([mHash, rawHash]) {
                if let hotKeys = hotMemoryKeysByMediaHash.removeValue(forKey: hash) {
                    for hotKey in hotKeys {
                        if let removed = hotMemoryEntries.removeValue(forKey: hotKey) {
                            hotMemoryBytes = max(0, hotMemoryBytes - removed.data.count)
                        }
                    }
                }
                cachedRangesByURLHash.removeValue(forKey: hash)
            }
        }
        guard !mediaHashesToPurge.isEmpty else { return }
        let hashesToPurge = mediaHashesToPurge
        let rootURL = rootURL
        let lock = diskIndexLock
        let prefixes = hashesToPurge.map { "\($0)-" }
        // Synchronously fence and prune diskIndexLock BEFORE returning so an immediate
        // data(url:range:) call cannot read back a still-unlinked disk file into memory.
        let (syncRemovedMetas, wasIndexed): ([DiskFileMeta], Bool) = lock.withLock { state in
            for hash in hashesToPurge {
                state.invalidatedGenerationByHash[hash] = max(
                    state.invalidatedGenerationByHash[hash] ?? 0, invalidationGeneration)
            }
            let names = state.files.keys.filter { name in prefixes.contains { name.hasPrefix($0) } }
            var metas: [DiskFileMeta] = []
            metas.reserveCapacity(names.count)
            for name in names {
                if let meta = state.files[name], meta.writeGeneration <= invalidationGeneration {
                    state.files.removeValue(forKey: name)
                    state.totalBytes = max(0, state.totalBytes - meta.bytes)
                    metas.append(meta)
                }
            }
            return (metas, state.isIndexed)
        }
        // Perform filesystem unlink on serial diskIOQueue; guard each unlink by epoch/generation
        // so a newer post-invalidation store() is never removed by an earlier async unlink.
        diskIOQueue.async {
            let lateRemovedMetas: [DiskFileMeta] = lock.withLock { state in
                guard state.globalEpoch == capturedGlobalEpoch else { return [] }
                let names = state.files.keys.filter { name in prefixes.contains { name.hasPrefix($0) } }
                var metas: [DiskFileMeta] = []
                for name in names {
                    if let meta = state.files[name], meta.writeGeneration <= invalidationGeneration {
                        state.files.removeValue(forKey: name)
                        state.totalBytes = max(0, state.totalBytes - meta.bytes)
                        metas.append(meta)
                    }
                }
                return metas
            }
            var urlsToRemoveByName: [String: URL] = [:]
            for meta in syncRemovedMetas { urlsToRemoveByName[meta.url.lastPathComponent] = meta.url }
            for meta in lateRemovedMetas { urlsToRemoveByName[meta.url.lastPathComponent] = meta.url }
            if !wasIndexed,
                let allFiles = try? FileManager.default.contentsOfDirectory(
                    at: rootURL, includingPropertiesForKeys: nil)
            {
                for fileURL in allFiles where prefixes.contains(where: { fileURL.lastPathComponent.hasPrefix($0) }) {
                    urlsToRemoveByName[fileURL.lastPathComponent] = fileURL
                }
            }
            for (fileName, fileURL) in urlsToRemoveByName {
                let shouldDelete = lock.withLock { state in
                    guard state.globalEpoch == capturedGlobalEpoch else { return false }
                    if let current = state.files[fileName], current.writeGeneration > invalidationGeneration {
                        return false
                    }
                    return true
                }
                if shouldDelete {
                    try? FileManager.default.removeItem(at: fileURL)
                }
            }
        }
    }
    func trim(to targetBytes: Int64) { trimCache(to: max(0, targetBytes)) }
    private func storeInHotMemory(
        _ data: Data, storageKey: String, mediaHash: String, range: HTTPByteRange, now: TimeInterval
    ) {
        let constrained = PlaybackEnvironment.current.isLowPowerModeEnabled
            || PlaybackEnvironment.current.isThermallyConstrained
        let budgetBytes = constrained ? 16 * 1024 * 1024 : maxHotMemoryBytes
        let budgetEntries = constrained ? 96 : maxHotMemoryEntries
        guard data.count <= maxSingleHotMemoryEntryBytes, data.count <= budgetBytes else { return }
        if let existing = hotMemoryEntries.removeValue(forKey: storageKey) {
            hotMemoryBytes = max(0, hotMemoryBytes - existing.data.count)
        }
        hotMemoryEntries.setValue(
            HotMemoryEntry(range: range, mediaHash: mediaHash, data: data), forKey: storageKey)
        hotMemoryKeysByMediaHash[mediaHash, default: []].insert(storageKey)
        hotMemoryBytes += data.count
        while (hotMemoryEntries.count > budgetEntries || hotMemoryBytes > budgetBytes),
            let oldestKey = hotMemoryEntries.oldestKey, oldestKey != storageKey,
            let removed = hotMemoryEntries.removeOldest()?.value
        {
            hotMemoryBytes = max(0, hotMemoryBytes - removed.data.count)
            hotMemoryKeysByMediaHash[removed.mediaHash]?.remove(oldestKey)
            if hotMemoryKeysByMediaHash[removed.mediaHash]?.isEmpty == true {
                hotMemoryKeysByMediaHash[removed.mediaHash] = nil
            }
        }
    }
    private func containingHotMemoryData(url: URL, range: HTTPByteRange, now: TimeInterval) -> Data? {
        guard range.length > 0, let keys = hotMemoryKeysByMediaHash[mediaHash(for: url)], !keys.isEmpty else {
            return nil
        }
        var candidateKey: String?
        var candidateLength: Int64 = .max
        for key in keys {
            guard let entry = hotMemoryEntries.peek(key),
                entry.range.start <= range.start && entry.range.endInclusive >= range.endInclusive,
                entry.range.length < candidateLength
            else { continue }
            candidateLength = entry.range.length
            candidateKey = key
        }
        guard let candidateKey, let entry = hotMemoryEntries.peek(candidateKey),
            let lowerBound = Int(exactly: range.start - entry.range.start),
            let length = Int(exactly: range.length), length > 0,
            lowerBound >= 0, lowerBound + length <= entry.data.count
        else { return nil }
        hotMemoryEntries.touch(candidateKey)
        return entry.data.subdata(in: lowerBound..<(lowerBound + length))
    }
    private func containingCachedData(url: URL, range: HTTPByteRange, now: TimeInterval) -> Data? {
        let mHash = mediaHash(for: url)
        let rawHash = Self.stableCacheHash(url.absoluteString)
        guard range.length > 0,
            let length = Int(exactly: range.length),
            let entries = cachedRangesByURLHash[mHash], !entries.isEmpty
        else { return nil }
        var skippedIndices: Set<Int>?
        while true {
            var bestIndex: Int?
            var bestLength: Int64 = .max
            for idx in entries.indices {
                if let skippedIndices, skippedIndices.contains(idx) { continue }
                let candidateRange = entries[idx].range
                if candidateRange.start <= range.start && candidateRange.endInclusive >= range.endInclusive,
                    candidateRange.length < bestLength
                {
                    bestLength = candidateRange.length
                    bestIndex = idx
                }
            }
            guard let candidateIndex = bestIndex else { return nil }
            let candidate = entries[candidateIndex]
            let fileName = candidate.fileURL.lastPathComponent
            let diskEntryValid = diskIndexLock.withLock { state -> Bool in
                guard let meta = state.files[fileName],
                    meta.writeGeneration >= candidate.writeGeneration,
                    meta.writeGeneration > (state.invalidatedGenerationByHash[mHash] ?? 0),
                    meta.writeGeneration > (state.invalidatedGenerationByHash[rawHash] ?? 0)
                else { return false }
                state.files[fileName]?.lastAccess = now
                return true
            }
            guard diskEntryValid,
                let lowerBound = Int(exactly: range.start - candidate.range.start),
                lowerBound >= 0,
                let cachedData = try? Data(contentsOf: candidate.fileURL, options: .mappedIfSafe),
                lowerBound + length <= cachedData.count
            else {
                if skippedIndices == nil { skippedIndices = [candidateIndex] }
                else { skippedIndices?.insert(candidateIndex) }
                continue
            }
            SharedRelayMetrics.logger.info(
                "videoRangeCacheSubrangeHit bytes=\(length, privacy: .public) sourceBytes=\(cachedData.count, privacy: .public)"
            )
            let sliceStart = cachedData.startIndex + lowerBound
            return cachedData.subdata(in: sliceStart..<(sliceStart + length))
        }
    }
    private func containingPendingFetch(url:URL,range:HTTPByteRange,
        authorization:(@Sendable()->Bool)?=ReferenceStandbyNetworkAuthorization.current) -> VideoRangeFetchLease? {
        guard range.length > 0,
            let entries = pendingRangesByURLHash[mediaHash(for: url)], !entries.isEmpty,
            let candidate = entries.filter({
                $0.fetch.isJoinable && $0.range.start <= range.start && $0.range.endInclusive >= range.endInclusive
            }).min(by: { $0.range.length < $1.range.length }),
            let offset = Int(exactly: range.start - candidate.range.start), let length = Int(exactly: range.length)
        else { return nil }
        #if DEBUG && os(iOS)
            RecoveryRangeTaskContext.current?.record(
                "rangeTaskJoined", owner: recoveryTaskOwners[pendingKey(url: url, range: candidate.range)], url: url,
                range: range, fields: [
                    "joinKind": "containing", "ownerRangeStart": String(candidate.range.start),
                    "ownerRangeLength": String(candidate.range.length), ])
        #endif
        return candidate.fetch.joinLease(offset:offset,length:length,authorization:authorization)
    }
    private func indexCachedRange(
        mediaHash: String, range: HTTPByteRange, fileURL: URL, writeGeneration: UInt64
    ) {
        var entries = cachedRangesByURLHash[mediaHash] ?? []
        if let existingIndex = entries.firstIndex(where: { $0.range == range }) {
            entries[existingIndex] = CachedRangeEntry(
                range: range, fileURL: fileURL, writeGeneration: writeGeneration)
            cachedRangesByURLHash[mediaHash] = entries
            return
        }
        entries.append(CachedRangeEntry(range: range, fileURL: fileURL, writeGeneration: writeGeneration))
        while entries.count > 128 {
            if let nonInitIndex = entries.firstIndex(where: { $0.range.start > 0 }) {
                entries.remove(at: nonInitIndex)
            } else {
                entries.removeFirst()
            }
        }
        cachedRangesByURLHash[mediaHash] = entries
    }
    private func indexPendingRange(url: URL, range: HTTPByteRange, fetch: VideoRangeSharedFetch) {
        let urlHash = mediaHash(for: url)
        var entries = pendingRangesByURLHash[urlHash] ?? []
        entries.removeAll { $0.range == range }
        entries.append(PendingRangeEntry(range: range, fetch: fetch))
        pendingRangesByURLHash[urlHash] = entries
    }
    private func removePendingRange(url: URL, range: HTTPByteRange) {
        let urlHash = mediaHash(for: url)
        guard var entries = pendingRangesByURLHash[urlHash] else { return }
        entries.removeAll { $0.range == range }
        pendingRangesByURLHash[urlHash] = entries.isEmpty ? nil : entries
    }
    private func scheduleTrimIfNeeded() {
        storeCountSinceTrim += 1
        let currentDiskBytes = diskIndexLock.withLock(\.totalBytes)
        guard trimTask == nil,
            storeCountSinceTrim >= 32 || currentDiskBytes > maxCacheBytes + 64 * 1024 * 1024
        else { return }
        trimTask = Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            await self.trimCacheAsync(to: self.maxCacheBytes)
            self.trimTask = nil
        }
    }
    private func cacheFileURL(forStorageKey key: String) -> URL {
        rootURL.appendingPathComponent("\(key).bin")
    }
    private func mediaHash(for url: URL) -> String {
        Self.stableCacheHash(Self.canonicalMediaIdentity(for: url))
    }
    private func mediaCacheKey(url: URL, range: HTTPByteRange) -> String {
        "\(mediaHash(for: url))-\(range.start)-\(range.endInclusive)"
    }
    private func pendingKey(url: URL, range: HTTPByteRange) -> String {
        "\(mediaHash(for: url))-\(range.start)-\(range.endInclusive)"
    }
    private nonisolated static func stableCacheHash(_ string: String) -> String {
        let digest = SHA256.hash(data: Data(string.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
    private nonisolated static func markExcludedFromBackup(_ url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }
    private func currentInvalidationGeneration(for url: URL) -> UInt64 {
        let mHash = mediaHash(for: url)
        let rawHash = Self.stableCacheHash(url.absoluteString)
        return max(invalidatedGenerationByHash[mHash] ?? 0, invalidatedGenerationByHash[rawHash] ?? 0)
    }
    private func isEpochCurrent(globalEpoch: UInt64, mediaGeneration: UInt64, url: URL) -> Bool {
        globalEpoch == cacheEpoch && mediaGeneration >= currentInvalidationGeneration(for: url)
    }
    func isAdmissionCurrent(_ admission: VideoRangeCacheAdmissionReceipt, for url: URL) -> Bool {
        guard admission.globalEpoch==cacheEpoch,admission.networkScope?.authorization() != false,
              ReferenceStandbyNetworkAuthorization.current?() != false else{return false}
        for (hash, capturedHashGeneration) in admission.mediaGenerationByHash {
            if (invalidatedGenerationByHash[hash] ?? 0) > capturedHashGeneration {
                return false
            }
        }
        let mHash = mediaHash(for: url)
        let rawHash = Self.stableCacheHash(url.absoluteString)
        let targetMediaLimit = admission.mediaGenerationByHash[mHash] ?? admission.capturedGeneration
        let targetRawLimit = admission.mediaGenerationByHash[rawHash] ?? admission.capturedGeneration
        return (invalidatedGenerationByHash[mHash] ?? 0) <= targetMediaLimit
            && (invalidatedGenerationByHash[rawHash] ?? 0) <= targetRawLimit
    }
    private nonisolated static func isWriteGenerationValid(
        state: DiskIndexState,
        globalEpoch: UInt64,
        writeGeneration: UInt64,
        mediaHash: String,
        rawHash: String
    ) -> Bool {
        state.globalEpoch == globalEpoch
            && writeGeneration > (state.invalidatedGenerationByHash[mediaHash] ?? 0)
            && writeGeneration > (state.invalidatedGenerationByHash[rawHash] ?? 0)
    }
    private nonisolated static func buildInitialDiskIndex(
        at rootURL: URL,
        into lock: OSAllocatedUnfairLock<DiskIndexState>
    ) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: rootURL, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])
        else {
            lock.withLock { $0.isIndexed = true }
            return
        }
        markExcludedFromBackup(rootURL)
        var loaded: [String: DiskFileMeta] = [:]
        loaded.reserveCapacity(urls.count)
        for url in urls {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let size = Int64(max(values?.fileSize ?? 0, 0))
            let access = values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
            loaded[url.lastPathComponent] = DiskFileMeta(
                url: url, bytes: size, lastAccess: access, writeGeneration: 0)
        }
        let immutableLoaded = loaded
        lock.withLock { state in
            if state.globalEpoch == 0 {
                for (k, v) in immutableLoaded where state.files[k] == nil {
                    let hashPrefix = k.split(separator: "-", maxSplits: 1).first.map(String.init)
                    if let hashPrefix, (state.invalidatedGenerationByHash[hashPrefix] ?? 0) > 0 {
                        continue
                    }
                    state.files[k] = v
                    state.totalBytes += v.bytes
                }
            }
            state.isIndexed = true
        }
    }
    private func pruneIndexedRanges(forRemovedWriteGenerations removedGenerations: [String: UInt64]) {
        guard !removedGenerations.isEmpty else { return }
        for key in Array(cachedRangesByURLHash.keys) {
            guard var entries = cachedRangesByURLHash[key] else { continue }
            entries.removeAll { entry in
                guard let removedGeneration = removedGenerations[entry.fileURL.path] else { return false }
                return entry.writeGeneration <= removedGeneration
            }
            cachedRangesByURLHash[key] = entries.isEmpty ? nil : entries
        }
    }
    private func trimCacheAsync(to targetBytes: Int64) async {
        storeCountSinceTrim = 0
        let lock = diskIndexLock
        let target = max(0, targetBytes)
        let queue = diskIOQueue
        let removedGenerations: [String: UInt64] = await withCheckedContinuation { continuation in
            queue.async {
                let victims: [DiskFileMeta] = lock.withLock { state in
                    guard state.totalBytes > target else { return [] }
                    var remaining = state.totalBytes
                    var removed: [DiskFileMeta] = []
                    for (name, meta) in state.files.sorted(by: { $0.value.lastAccess < $1.value.lastAccess }) {
                        guard remaining > target else { break }
                        removed.append(meta)
                        remaining -= meta.bytes
                        state.files.removeValue(forKey: name)
                    }
                    state.totalBytes = max(0, remaining)
                    return removed
                }
                var removedByPath: [String: UInt64] = [:]
                for victim in victims {
                    try? FileManager.default.removeItem(at: victim.url)
                    removedByPath[victim.url.path] = max(
                        removedByPath[victim.url.path] ?? 0, victim.writeGeneration)
                }
                continuation.resume(returning: removedByPath)
            }
        }
        pruneIndexedRanges(forRemovedWriteGenerations: removedGenerations)
    }
    private func trimCache(to targetBytes: Int64) {
        storeCountSinceTrim = 0
        let lock = diskIndexLock
        let target = max(0, targetBytes)
        let removedGenerations: [String: UInt64] = diskIOQueue.sync {
            let victims: [DiskFileMeta] = lock.withLock { state in
                guard state.totalBytes > target else { return [] }
                var remaining = state.totalBytes
                var removed: [DiskFileMeta] = []
                for (name, meta) in state.files.sorted(by: { $0.value.lastAccess < $1.value.lastAccess }) {
                    guard remaining > target else { break }
                    removed.append(meta)
                    remaining -= meta.bytes
                    state.files.removeValue(forKey: name)
                }
                state.totalBytes = max(0, remaining)
                return removed
            }
            var removedByPath: [String: UInt64] = [:]
            for victim in victims {
                try? FileManager.default.removeItem(at: victim.url)
                removedByPath[victim.url.path] = max(
                    removedByPath[victim.url.path] ?? 0, victim.writeGeneration)
            }
            return removedByPath
        }
        pruneIndexedRanges(forRemovedWriteGenerations: removedGenerations)
    }
    private func cacheEntries() -> [(url: URL, date: Date, size: Int64)] {
        guard let files = try? fileManager.contentsOfDirectory(
            at: rootURL, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])
        else { return [] }
        return files.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else {
                return nil
            }
            return (url, values.contentModificationDate ?? .distantPast, Int64(values.fileSize ?? 0))
        }
    }
}

nonisolated struct VideoRangeCacheAdmissionReceipt: Sendable, Equatable {
    let globalEpoch: UInt64
    let capturedGeneration: UInt64
    let mediaGenerationByHash: [String: UInt64]
    let networkScope:VideoRangeScopedAuthorization?
    init(globalEpoch:UInt64,capturedGeneration:UInt64,mediaGenerationByHash:[String:UInt64],
        networkScope:VideoRangeScopedAuthorization?=nil) {
        self.globalEpoch=globalEpoch;self.capturedGeneration=capturedGeneration
        self.mediaGenerationByHash=mediaGenerationByHash;self.networkScope=networkScope
    }
}

nonisolated enum VideoRangeExternalFetchReservation: Sendable {
    case cached(Data)
    case pending(VideoRangeFetchLease)
    case reserved(VideoRangeExternalFetchToken)
    case unreserved
}

nonisolated enum VideoRangeCacheFetchSource: Sendable, Equatable {
    case cache, pending, remote
}

nonisolated struct VideoRangeExternalFetchToken: Sendable {
    let key: String
    let url: URL
    let range: HTTPByteRange
    let completion: VideoRangeSharedFetch
    let globalEpoch: UInt64
    let mediaGeneration: UInt64
    let capturedGeneration: UInt64
}
