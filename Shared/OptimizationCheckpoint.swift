import Foundation
import Network

/// Contains measurements, never registration credentials. Its age starts with the original scan.
struct OptimizationCheckpoint: Codable, Equatable, Sendable {
    let schema: Int
    let id: UUID
    let kind: WARPProtocol
    let family: IPAddressFamily
    let accountFingerprint: String
    let measurementFingerprint: String
    let startedAt: Date
    let candidates: [WARPEndpoint]
    var cursor = 0
    var pending: [WARPEndpoint] = []
    var completed: [ProbeResult] = []
    var progress: PreparationProgress
    var userInitiated: Bool?

    init(account: WARPAccount, settings: UserSettings, candidates: [WARPEndpoint], now: Date = Date(), userInitiated: Bool = false) {
        schema = 2; id = UUID(); kind = account.kind; family = settings.addressFamily
        accountFingerprint = account.fingerprint; measurementFingerprint = settings.measurementFingerprint
        startedAt = now; self.candidates = candidates
        self.userInitiated = userInitiated
        progress = .init(stage: .candidates, fraction: 0.36, title: "生成候选端点",
            detail: "已汇总 \(candidates.count) 个 \(family.label) 端点，准备分批检查")
    }

    func isValid(account: WARPAccount, settings: UserSettings, now: Date) -> Bool {
        guard schema == 2, account.isRegistered, account.kind == kind, settings.tunnelProtocol == kind,
              family == settings.addressFamily, account.fingerprint == accountFingerprint,
              settings.measurementFingerprint == measurementFingerprint,
              (settings.cacheNeverExpires || now >= startedAt && now < settings.cacheExpiry(from: startedAt)),
              !candidates.isEmpty, candidates.count <= settings.strength.candidates,
              Set(candidates.map(\.id)).count == candidates.count,
              candidates.allSatisfy({ EndpointCatalog.allowed($0, kind: kind, family: family) }),
              progress.fraction.isFinite, (0...1).contains(progress.fraction) else { return false }
        guard (0...candidates.count).contains(cursor) else { return false }
        let screened = Set(candidates.prefix(cursor).map(\.id))
        let all = completed.map { $0.endpoint.id } + pending.map(\.id)
        return Set(all).count == all.count && Set(all).isSubset(of: screened)
            && completed.count <= settings.strength.desiredResults
            && completed.allSatisfy { $0.qualifies(settings: settings) }
    }
}

protocol OptimizationCheckpointStoring: Sendable {
    func load(_ kind: WARPProtocol, family: IPAddressFamily) throws -> OptimizationCheckpoint?
    func save(_ checkpoint: OptimizationCheckpoint) throws
    func remove(_ kind: WARPProtocol, family: IPAddressFamily) throws
}

struct OptimizationCheckpointStore: OptimizationCheckpointStoring {
    var root: URL?
    private func url(_ kind: WARPProtocol, family: IPAddressFamily) throws -> URL {
        let directory = try root ?? WARPConfiguration.container().appendingPathComponent("optimization-checkpoints")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(kind.rawValue)-\(family.rawValue).json")
    }
    func load(_ kind: WARPProtocol, family: IPAddressFamily) throws -> OptimizationCheckpoint? {
        let path = try url(kind, family: family)
        guard FileManager.default.fileExists(atPath: path.path), let data = try? Data(contentsOf: path) else { return nil }
        return try? JSONDecoder().decode(OptimizationCheckpoint.self, from: data)
    }
    func save(_ checkpoint: OptimizationCheckpoint) throws {
        try JSONEncoder().encode(checkpoint).write(to: url(checkpoint.kind, family: checkpoint.family),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    func remove(_ kind: WARPProtocol, family: IPAddressFamily) throws {
        let path = try url(kind, family: family)
        if FileManager.default.fileExists(atPath: path.path) { try FileManager.default.removeItem(at: path) }
    }
}

enum EndpointCatalog {
    static let wireguardNetworks = ["8.6.112", "8.34.70", "8.34.146", "8.35.211", "8.39.125", "8.39.204",
        "8.39.214", "8.47.69", "162.159.192", "162.159.195", "188.114.96", "188.114.97", "188.114.98", "188.114.99"]
    static let wgPorts = [2408, 854, 880, 500, 1701, 859, 4500, 864]
    static let masquePorts = [443, 4443, 8443, 8095, 500, 4500, 1701]
    static let gateways = ["162.159.198", "162.159.199"]

    static func allowed(_ endpoint: WARPEndpoint, kind: WARPProtocol, family: IPAddressFamily) -> Bool {
        guard endpoint.kind == kind, endpoint.family == family,
              (kind == .masque ? masquePorts : wgPorts).contains(endpoint.port) else { return false }
        if family == .ipv6 {
            guard let bytes = IPv6Address(endpoint.host)?.rawValue else { return false }
            let subnets: [UInt8] = kind == .masque ? [3, 4] : [0xd0, 0xd1]
            return bytes.prefix(5).elementsEqual([0x26, 0x06, 0x47, 0, kind == .masque ? 1 : 0]) && subnets.contains(bytes[5])
        }
        let octets = endpoint.host.split(separator: ".")
        let validHosts = kind == .masque ? 1...254 : 0...255
        return octets.count == 4 && validHosts.contains(Int(octets[3]) ?? -1)
            && (kind == .masque ? gateways : wireguardNetworks).contains(octets.prefix(3).joined(separator: "."))
    }

    static func candidates(account: WARPAccount, history: [WARPEndpoint] = [], family: IPAddressFamily = .ipv4,
                           strength: UserSettings.Strength = .medium, limit: Int? = nil) -> [WARPEndpoint] {
        let kind = account.kind
        let cap = min(max(0, limit ?? strength.candidates), UserSettings.Strength.high.candidates)
        var result: [WARPEndpoint] = []
        var seen = Set<String>()
        func add(_ node: WARPEndpoint) {
            if result.count < cap, allowed(node, kind: kind, family: family), seen.insert(node.id).inserted { result.append(node) }
        }
        func add(_ host: String, _ port: Int) { add(WARPEndpoint(host: host, port: port, kind: kind)) }
        for node in history {
            if result.count >= (kind == .masque ? strength.desiredResults : strength.historyHints) { break }
            add(node)
        }
        if family == .ipv6 {
            for node in account.endpoints { add(node) }
            let prefixes = kind == .masque ? ["2606:4700:103", "2606:4700:104"] : ["2606:4700:d0", "2606:4700:d1"]
            let ports = kind == .masque ? masquePorts : wgPorts
            for port in ports {
                for prefix in prefixes {
                    for suffix in (kind == .masque ? ["1", "2"] : ["a29f:c001", "1"]) { add("\(prefix)::\(suffix)", port) }
                }
            }
            for i in 0..<cap where result.count < cap {
                let suffix = (0..<4).map { _ in String(UInt16.random(in: 1 ... .max), radix: 16) }.joined(separator: ":")
                add("\(prefixes[i % 2]):0:\(suffix)", ports[i % ports.count])
            }
        } else if kind == .masque {
            add("162.159.199.2", 8443)
            add("162.159.199.2", 8095)
            let hosts = [2, 1].flatMap { last in gateways.map { "\($0).\(last)" } }
            for host in hosts where host != "162.159.199.2" { add(host, 443) }
            let alternates = masquePorts.indices.flatMap { wave in hosts.enumerated().map { i, host in
                WARPEndpoint(host: host, port: masquePorts[(i + wave) % masquePorts.count], kind: kind)
            } }.filter { !seen.contains($0.id) }
            let count = (cap + 13) / 14
            let samples = gateways.map { prefix in (3...254).shuffled().prefix(count).map { "\(prefix).\($0)" } }
            let offset = Int.random(in: masquePorts.indices)
            var next = 0
            for wave in masquePorts.indices {
                for i in 0..<count {
                    if next < alternates.count { add(alternates[next]); next += 1 }
                    for subnet in gateways.indices {
                        add(samples[subnet][i], masquePorts[(offset + 2 * i + subnet + wave) % masquePorts.count])
                    }
                }
            }
        } else {
            let seeds = kind == .wg ? ["8.39.214.93:854", "8.39.214.182:854", "8.39.214.178:859", "8.39.125.29:854"]
                                     : ["8.35.211.66:880", "8.35.211.128:854", "8.35.211.113:854", "8.35.211.25:859"]
            let prefixes = wireguardNetworks.shuffled()
            let offset = Int.random(in: wgPorts.indices)
            for i in 0..<(2 * cap) where result.count < cap {
                if i < seeds.count, let node = WARPEndpoint.parse(seeds[i], kind: kind) { add(node) }
                if i == seeds.count { add("162.159.192.1", 2408) }
                let subnet = i % prefixes.count
                add("\(prefixes[subnet]).\(Int.random(in: 1...254))", wgPorts[(offset + subnet + i / prefixes.count) % wgPorts.count])
            }
        }
        return result
    }
}
