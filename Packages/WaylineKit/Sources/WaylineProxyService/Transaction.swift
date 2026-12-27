import Foundation
import OSLog

private let events = Logger(subsystem: HelperIdentity.label, category: "proxy-transaction")

private typealias Failure = ProxyTransactionError

private extension ProxyPlan {
    var ports: [(String, Int?)] { [("HTTP", http), ("HTTPS", https), ("SOCKS", socks)] }

    // A host, port and enable flag identify one endpoint. Never combine fields from two owners.
    var groups: [[String]] {
        ports.compactMap { name, port in
            port == nil ? nil : [name + "Enable", name + "Proxy", name + "Port"]
        } + [["ExceptionsList"], ["ExcludeSimpleHostnames"]]
    }

    func target(_ original: ProxySnapshot) throws -> ProxySnapshot {
        var values = original.configuration ?? [:]
        // Enabling a dormant dictionary must not enable a latent PAC or another proxy.
        for key in ProxySnapshot.proxyKeys {
            if let flag = values[key + "Enable"], (flag as? NSNumber)?.intValue != 0 {
                throw Failure.conflict
            }
        }
        for (name, port) in ports {
            guard let port else { continue }
            values[name + "Enable"] = 1
            values[name + "Proxy"] = "127.0.0.1"
            values[name + "Port"] = port
        }
        values["ExceptionsList"] = exceptions
        values["ExcludeSimpleHostnames"] = simple ? 1 : 0
        return ProxySnapshot(present: true, enabled: true, configuration: values)
    }
}

private extension ProxySnapshot {
    func matches(_ other: ProxySnapshot, keys: [String]) -> Bool {
        keys.allSatisfy { key in
            let left = configuration?[key] as? NSObject
            let right = other.configuration?[key] as? NSObject
            return left == right
        }
    }

    func equals(_ other: ProxySnapshot) -> Bool {
        present == other.present && enabled == other.enabled &&
            (configuration as NSDictionary?) == (other.configuration as NSDictionary?)
    }
}

private extension TransactionRecord.Entry {
    func restore(from current: ProxySnapshot, groups: [[String]], conflict: inout Bool) -> ProxySnapshot {
        let owned = confirmed ?? intent
        if current.equals(original) { return original }
        if current.equals(owned) { return original }
        guard current.present else {
            conflict = true
            return current
        }
        var result = current
        var foreign = current.enabled != owned.enabled
        for group in groups {
            if current.matches(owned, keys: group) {
                for key in group { result.configuration?[key] = original.configuration?[key] }
            } else if !current.matches(original, keys: group) {
                foreign = true
            }
        }
        if !foreign && ((result.configuration ?? [:]) as NSDictionary) == ((original.configuration ?? [:]) as NSDictionary) {
            return original
        }
        // Preserve externally added fields, even if this means retaining a newly created protocol.
        conflict = true
        return result
    }
}

public final class ProxyTransaction {
    private let backend: any ProxyBackend
    private let journal: TransactionJournal
    public var pending: Bool { journal.pending }

    public init(backend: any ProxyBackend, directory: URL) {
        self.backend = backend
        journal = TransactionJournal(directory: directory)
    }

    private func locked(_ body: () throws -> Void) throws {
        try backend.lock()
        defer { backend.unlock() }
        try body()
    }

    public func start(_ plan: ProxyPlan, session: UUID) throws {
        try start(plan, session: session, approved: nil)
    }

    func start(_ plan: ProxyPlan, session: UUID, approved: LocalProxyConflict?) throws {
        try plan.validate()
        try journal.exclusive {
            guard !pending else { throw Failure.busy }
            do {
                try locked {
                    let published = try backend.preflight()
                    let ids = try backend.targets(plan)
                    guard !ids.isEmpty else { throw Failure.unavailable }
                    let conflict = ProxySnapshot.hasConflict(published)
                    guard !conflict || ids.count == 1 else { throw Failure.conflict }
                    guard approved == nil || conflict else { throw Failure.changed }
                    var record = TransactionRecord(session: session, plan: plan, services: [:])
                    for id in ids {
                        guard let original = try backend.read(id) else { throw Failure.unavailable }
                        if conflict {
                            guard let candidate = LocalProxyConflict(service: id, saved: original, published: published, plan: plan)
                            else { throw Failure.conflict }
                            guard let approved else { throw candidate }
                            guard approved == candidate else { throw Failure.changed }
                            let disabled = candidate.disabled(original)
                            // A temporary switch restores the original proxy. A confirmed cleanup
                            // must never re-enable the stale endpoint, even after a crash.
                            let restore = candidate.reason == .otherProxy ? original : disabled
                            record.services[id] = .init(original: restore, intent: try plan.target(disabled))
                        } else {
                            record.services[id] = .init(original: original, intent: try plan.target(original))
                        }
                    }
                    try journal.save(record)
                    events.notice("系统代理快照与意图已保存，目标服务数 \(ids.count, privacy: .public)")
                    for id in ids {
                        guard let entry = record.services[id] else { throw Failure.unavailable }
                        try backend.write(entry.intent, service: id)
                    }
                    try backend.commit()
                    events.notice("系统代理变更已提交，正在核验")
                    for (id, entry) in record.services {
                        guard let actual = try backend.read(id), actual.equals(entry.intent) else {
                            throw Failure.changed
                        }
                        record.services[id]?.confirmed = actual
                    }
                    guard try backend.effective(plan) else { throw Failure.unavailable }
                    events.notice("系统代理配置与动态状态核验通过")
                    record.phase = .active
                    try journal.save(record)
                }
            } catch let conflict as LocalProxyConflict {
                // No snapshot has been staged while we wait for explicit consent.
                events.notice("检测到本地代理，等待用户确认")
                throw conflict
            } catch {
                events.error("系统代理接管失败，检查事务是否需要回滚")
                if pending { try restoreLocked() }
                throw error
            }
        }
    }

    public func verify(session: UUID) throws {
        try journal.exclusive {
            let record = try journal.load()
            guard record.session == session, record.phase == .active else { throw Failure.busy }
            try locked {
                for (id, entry) in record.services {
                    guard let actual = try backend.read(id), let expected = entry.confirmed,
                          actual.equals(expected) else { throw Failure.changed }
                }
                func checkTargets() throws {
                    let targets = try backend.targets(record.plan)
                    if targets.isEmpty && record.plan.reapply { throw Failure.offline }
                    guard Set(targets) == Set(record.services.keys) else { throw Failure.targetsChanged }
                }
                try checkTargets()
                guard try backend.effective(record.plan) else {
                    // Publication can span the loss or switch of the primary service.
                    try checkTargets()
                    throw Failure.unavailable
                }
            }
        }
    }

    public func recover() throws {
        try journal.exclusive {
            if pending { try restoreLocked() }
        }
    }

    /// Reopen preferences after failed staging or commit. Changes can be partially durable.
    private func restoreLocked() throws {
        events.notice("开始恢复系统代理")
        var record = try journal.load()
        var conflict = false
        let retry = record.phase == .restoring
        record.phase = .restoring
        try journal.save(record)
        // A failed SC staging operation poisons that preferences session. Recover each
        // service under a fresh lock and retire confirmed entries before trying the next.
        for (id, entry) in record.services {
            do {
                try locked {
                    guard let current = try backend.read(id) else {
                        conflict = true
                        return
                    }
                    var changed = false
                    let next = entry.restore(from: current, groups: record.plan.groups, conflict: &changed)
                    if !current.equals(next) {
                        try backend.write(next, service: id)
                        try backend.commit()
                        guard try backend.read(id)?.equals(next) == true else { throw Failure.recovery }
                    } else if retry && !changed {
                        // A previous process may have died between CommitChanges and ApplyChanges.
                        try backend.commit()
                    }
                    if changed {
                        conflict = true
                    } else if try !backend.restored(record.plan, services: [id]) {
                        throw Failure.recovery
                    }
                }
            } catch {
                events.error("恢复服务失败，保留事务记录")
                continue
            }
            record.services.removeValue(forKey: id)
            try journal.save(record.services.isEmpty ? nil : record)
        }
        guard record.services.isEmpty else { throw Failure.recovery }
        if conflict {
            events.notice("保留外部变更，请核对系统代理")
            throw Failure.changed
        }
        events.notice("系统代理已恢复")
    }
}
