import Foundation

/// Bounded, deduplicated work. New visible requests overtake queued background work.
public actor WorkPool<Value: Sendable> {
    private struct Job {
        let id: UUID
        let order: UInt64
        var priority: Int
        var waiters: [UUID: CheckedContinuation<Value, Error>]
        let work: @Sendable () async throws -> Value
        var task: Task<Void, Never>?
    }
    private let limit: Int
    private var jobs: [String: Job] = [:]
    private var active = 0
    private var counter: UInt64 = 0
    public init(limit: Int) { self.limit = max(1, limit) }

    public func value(key: String, priority: Int, work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let ticket = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                if var job = jobs[key] {
                    job.waiters[ticket] = continuation; job.priority = max(job.priority, priority); jobs[key] = job
                } else {
                    counter += 1
                    jobs[key] = Job(id: UUID(), order: counter, priority: priority, waiters: [ticket: continuation], work: work)
                }
                pump()
            }
        } onCancel: { Task { await self.cancel(key: key, ticket: ticket) } }
    }
    private func cancel(key: String, ticket: UUID) {
        guard var job = jobs[key], let waiter = job.waiters.removeValue(forKey: ticket) else { return }
        waiter.resume(throwing: CancellationError())
        if job.waiters.isEmpty { job.task?.cancel(); jobs.removeValue(forKey: key) }
        else { jobs[key] = job }
        pump()
    }
    private func pump() {
        while active < limit {
            guard let pair = jobs.filter({ $0.value.task == nil }).max(by: {
                $0.value.priority == $1.value.priority ? $0.value.order > $1.value.order : $0.value.priority < $1.value.priority
            }) else { return }
            let key = pair.key; var job = pair.value; let id = job.id; let work = job.work
            active += 1
            job.task = Task.detached(priority: job.priority >= 2 ? .userInitiated : .utility) {
                let result: Result<Value, Error>
                do { try Task.checkCancellation(); result = .success(try await work()) }
                catch { result = .failure(error) }
                await self.finish(key: key, id: id, result: result)
            }
            jobs[key] = job
        }
    }
    private func finish(key: String, id: UUID, result: Result<Value, Error>) {
        active -= 1
        if let job = jobs[key], job.id == id {
            jobs.removeValue(forKey: key)
            for waiter in job.waiters.values { waiter.resume(with: result) }
        }
        pump()
    }
}
