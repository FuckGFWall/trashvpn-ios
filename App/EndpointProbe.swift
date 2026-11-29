import Clash
import Foundation

enum EndpointProbe {
    struct BudgetReached: Error {}
    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    static func run(journal: OptimizationJournal, account: WARPAccount, settings: UserSettings,
                    progress: @escaping @Sendable (PreparationUpdate) async -> Void) async throws -> [ProbeResult] {
        let tier = settings.strength
        let deadline = now + Double(tier.budgetSeconds - (account.kind == .masque ? 1 : 0))
        let platform = CorePlatform(isExtension: false)
        try platform.prepare(family: settings.addressFamily)
        defer { platform.shutdown() }
        try CoreRuntime.setup(isExtension: false, family: settings.addressFamily, mtu: settings.effectiveMTU)
        var state = await journal.snapshot()
        Diagnostics.record("selection protocol=\(account.kind.rawValue) tier=\(tier.rawValue) candidates=\(state.candidates.count) cursor=\(state.cursor) tun=false", process: "probe")
        var waves = 0
        while state.completed.count < tier.desiredResults {
            try Task.checkCancellation()
            let remaining = state.candidates.dropFirst(state.cursor)
            if state.pending.isEmpty && remaining.isEmpty { break }
            do {
                guard now < deadline else { throw BudgetReached() }
                if state.pending.isEmpty || (account.kind != .masque && waves == 1 && !remaining.isEmpty) {
                    let nodes = Array(remaining.prefix(tier.workers))
                    await progress(.progress(.init(stage: .screening, fraction: 0.38 + 0.40 * Double(state.cursor) / Double(state.candidates.count),
                        title: "并发握手筛选", detail: "通过候选节点建立 TLS 连接",
                        substep: state.cursor + nodes.count, substepTotal: state.candidates.count, substepLabel: "候选节点")))
                    let passed = try await withListeners(nodes, account: account, settings: settings, platform: platform, coarse: true) { ports in
                        try await screen(nodes: nodes, ports: ports, timeout: Double(settings.probeTimeout), deadline: deadline)
                    }
                    try Task.checkCancellation()
                    try await journal.advance(waveSize: nodes.count, passed: passed)
                    Diagnostics.record("TLS wave tested=\(nodes.count) passed=\(passed.count)", process: "probe")
                    waves += 1
                } else {
                    let endpoint = state.pending[0]
                    let count = state.completed.count
                    let result = try await withListeners([endpoint], account: account, settings: settings, platform: platform, coarse: false) { ports in
                        try await verify(endpoint: endpoint, tier: tier, configured: Double(settings.probeTimeout), deadline: deadline) { round, timeout in
                            await progress(.progress(.init(stage: .retesting,
                                fraction: 0.55 + 0.39 * (Double(count) + Double(round) / Double(tier.minimumRounds)) / Double(tier.desiredResults),
                                title: "验证 WARP 出口", detail: "\(endpoint.address) · \(count)/\(tier.desiredResults)",
                                substep: round, substepTotal: tier.minimumRounds, substepLabel: "出口验证")))
                            return try await NodeQualityProbe(port: ports[0], handshakeOnly: false).run(timeout: timeout)
                        }
                    }
                    try Task.checkCancellation()
                    try await journal.finish(result)
                    Diagnostics.record("trace \(endpoint.id) verified=\(result?.successes.count ?? 0)/\(tier.minimumRounds)", process: "probe")
                    if let result { await progress(.sample(result)) }
                }
                state = await journal.snapshot()
            } catch is BudgetReached {
                try Task.checkCancellation()
                guard !state.completed.isEmpty else {
                    throw BudgetReached()
                }
                break
            }
        }
        return state.completed
    }

    static func measureLatency(nodes: [WARPEndpoint], account: WARPAccount, settings: UserSettings,
                               started: @escaping @Sendable ([WARPEndpoint]) async -> Void,
                               measured: @escaping @Sendable (WARPEndpoint, Int) async throws -> Void) async throws {
        let platform = CorePlatform(isExtension: false)
        try platform.prepare(family: settings.addressFamily)
        defer { platform.shutdown() }
        try CoreRuntime.setup(isExtension: false, family: settings.addressFamily, mtu: settings.effectiveMTU)
        for offset in stride(from: 0, to: nodes.count, by: 4) {
            try Task.checkCancellation()
            let wave = Array(nodes.dropFirst(offset).prefix(4))
            await started(wave)
            try await withListeners(wave, account: account, settings: settings, platform: platform, coarse: false) { ports in
                try await withThrowingTaskGroup(of: (WARPEndpoint, Int).self) { group in
                    for (endpoint, port) in zip(wave, ports) {
                        group.addTask {
                            let delay = try? await NodeQualityProbe(port: port, handshakeOnly: false).run(timeout: Double(settings.probeTimeout))
                            try Task.checkCancellation()
                            return (endpoint, delay.map(Int.init) ?? -1)
                        }
                    }
                    for try await (endpoint, delay) in group { try await measured(endpoint, delay) }
                }
            }
        }
    }

    private static func withListeners<T>(_ nodes: [WARPEndpoint], account: WARPAccount, settings: UserSettings,
        platform: CorePlatform, coarse: Bool, body: ([UInt16]) async throws -> T) async throws -> T {
        let reserved = try nodes.map { _ in try ProbePort() }
        let ports = reserved.map(\.number)
        let content = try WARPConfiguration.render(endpoints: nodes, selected: nodes[0], account: account, tunnel: false,
            family: settings.addressFamily, settings: settings, probePorts: ports, coarse: coarse)
        var error: NSError?
        guard let service = ClashNewService(platform, &error) else { throw error ?? WARPError.message("测速内核创建失败") }
        defer { try? service.close() }
        reserved.forEach { $0.release() }
        try service.start(content)
        return try await body(ports)
    }

    struct Handshake {
        let index: Int
        let elapsed: Int32
        let retried: Bool
    }
    private static func screen(nodes: [WARPEndpoint], ports: [UInt16], timeout: TimeInterval,
                               deadline: TimeInterval) async throws -> [WARPEndpoint] {
        try await withThrowingTaskGroup(of: Handshake?.self) { group in
            for (i, node) in nodes.enumerated() {
                group.addTask {
                    try await handshake(index: i, kind: node.kind, configured: timeout, deadline: deadline) { timeout in
                        try await NodeQualityProbe(port: ports[i], handshakeOnly: true).run(timeout: timeout)
                    }
                }
            }
            var passed: [Handshake] = []
            for try await result in group { if let result { passed.append(result) } }
            return passed.sorted {
                if $0.retried != $1.retried { return !$0.retried }
                return ($0.elapsed, $0.index) < ($1.elapsed, $1.index)
            }.map { nodes[$0.index] }
        }
    }
    static func handshake(index: Int, kind: WARPProtocol, configured: TimeInterval, deadline: TimeInterval,
                          probe: (TimeInterval) async throws -> Int32) async throws -> Handshake? {
        let cap = kind == .masque ? min(5, configured) : configured
        var retry = false
        while true {
            try Task.checkCancellation()
            let remaining = deadline - now
            guard remaining > 0, !retry || remaining >= 1 else { throw BudgetReached() }
            do {
                let latency = try await probe(min(remaining, cap))
                guard now < deadline else { throw BudgetReached() }
                return Handshake(index: index, elapsed: latency, retried: retry)
            } catch {
                try Task.checkCancellation()
                guard now < deadline, !(error is BudgetReached) else { throw BudgetReached() }
                guard NodeQualityProbe.transient(error) else { return nil }
                if kind == .masque && !retry { retry = true; continue }
                guard remaining >= cap else { throw BudgetReached() }
                return nil
            }
        }
    }
    static func verify(endpoint: WARPEndpoint, tier: UserSettings.Strength, configured: TimeInterval, deadline: TimeInterval,
                       clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                       pause: (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1e9)) },
                       probe: (Int, TimeInterval) async throws -> Int32) async throws -> ProbeResult? {
        let rounds = tier.minimumRounds
        let cap = min(configured, Double(tier.budgetSeconds - 2) / Double(rounds + 1))
        var confirmAt: TimeInterval?
        var samples: [Int32] = []
        var successes = 0
        for round in 1...rounds {
            try Task.checkCancellation()
            if round == rounds, let confirmAt {
                guard confirmAt < deadline else { throw BudgetReached() }
                let wait = confirmAt - clock()
                if wait > 0 { try await pause(wait) }
            }
            let remaining = deadline - clock()
            guard remaining > 0 else { throw BudgetReached() }
            let value: Int32
            do { value = try await probe(round, min(cap, remaining)) }
            catch { try Task.checkCancellation(); value = -1 }
            try Task.checkCancellation()
            guard clock() < deadline, remaining >= cap || value > 0 else { throw BudgetReached() }
            samples.append(value)
            if value > 0 {
                successes += 1
                if confirmAt == nil { confirmAt = clock() + 2 }
            }
            if successes + rounds - round < 2 { return nil }
        }
        let result = ProbeResult(endpoint: endpoint, samples: samples, testedAt: Date(), qualityVersion: 4)
        return result.passedTraceVerification ? result : nil
    }
}
