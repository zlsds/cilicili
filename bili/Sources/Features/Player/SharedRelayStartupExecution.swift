import Foundation
import QuartzCore

/// Starts one already-authorized relay on the foreground-demand worker. The caller
/// still validates the current media owner, generation and signed source before use.
nonisolated enum SharedRelayStartupExecution {
    struct Result: Sendable {
        let url: URL?
        let scheduledAt: CFTimeInterval
        let workerDoneAt: CFTimeInterval
        var elapsedMs: Double { (workerDoneAt - scheduledAt) * 1_000 }
    }

    static func launch(
        start: @escaping @Sendable () async throws -> URL,
        stop: @escaping @Sendable () -> Void
    ) -> Task<Result, Never> {
        let scheduledAt = CACurrentMediaTime()
        return Task.detached(priority: .userInitiated) {
            await run(scheduledAt: scheduledAt, start: start, stop: stop)
        }
    }

    /// A suspended start can ignore Swift cancellation. Stop its listener/transport
    /// immediately, and never return a raced success from a cancelled worker.
    static func run(
        scheduledAt: CFTimeInterval, start: @Sendable () async throws -> URL,
        stop: @Sendable () -> Void
    ) async -> Result {
        let url: URL? = await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let url = try await start()
                try Task.checkCancellation()
                return url
            } catch { return nil }
        } onCancel: { stop() }
        return Result(url: url, scheduledAt: scheduledAt, workerDoneAt: CACurrentMediaTime())
    }
}
