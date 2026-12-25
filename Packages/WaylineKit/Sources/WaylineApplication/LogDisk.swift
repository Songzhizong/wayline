import Foundation
import Observation
import os
import WaylineDomain

/// One FIFO for writes, history, retention and deletion. Drain before every ordering boundary.
@MainActor @Observable
public final class LogDisk {
    private let queue = DispatchQueue(label: "Wayline.application-log", qos: .utility)
    private let repository: any AppLogRepository
    public private(set) var issue: String?
    @ObservationIgnored var onStatus: ((ApplicationEvent, AdvancedSettings) -> Void)?
    @ObservationIgnored private var pending = [AppLogRecord]()
    @ObservationIgnored private var preferences = AdvancedSettings()
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var reads = [UUID: Progress]()
    // Count fixed storage and UTF-8 payloads, including submitted batches
    // until the worker finishes, independently of main-actor callback delivery.
    private let outstanding = OSAllocatedUnfairLock(initialState: 0)
    private static let limit = min(16_384 * MemoryLayout<AppLogRecord>.stride, 2 * 1024 * 1024)
    public private(set) var dropped = 0
    @ObservationIgnored private var unreported = 0
    @ObservationIgnored var onOverflow: ((Int) -> Void)?
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var lastDay: Int?
    init(repository: any AppLogRepository) { self.repository = repository }

    func configure(_ value: AdvancedSettings) {
        guard preferences != value else { return }
        drain()
        preferences = value
        failures = 0
        lastDay = nil
        if !value.saveToDisk { generation += 1; issue = nil }
    }

    func maintain(_ preferences: AdvancedSettings, now: Date) {
        guard preferences.saveToDisk, preferences.autoCleanup else { return }
        lastDay = Int(now.timeIntervalSince1970 / 86400)
        submit([], now: now)
    }

    public func checkRetention(now: Date = .now) {
        guard lastDay != Int(now.timeIntervalSince1970 / 86400) else { return }
        maintain(preferences, now: now)
    }

    func write(_ record: AppLogRecord, preferences: AdvancedSettings) {
        configure(preferences)
        let reserve = record.level.rawValue < LogLevel.warning.rawValue ? 512 : 0
        let ceiling = Self.limit - reserve * MemoryLayout<AppLogRecord>.stride
        let bytes = MemoryLayout<AppLogRecord>.stride + record.messageBytes
        guard outstanding.withLock({ count in
            guard count + bytes <= ceiling else { return false }
            count += bytes
            return true
        }) else {
            dropped += 1
            unreported += 1
            return
        }
        lastDay = Int(record.date.timeIntervalSince1970 / 86400)
        pending.append(record)
        if failures == 0 && pending.count >= 256 { drain(); return }
        if timer == nil {
            let delay = failures == 0 ? 50 : min(30_000, 250 << failures)
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                self?.drain()
            }
        }
    }

    private func drain() {
        timer?.cancel()
        timer = nil
        guard let last = pending.last else { return }
        submit(pending, now: last.date)
        pending = []
    }

    private func submit(_ records: [AppLogRecord], now: Date) {
        let size = records.count
        let bytes = records.reduce(size * MemoryLayout<AppLogRecord>.stride) { $0 + $1.messageBytes }
        queue.async { [weak self, repository, preferences, generation, outstanding] in
            let result = Result { try repository.appendLogs(records, preferences: preferences, now: now) }
            outstanding.withLock { $0 -= bytes }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation else { return }
                switch result {
                case .success(let cleaned):
                    if cleaned { onStatus?(.logPruned, preferences) }
                    if size > 0 {
                        failures = 0
                        if unreported > 0 { onOverflow?(unreported); unreported = 0 }
                    }
                    if issue != nil && size > 0 {
                        issue = nil
                        onStatus?(.logRecovered, preferences)
                    }
                case .failure(let error):
                    failures = min(failures + 1, 7)
                    let full = (error as? CocoaError)?.code == .fileWriteOutOfSpace
                    let message = full ? String(localized: "磁盘空间不足或日志已达大小上限，记录仅保留在本次会话。", table: "Logs") :
                        String(localized: "应用日志未能写入磁盘，请检查日志设置和目录权限。", table: "Logs")
                    if issue != message { onStatus?(full ? .logFull : .logWriteFailed, preferences) }
                    issue = message
                }
            }
        }
    }

    @discardableResult public func flush(timeout: TimeInterval = 1.5) -> Bool {
        for read in reads.values { read.cancel() }
        drain()
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        return done.wait(timeout: .now() + timeout) == .success
    }

    public func finish(timeout: TimeInterval = 3) async -> Bool {
        for read in reads.values { read.cancel() }
        drain()
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: done.wait(timeout: .now() + timeout) == .success)
            }
        }
    }

    public func history(before: Date? = nil, limit: Int = 10_000, cursor: LogCursor? = nil) async throws -> AppLogHistory {
        drain()
        let id = UUID(), token = Progress(totalUnitCount: 1)
        reads[id] = token
        defer { reads[id] = nil }
        do {
            let page: AppLogHistory = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    queue.async { [repository] in
                        continuation.resume(with: Result {
                            try repository.history(before: before, limit: limit, cursor: cursor, cancelled: { token.isCancelled })
                        })
                    }
                }
            } onCancel: { token.cancel() }
            try Task.checkCancellation()
            if page.skipped { onStatus?(.logSkipped, preferences) }
            return page
        } catch {
            if !(error is CancellationError) { onStatus?(.logReadFailed, preferences) }
            throw error
        }
    }

    public func clear() async throws {
        for read in reads.values { read.cancel() }
        drain()
        generation += 1
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [repository] in
                    continuation.resume(with: Result { try repository.clearLogs() })
                }
            }
            failures = 0
            issue = nil
            onStatus?(.logCleared, preferences)
        } catch {
            onStatus?(.logClearFailed, preferences)
            throw error
        }
    }
}
