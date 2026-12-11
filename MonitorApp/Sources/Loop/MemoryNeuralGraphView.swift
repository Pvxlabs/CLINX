import AppKit
import SwiftUI

// MARK: - Pure Neural Memory Graph Model (Testable Topology & Physics)

enum NeuralGraphToolKind: String, Sendable, Equatable {
    case mcp
    case skill
}

struct NeuralRepoNodePayload: Sendable, Equatable {
    let repo: String
    let factsStatus: RepoFactsStatus?
    let capsuleIDs: [String]
}

struct NeuralToolNodePayload: Sendable, Equatable {
    let toolKind: NeuralGraphToolKind
    let name: String
    let fullText: String
    let capsuleIDs: [String]
}

enum NeuralGraphNodeKind: Sendable, Equatable {
    case capsule(MemoryCapsule)
    case globalHub(entryCount: Int)
    case entry(MemoryEntryItem)
    case repo(NeuralRepoNodePayload)
    case tool(NeuralToolNodePayload)
}

enum NeuralGraphEdgeKind: String, Sendable, Equatable {
    case capsuleToEntry
    case capsuleToRepo
    case capsuleToTool
    case hubToEntry
    case hubToCapsule
}

struct NeuralGraphNode: Identifiable, Sendable, Equatable {
    let id: String
    let label: String
    let subtitle: String?
    let kind: NeuralGraphNodeKind
    var position: CGPoint
    var homePosition: CGPoint
    var velocity: CGPoint
    let baseRadius: CGFloat
    let clusterCapsuleID: String?
    let isCruising: Bool
    let pendingProposalCount: Int

    var isCapsule: Bool {
        if case .capsule = kind { return true }
        return false
    }

    var isEntry: Bool {
        if case .entry = kind { return true }
        return false
    }
}

struct NeuralGraphEdge: Identifiable, Sendable, Equatable {
    let id: String
    let sourceID: String
    let targetID: String
    let kind: NeuralGraphEdgeKind
    let restLength: CGFloat
    let stiffness: CGFloat
}

struct MemoryNeuralGraphModel: Sendable {
    static let globalHubID = "hub:global"

    var nodes: [NeuralGraphNode]
    var edges: [NeuralGraphEdge]
    var nodeIndexByID: [String: Int]
    var adjacency: [String: Set<String>]

    func node(for id: String) -> NeuralGraphNode? {
        guard let idx = nodeIndexByID[id], idx < nodes.count else { return nil }
        return nodes[idx]
    }

    func neighbors(of id: String) -> Set<String> {
        adjacency[id] ?? []
    }

    func matchingNodeIDs(for rawQuery: String) -> Set<String> {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }
        var hits = Set<String>()
        for node in nodes {
            switch node.kind {
            case .capsule(let cap):
                let hay = ([
                    cap.id, cap.name, cap.description, cap.routingHint
                ] + cap.repos + cap.memoryProjects + cap.mcps + cap.skillsAndRunbooks + cap.keywords)
                    .joined(separator: " ")
                    .lowercased()
                if hay.contains(query) {
                    hits.insert(node.id)
                }
            case .globalHub:
                if "global 共享 枢纽 hub".contains(query) {
                    hits.insert(node.id)
                }
            case .entry(let entry):
                let hay = [
                    entry.text, entry.project, entry.host, entry.bucket.rawValue, entry.id, entry.taskRef ?? ""
                ].joined(separator: " ").lowercased()
                if hay.contains(query) {
                    hits.insert(node.id)
                }
            case .repo(let payload):
                let hay = ([payload.repo, payload.factsStatus?.path ?? ""] + payload.capsuleIDs)
                    .joined(separator: " ")
                    .lowercased()
                if hay.contains(query) {
                    hits.insert(node.id)
                }
            case .tool(let payload):
                let hay = ([payload.name, payload.fullText, payload.toolKind.rawValue] + payload.capsuleIDs)
                    .joined(separator: " ")
                    .lowercased()
                if hay.contains(query) {
                    hits.insert(node.id)
                }
            }
        }
        return hits
    }

    static func build(
        capsules: [MemoryCapsule],
        entries: [MemoryEntryItem],
        pendingProposalsByCapsule: [String: Int] = [:],
        cruisingCapsuleIDs: Set<String> = [],
        showRepos: Bool = true,
        showTools: Bool = true,
        showEntries: Bool = true,
        maxEntries: Int = 120,
        settleIterations: Int = 48
    ) -> MemoryNeuralGraphModel {
        var nodes: [NeuralGraphNode] = []
        var edges: [NeuralGraphEdge] = []
        var capsulePositions: [String: CGPoint] = [:]
        var capsuleBySanitizedProject: [String: [MemoryCapsule]] = [:]

        // 1. Central Global Hub
        let activeEntries = entries.filter { !$0.deleted && !$0.isArchived }
        let globalCount = activeEntries.filter { $0.project == "global" }.count
        nodes.append(NeuralGraphNode(
            id: globalHubID,
            label: "Global",
            subtitle: "\(globalCount) 条共享记忆",
            kind: .globalHub(entryCount: globalCount),
            position: .zero,
            homePosition: .zero,
            velocity: .zero,
            baseRadius: 17,
            clusterCapsuleID: nil,
            isCruising: false,
            pendingProposalCount: 0
        ))

        // 2. Capsule Hubs arranged deterministically on the macro ring
        let capCount = capsules.count
        let capsuleRingRadius: CGFloat = capCount <= 1 ? 0 : max(178, 118 + CGFloat(capCount) * 26)
        for (idx, cap) in capsules.enumerated() {
            let angle = -Double.pi / 2.0 + (Double(idx) / Double(max(1, capCount))) * (2.0 * Double.pi)
            let pt = capCount <= 1
                ? CGPoint(x: 0, y: -120)
                : CGPoint(x: cos(angle) * capsuleRingRadius, y: sin(angle) * capsuleRingRadius)
            let nodeID = "capsule:\(cap.id)"
            capsulePositions[cap.id] = pt

            for rawProj in cap.memoryProjects {
                let norm = MemoryMarkdownCodec.sanitizeProject(rawProj).lowercased()
                if !norm.isEmpty && norm != "global" {
                    capsuleBySanitizedProject[norm, default: []].append(cap)
                }
                let rawLower = rawProj.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !rawLower.isEmpty && rawLower != "global" && rawLower != norm {
                    capsuleBySanitizedProject[rawLower, default: []].append(cap)
                }
            }

            let radiusScale = min(10.0, log2(Double(cap.useCount) + 1.0) * 2.6)
            let pendingCount = pendingProposalsByCapsule[cap.id] ?? 0
            let isCruising = cruisingCapsuleIDs.contains(cap.id)

            nodes.append(NeuralGraphNode(
                id: nodeID,
                label: cap.name,
                subtitle: cap.origin == .auto ? "Auto" : nil,
                kind: .capsule(cap),
                position: pt,
                homePosition: pt,
                velocity: .zero,
                baseRadius: 23 + CGFloat(radiusScale),
                clusterCapsuleID: cap.id,
                isCruising: isCruising,
                pendingProposalCount: pendingCount
            ))

            edges.append(NeuralGraphEdge(
                id: "edge:hub->\(cap.id)",
                sourceID: globalHubID,
                targetID: nodeID,
                kind: .hubToCapsule,
                restLength: max(140, capsuleRingRadius),
                stiffness: 0.025
            ))
        }

        // 3. Repo Anchors & FACTS.md status
        if showRepos {
            struct RepoAgg {
                var displayName: String
                var facts: RepoFactsStatus?
                var capsuleIDs: [String] = []
            }
            var reposByKey: [String: RepoAgg] = [:]
            var orderedRepoKeys: [String] = []

            for cap in capsules {
                let factsByLower = Dictionary(
                    cap.repoFacts.map { ($0.repo.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), $0) },
                    uniquingKeysWith: { first, second in first.exists ? first : second }
                )
                for rawRepo in cap.repos {
                    let clean = rawRepo.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !clean.isEmpty else { continue }
                    let key = clean.lowercased()
                    if reposByKey[key] == nil {
                        reposByKey[key] = RepoAgg(displayName: clean, facts: factsByLower[key], capsuleIDs: [cap.id])
                        orderedRepoKeys.append(key)
                    } else {
                        if !reposByKey[key]!.capsuleIDs.contains(cap.id) {
                            reposByKey[key]!.capsuleIDs.append(cap.id)
                        }
                        if reposByKey[key]!.facts?.exists != true, let candidate = factsByLower[key] {
                            reposByKey[key]!.facts = candidate
                        }
                    }
                }
            }

            var perCapsuleRepoIdx: [String: Int] = [:]
            for key in orderedRepoKeys {
                guard let agg = reposByKey[key] else { continue }
                let nodeID = "repo:\(key)"
                let centroid = averagePoint(for: agg.capsuleIDs, lookup: capsulePositions)
                let primaryID = agg.capsuleIDs.first
                let localIdx = primaryID.map { id -> Int in
                    let cur = perCapsuleRepoIdx[id, default: 0]
                    perCapsuleRepoIdx[id] = cur + 1
                    return cur
                } ?? 0

                let pos: CGPoint
                if agg.capsuleIDs.count > 1 {
                    pos = jitteredPoint(centroid, seed: key, radius: 28)
                } else {
                    let outAngle = atan2(centroid.y, centroid.x) + Double(localIdx - 1) * 0.45 - 0.35
                    pos = CGPoint(x: centroid.x + cos(outAngle) * 86, y: centroid.y + sin(outAngle) * 86)
                }

                nodes.append(NeuralGraphNode(
                    id: nodeID,
                    label: agg.displayName,
                    subtitle: agg.facts.map { $0.exists ? "\($0.lineCount)L" : "无 FACTS" },
                    kind: .repo(NeuralRepoNodePayload(
                        repo: agg.displayName,
                        factsStatus: agg.facts,
                        capsuleIDs: agg.capsuleIDs
                    )),
                    position: pos,
                    homePosition: pos,
                    velocity: .zero,
                    baseRadius: 12.5,
                    clusterCapsuleID: agg.capsuleIDs.count == 1 ? primaryID : nil,
                    isCruising: false,
                    pendingProposalCount: 0
                ))

                for capID in agg.capsuleIDs {
                    edges.append(NeuralGraphEdge(
                        id: "edge:\(capID)->\(nodeID)",
                        sourceID: "capsule:\(capID)",
                        targetID: nodeID,
                        kind: .capsuleToRepo,
                        restLength: agg.capsuleIDs.count > 1 ? 118 : 82,
                        stiffness: 0.08
                    ))
                }
            }
        }

        // 4. Tool Micro-nodes (MCP & Skills)
        if showTools {
            struct ToolAgg {
                let kind: NeuralGraphToolKind
                let name: String
                let fullText: String
                var capsuleIDs: [String]
            }
            var toolsByKey: [String: ToolAgg] = [:]
            var orderedToolKeys: [String] = []

            for cap in capsules {
                for rawMCP in cap.mcps {
                    let clean = rawMCP.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !clean.isEmpty else { continue }
                    let key = "mcp:\(clean.lowercased())"
                    if toolsByKey[key] == nil {
                        toolsByKey[key] = ToolAgg(kind: .mcp, name: clean, fullText: "MCP Server: \(clean)", capsuleIDs: [cap.id])
                        orderedToolKeys.append(key)
                    } else if !toolsByKey[key]!.capsuleIDs.contains(cap.id) {
                        toolsByKey[key]!.capsuleIDs.append(cap.id)
                    }
                }
                for rawSkill in cap.skillsAndRunbooks {
                    let clean = rawSkill.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !clean.isEmpty else { continue }
                    let short = TaskSummaryContext.shortSkillTitle(from: clean)
                    let key = "skill:\(short.lowercased())"
                    if toolsByKey[key] == nil {
                        toolsByKey[key] = ToolAgg(kind: .skill, name: short, fullText: clean, capsuleIDs: [cap.id])
                        orderedToolKeys.append(key)
                    } else if !toolsByKey[key]!.capsuleIDs.contains(cap.id) {
                        toolsByKey[key]!.capsuleIDs.append(cap.id)
                    }
                }
            }

            var perCapsuleToolIdx: [String: Int] = [:]
            for key in orderedToolKeys {
                guard let agg = toolsByKey[key] else { continue }
                let centroid = averagePoint(for: agg.capsuleIDs, lookup: capsulePositions)
                let primaryID = agg.capsuleIDs.first
                let localIdx = primaryID.map { id -> Int in
                    let cur = perCapsuleToolIdx[id, default: 0]
                    perCapsuleToolIdx[id] = cur + 1
                    return cur
                } ?? 0

                let pos: CGPoint
                if agg.capsuleIDs.count > 1 {
                    pos = jitteredPoint(centroid, seed: key, radius: 34)
                } else {
                    let baseAngle = atan2(centroid.y, centroid.x) + Double.pi * 0.55
                    let angle = baseAngle + Double(localIdx) * 0.42
                    let dist: CGFloat = agg.kind == .mcp ? 62 : 76
                    pos = CGPoint(x: centroid.x + cos(angle) * dist, y: centroid.y + sin(angle) * dist)
                }

                nodes.append(NeuralGraphNode(
                    id: key,
                    label: agg.name,
                    subtitle: agg.kind == .mcp ? "MCP" : "Skill",
                    kind: .tool(NeuralToolNodePayload(
                        toolKind: agg.kind,
                        name: agg.name,
                        fullText: agg.fullText,
                        capsuleIDs: agg.capsuleIDs
                    )),
                    position: pos,
                    homePosition: pos,
                    velocity: .zero,
                    baseRadius: agg.kind == .mcp ? 8.5 : 7.5,
                    clusterCapsuleID: agg.capsuleIDs.count == 1 ? primaryID : nil,
                    isCruising: false,
                    pendingProposalCount: 0
                ))

                for capID in agg.capsuleIDs {
                    edges.append(NeuralGraphEdge(
                        id: "edge:\(capID)->\(key)",
                        sourceID: "capsule:\(capID)",
                        targetID: key,
                        kind: .capsuleToTool,
                        restLength: agg.capsuleIDs.count > 1 ? 105 : 64,
                        stiffness: 0.09
                    ))
                }
            }
        }

        // 5. Synaptic Knowledge Nodes (Memory Entries)
        if showEntries {
            let capped = Array(activeEntries.prefix(maxEntries))
            var perClusterEntryIdx: [String: Int] = [:]

            for entry in capped {
                let nodeID = "entry:\(entry.id)"
                let matchedCapsules: [MemoryCapsule] = {
                    guard entry.project != "global" else { return [] }
                    let projKey = entry.project.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let sanitizedKey = MemoryMarkdownCodec.sanitizeProject(entry.project).lowercased()
                    var seen = Set<String>()
                    var list: [MemoryCapsule] = []
                    for cap in (capsuleBySanitizedProject[projKey] ?? []) + (capsuleBySanitizedProject[sanitizedKey] ?? []) {
                        if seen.insert(cap.id).inserted {
                            list.append(cap)
                        }
                    }
                    return list
                }()

                let pos: CGPoint
                let clusterID: String?
                if matchedCapsules.isEmpty {
                    let idx = perClusterEntryIdx[globalHubID, default: 0]
                    perClusterEntryIdx[globalHubID] = idx + 1
                    let angle = Double(idx) * 2.39996 // golden angle spiral
                    let r = 46.0 + sqrt(Double(idx + 1)) * 15.5
                    pos = CGPoint(x: cos(angle) * r, y: sin(angle) * r)
                    clusterID = nil
                    edges.append(NeuralGraphEdge(
                        id: "edge:\(globalHubID)->\(entry.id)",
                        sourceID: globalHubID,
                        targetID: nodeID,
                        kind: .hubToEntry,
                        restLength: entry.project == "global" ? 68 : 96,
                        stiffness: 0.065
                    ))
                } else if matchedCapsules.count == 1, let cap = matchedCapsules.first {
                    let capPos = capsulePositions[cap.id] ?? .zero
                    let idx = perClusterEntryIdx[cap.id, default: 0]
                    perClusterEntryIdx[cap.id] = idx + 1
                    let outAngle = atan2(capPos.y, capPos.x)
                    let fan = outAngle + Double(idx % 9 - 4) * 0.24 + (Double(idx / 9) * 0.14)
                    let r: CGFloat = 104 + CGFloat(idx / 9) * 20
                    pos = CGPoint(x: capPos.x + cos(fan) * r, y: capPos.y + sin(fan) * r)
                    clusterID = cap.id
                    edges.append(NeuralGraphEdge(
                        id: "edge:\(cap.id)->\(entry.id)",
                        sourceID: "capsule:\(cap.id)",
                        targetID: nodeID,
                        kind: .capsuleToEntry,
                        restLength: 108,
                        stiffness: 0.055
                    ))
                } else {
                    // Bridge node spanning multiple capsules
                    let capIDs = matchedCapsules.map(\.id)
                    let centroid = averagePoint(for: capIDs, lookup: capsulePositions)
                    let bridgeKey = capIDs.sorted().joined(separator: "+")
                    let idx = perClusterEntryIdx[bridgeKey, default: 0]
                    perClusterEntryIdx[bridgeKey] = idx + 1
                    let spreadAngle = Double(idx) * 2.39996
                    let spreadR = 14.0 + Double(idx) * 6.0
                    pos = CGPoint(
                        x: centroid.x + cos(spreadAngle) * spreadR,
                        y: centroid.y + sin(spreadAngle) * spreadR
                    )
                    clusterID = nil
                    for cap in matchedCapsules {
                        edges.append(NeuralGraphEdge(
                            id: "edge:\(cap.id)->\(entry.id)",
                            sourceID: "capsule:\(cap.id)",
                            targetID: nodeID,
                            kind: .capsuleToEntry,
                            restLength: 132,
                            stiffness: 0.05
                        ))
                    }
                }

                let compactLabel = String(entry.text.prefix(22)) + (entry.text.count > 22 ? "…" : "")
                nodes.append(NeuralGraphNode(
                    id: nodeID,
                    label: compactLabel,
                    subtitle: "\(entry.project) · \(entry.host)",
                    kind: .entry(entry),
                    position: pos,
                    homePosition: pos,
                    velocity: .zero,
                    baseRadius: 5.5,
                    clusterCapsuleID: clusterID,
                    isCruising: false,
                    pendingProposalCount: 0
                ))
            }
        }

        var indexByID: [String: Int] = [:]
        for (idx, node) in nodes.enumerated() {
            indexByID[node.id] = idx
        }
        var adjacency: [String: Set<String>] = [:]
        for edge in edges {
            adjacency[edge.sourceID, default: []].insert(edge.targetID)
            adjacency[edge.targetID, default: []].insert(edge.sourceID)
        }

        var model = MemoryNeuralGraphModel(
            nodes: nodes,
            edges: edges,
            nodeIndexByID: indexByID,
            adjacency: adjacency
        )
        if settleIterations > 0 {
            model.settle(iterations: settleIterations)
        }
        return model
    }

    mutating func settle(iterations: Int = 45) {
        for _ in 0..<iterations {
            _ = stepPhysics(pinnedNodeID: nil)
        }
        for idx in nodes.indices {
            nodes[idx].velocity = .zero
        }
    }

    /// Runs a single damped spring-repulsion relaxation step; returns total kinetic energy.
    @discardableResult
    mutating func stepPhysics(pinnedNodeID: String? = nil) -> CGFloat {
        let count = nodes.count
        guard count > 1 else { return 0 }
        var forces = Array(repeating: CGPoint.zero, count: count)

        // 1. Gentle bounded repulsion so neighboring micro-nodes separate cleanly
        for i in 0..<(count - 1) {
            let p1 = nodes[i].position
            let r1 = nodes[i].baseRadius
            for j in (i + 1)..<count {
                let p2 = nodes[j].position
                let dx = p2.x - p1.x
                let dy = p2.y - p1.y
                let distSq = dx * dx + dy * dy
                let minDist = (r1 + nodes[j].baseRadius + 16)
                if distSq > minDist * minDist * 6.5 {
                    continue
                }
                let softened = max(distSq, 140.0)
                let dist = sqrt(softened)
                let strength: CGFloat = (nodes[i].isCapsule || nodes[j].isCapsule) ? 620.0 : 210.0
                let mag = min(2.4, strength / softened)
                let fx = (dx / dist) * mag
                let fy = (dy / dist) * mag
                forces[i].x -= fx
                forces[i].y -= fy
                forces[j].x += fx
                forces[j].y += fy
            }
        }

        // 2. Spring attraction along edges
        for edge in edges {
            guard let i = nodeIndexByID[edge.sourceID],
                  let j = nodeIndexByID[edge.targetID] else { continue }
            let dx = nodes[j].position.x - nodes[i].position.x
            let dy = nodes[j].position.y - nodes[i].position.y
            let dist = max(1.0, hypot(dx, dy))
            let displacement = dist - edge.restLength
            let mag = displacement * edge.stiffness
            let fx = (dx / dist) * mag
            let fy = (dy / dist) * mag
            forces[i].x += fx
            forces[i].y += fy
            forces[j].x -= fx
            forces[j].y -= fy
        }

        // 3. Soft home/hub tether so macro clusters keep graceful spacing
        for i in 0..<count {
            let node = nodes[i]
            if node.id == Self.globalHubID {
                forces[i].x += (0 - node.position.x) * 0.14
                forces[i].y += (0 - node.position.y) * 0.14
            } else if node.isCapsule {
                forces[i].x += (node.homePosition.x - node.position.x) * 0.06
                forces[i].y += (node.homePosition.y - node.position.y) * 0.06
            } else {
                forces[i].x += -node.position.x * 0.0025
                forces[i].y += -node.position.y * 0.0025
            }
        }

        // 4. Velocity integration with strong damping & displacement clamp
        var energy: CGFloat = 0
        for i in 0..<count {
            if nodes[i].id == pinnedNodeID {
                nodes[i].velocity = .zero
                continue
            }
            var vx = (nodes[i].velocity.x + forces[i].x) * 0.78
            var vy = (nodes[i].velocity.y + forces[i].y) * 0.78
            let speed = hypot(vx, vy)
            if speed > 8.0 {
                vx = (vx / speed) * 8.0
                vy = (vy / speed) * 8.0
            }
            nodes[i].velocity = CGPoint(x: vx, y: vy)
            nodes[i].position.x += vx
            nodes[i].position.y += vy
            energy += speed * speed
        }
        return energy
    }

    private static func averagePoint(for capsuleIDs: [String], lookup: [String: CGPoint]) -> CGPoint {
        let pts = capsuleIDs.compactMap { lookup[$0] }
        guard !pts.isEmpty else { return .zero }
        let sum = pts.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(pts.count), y: sum.y / CGFloat(pts.count))
    }

    private static func jitteredPoint(_ base: CGPoint, seed: String, radius: CGFloat) -> CGPoint {
        var hash: UInt64 = 14695981039346656037
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let angle = Double(hash % 360) * Double.pi / 180.0
        return CGPoint(x: base.x + cos(angle) * radius, y: base.y + sin(angle) * radius)
    }
}

// MARK: - Selected Graph Target

enum MemoryGraphSelection: Equatable, Sendable {
    case capsule(id: String)
    case newCapsule
    case entry(id: String)
    case repo(repoName: String, capsuleIDs: [String])
    case tool(nodeID: String)

    var nodeID: String? {
        switch self {
        case .capsule(let id): return "capsule:\(id)"
        case .newCapsule: return nil
        case .entry(let id): return "entry:\(id)"
        case .repo(let name, _): return "repo:\(name.lowercased())"
        case .tool(let nodeID): return nodeID
        }
    }
}

// MARK: - Neural Memory Graph Canvas View

struct MemoryNeuralGraphView: View {
    let capsules: [MemoryCapsule]
    let entries: [MemoryEntryItem]
    let pendingProposalsByCapsule: [String: Int]
    let cruisingCapsuleIDs: Set<String>
    let searchText: String
    let lastSyncDate: Date?
    @Binding var selection: MemoryGraphSelection?

    @State private var graph = MemoryNeuralGraphModel(nodes: [], edges: [], nodeIndexByID: [:], adjacency: [:])
    @State private var showRepos = true
    @State private var showTools = true
    @State private var showEntries = true

    @State private var panOffset: CGSize = .zero
    @State private var dragBaseOffset: CGSize?
    @State private var zoomScale: CGFloat = 1.0
    @State private var magnifyBaseScale: CGFloat?

    @State private var hoveredNodeID: String?
    @State private var draggedNodeID: String?
    @State private var physicsActive = false
    @State private var lastSyncPulseUntil: Date = .distantPast
    @State private var canvasSize: CGSize = CGSize(width: 900, height: 600)

    private static let tealColor = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return NSColor(srgbRed: isDark ? 0.30 : 0.16, green: isDark ? 0.72 : 0.61, blue: isDark ? 0.67 : 0.56, alpha: 1.0)
    })

    private var topologySignature: String {
        let capSig = capsules.map {
            "\($0.id):\($0.origin.rawValue):\($0.useCount):\($0.repos.count):\($0.memoryProjects.count):\($0.mcps.count):\($0.skillsAndRunbooks.count):\($0.repoFacts.filter(\.exists).count)"
        }.joined(separator: "|")
        let entrySig = entries.prefix(120).map { "\($0.id):\($0.project):\($0.bucket.rawValue)" }.joined(separator: ",")
        let propSig = pendingProposalsByCapsule.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ",")
        let cruiseSig = cruisingCapsuleIDs.sorted().joined(separator: ",")
        return "\(capSig)#\(entrySig)#\(propSig)#\(cruiseSig)#\(showRepos)#\(showTools)#\(showEntries)"
    }

    private var shouldAnimatePulse: Bool {
        !cruisingCapsuleIDs.isEmpty
            || pendingProposalsByCapsule.values.contains(where: { $0 > 0 })
            || Date() < lastSyncPulseUntil
    }

    private var searchMatchedIDs: Set<String> {
        graph.matchingNodeIDs(for: searchText)
    }

    private var focusedNodeIDs: Set<String>? {
        guard let target = hoveredNodeID ?? selection?.nodeID else { return nil }
        var set = graph.neighbors(of: target)
        set.insert(target)
        return set
    }

    var body: some View {
        ZStack {
            GeometryReader { geo in
                let size = geo.size
                ZStack(alignment: .bottom) {
                    SwiftUI.TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !shouldAnimatePulse)) { timeline in
                        Canvas { context, canvasSize in
                            drawDotGrid(context: &context, size: canvasSize)
                            drawEdges(context: &context, size: canvasSize, time: timeline.date.timeIntervalSinceReferenceDate)
                            drawNodes(context: &context, size: canvasSize, time: timeline.date.timeIntervalSinceReferenceDate)
                        } symbols: {
                            ForEach(capsules) { cap in
                                Image(systemName: validatedSymbol(cap.icon))
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(capsuleIconColor(for: cap))
                                    .tag("capsule-icon:\(cap.id)")
                            }
                            Image(systemName: "globe")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(DS.Palette.textSecondary)
                                .tag("hub-icon:global")
                        }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let pt):
                            hoveredNodeID = hitTestNode(at: pt, size: size)
                        case .ended:
                            hoveredNodeID = nil
                        }
                    }
                    .gesture(canvasDragGesture(in: size))
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                let base = magnifyBaseScale ?? zoomScale
                                magnifyBaseScale = base
                                zoomScale = min(2.4, max(0.45, base * value))
                            }
                            .onEnded { _ in
                                magnifyBaseScale = nil
                            }
                    )
                    .simultaneousGesture(
                        TapGesture(count: 2).onEnded {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                                panOffset = .zero
                                zoomScale = 1.0
                            }
                        }
                    )
                    .simultaneousGesture(
                        SpatialTapGesture().onEnded { event in
                            handleTap(at: event.location, size: size)
                        }
                    )
                    .overlay(ScrollWheelZoomCatcher { deltaY in
                        let factor = 1.0 + deltaY * 0.008
                        zoomScale = min(2.4, max(0.45, zoomScale * factor))
                    })
                    .onAppear { canvasSize = size }
                    .onChange(of: size) { canvasSize = size }
                }
            }

            // Bottom floating pills (restrained .ultraThinMaterial)
            VStack {
                if let hoveredID = hoveredNodeID, let node = graph.node(for: hoveredID) {
                    HStack {
                        hoverBadge(for: node)
                        Spacer()
                    }
                    .padding(.top, 14)
                    .padding(.horizontal, 18)
                    .allowsHitTesting(false)
                }
                Spacer()
                HStack(alignment: .bottom) {
                    bottomLeftLayerPill
                    Spacer(minLength: 12)
                    bottomRightControlPill
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 16)
            }
        }
        .background(DS.Palette.surface)
        .onAppear {
            rebuildGraph(preserveExistingPositions: false)
        }
        .onChange(of: topologySignature) {
            rebuildGraph(preserveExistingPositions: true)
        }
        .onChange(of: lastSyncDate) {
            if lastSyncDate != nil {
                lastSyncPulseUntil = Date().addingTimeInterval(5.0)
            }
        }
        .task(id: physicsActive) {
            guard physicsActive else { return }
            while physicsActive && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 16_000_000)
                if Task.isCancelled { break }
                let energy = graph.stepPhysics(pinnedNodeID: draggedNodeID)
                if energy < 0.04 && draggedNodeID == nil {
                    physicsActive = false
                }
            }
        }
    }

    // MARK: - Graph Lifecycle & Coordinate Transforms

    private func rebuildGraph(preserveExistingPositions: Bool) {
        let oldPositions = preserveExistingPositions
            ? Dictionary(uniqueKeysWithValues: graph.nodes.map { ($0.id, $0.position) })
            : [:]
        var built = MemoryNeuralGraphModel.build(
            capsules: capsules,
            entries: entries,
            pendingProposalsByCapsule: pendingProposalsByCapsule,
            cruisingCapsuleIDs: cruisingCapsuleIDs,
            showRepos: showRepos,
            showTools: showTools,
            showEntries: showEntries,
            settleIterations: preserveExistingPositions ? 14 : 48
        )
        if !oldPositions.isEmpty {
            for idx in built.nodes.indices {
                if let prev = oldPositions[built.nodes[idx].id] {
                    built.nodes[idx].position = prev
                }
            }
        }
        graph = built
        physicsActive = true
    }

    private func screenPoint(for graphPoint: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(
            x: size.width * 0.5 + panOffset.width + graphPoint.x * zoomScale,
            y: size.height * 0.5 + panOffset.height + graphPoint.y * zoomScale
        )
    }

    private func graphPoint(for screenPoint: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(
            x: (screenPoint.x - size.width * 0.5 - panOffset.width) / max(0.01, zoomScale),
            y: (screenPoint.y - size.height * 0.5 - panOffset.height) / max(0.01, zoomScale)
        )
    }

    private func hitTestNode(at screenPt: CGPoint, size: CGSize) -> String? {
        let gp = graphPoint(for: screenPt, in: size)
        var bestID: String?
        var bestDist = CGFloat.greatestFiniteMagnitude
        // Prioritize larger hubs first if radii overlap
        for node in graph.nodes.reversed() {
            let hitR = max(14, node.baseRadius + 7 / max(0.5, zoomScale))
            let dist = hypot(node.position.x - gp.x, node.position.y - gp.y)
            if dist <= hitR && dist < bestDist {
                bestDist = dist
                bestID = node.id
            }
        }
        return bestID
    }

    private func handleTap(at pt: CGPoint, size: CGSize) {
        guard let hitID = hitTestNode(at: pt, size: size),
              let node = graph.node(for: hitID) else {
            withAnimation(.easeOut(duration: 0.18)) {
                selection = nil
            }
            return
        }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            switch node.kind {
            case .capsule(let cap):
                selection = .capsule(id: cap.id)
            case .entry(let entry):
                selection = .entry(id: entry.id)
            case .repo(let payload):
                selection = .repo(repoName: payload.repo, capsuleIDs: payload.capsuleIDs)
            case .tool:
                selection = .tool(nodeID: node.id)
            case .globalHub:
                selection = nil
            }
        }
    }

    private func canvasDragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { value in
                if draggedNodeID == nil && dragBaseOffset == nil {
                    if let hitID = hitTestNode(at: value.startLocation, size: size) {
                        draggedNodeID = hitID
                        physicsActive = true
                    } else {
                        dragBaseOffset = panOffset
                    }
                }
                if let activeID = draggedNodeID, let idx = graph.nodeIndexByID[activeID] {
                    let gp = graphPoint(for: value.location, in: size)
                    graph.nodes[idx].position = gp
                    graph.nodes[idx].velocity = .zero
                    if !physicsActive { physicsActive = true }
                } else if let base = dragBaseOffset {
                    panOffset = CGSize(
                        width: base.width + value.translation.width,
                        height: base.height + value.translation.height
                    )
                }
            }
            .onEnded { _ in
                draggedNodeID = nil
                dragBaseOffset = nil
            }
    }

    // MARK: - Canvas Drawing

    private func drawDotGrid(context: inout GraphicsContext, size: CGSize) {
        let spacing = max(16, 26 * zoomScale)
        let originX = (size.width * 0.5 + panOffset.width).truncatingRemainder(dividingBy: spacing)
        let originY = (size.height * 0.5 + panOffset.height).truncatingRemainder(dividingBy: spacing)
        let dotColor = DS.Palette.border.opacity(0.6)
        var path = Path()
        var x = originX < 0 ? originX + spacing : originX
        while x < size.width {
            var y = originY < 0 ? originY + spacing : originY
            while y < size.height {
                path.addEllipse(in: CGRect(x: x - 0.85, y: y - 0.85, width: 1.7, height: 1.7))
                y += spacing
            }
            x += spacing
        }
        context.fill(path, with: .color(dotColor))
    }

    private func drawEdges(context: inout GraphicsContext, size: CGSize, time: TimeInterval) {
        let focus = focusedNodeIDs
        let activeSearch = searchMatchedIDs
        let isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hoveredOrSelected = hoveredNodeID ?? selection?.nodeID
        let pulseActive = shouldAnimatePulse

        for (edgeIdx, edge) in graph.edges.enumerated() {
            guard let source = graph.node(for: edge.sourceID),
                  let target = graph.node(for: edge.targetID) else { continue }
            let p1 = screenPoint(for: source.position, in: size)
            let p2 = screenPoint(for: target.position, in: size)
            let control = bezierControlPoint(p1: p1, p2: p2, seed: edge.id)

            let isFocusedEdge: Bool = {
                guard let center = hoveredOrSelected else { return true }
                return edge.sourceID == center || edge.targetID == center
            }()
            let matchesSearch = !isSearching
                || activeSearch.contains(edge.sourceID)
                || activeSearch.contains(edge.targetID)

            let baseAlpha: Double = {
                if focus != nil && !isFocusedEdge { return 0.14 }
                if isSearching && !matchesSearch && focus == nil { return 0.16 }
                switch edge.kind {
                case .hubToCapsule: return 0.30
                case .capsuleToEntry, .hubToEntry: return isFocusedEdge && focus != nil ? 0.72 : 0.42
                case .capsuleToRepo: return isFocusedEdge && focus != nil ? 0.78 : 0.45
                case .capsuleToTool: return isFocusedEdge && focus != nil ? 0.65 : 0.34
                }
            }()

            let strokeColor: Color = {
                switch edge.kind {
                case .hubToCapsule:
                    return DS.Palette.border
                case .capsuleToEntry, .hubToEntry:
                    if case .entry(let e) = target.kind {
                        return e.bucket == .decisions ? DS.Palette.accent : Self.tealColor
                    }
                    return DS.Palette.accent
                case .capsuleToRepo:
                    return DS.Palette.success
                case .capsuleToTool:
                    return DS.Palette.textTertiary
                }
            }()

            var bezier = Path()
            bezier.move(to: p1)
            bezier.addQuadCurve(to: p2, control: control)

            let lineWidth: CGFloat = (focus != nil && isFocusedEdge) ? 1.55 : (edge.kind == .hubToCapsule ? 0.9 : 1.05)
            if edge.kind == .hubToCapsule {
                context.stroke(
                    bezier,
                    with: .color(strokeColor.opacity(baseAlpha)),
                    style: StrokeStyle(lineWidth: lineWidth, dash: [4, 4])
                )
            } else {
                context.stroke(
                    bezier,
                    with: .color(strokeColor.opacity(baseAlpha)),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
            }

            // Subtle synaptic signal dot gliding along active cruise / sync edges
            if pulseActive && (source.isCruising || Date() < lastSyncPulseUntil) && edge.kind != .hubToCapsule {
                let speed = source.isCruising ? 0.55 : 0.75
                let phase = (time * speed + Double(edgeIdx) * 0.19).truncatingRemainder(dividingBy: 1.0)
                let pt = quadBezierPoint(p1: p1, control: control, p2: p2, t: CGFloat(phase))
                let dotRect = CGRect(x: pt.x - 2.3, y: pt.y - 2.3, width: 4.6, height: 4.6)
                context.fill(Path(ellipseIn: dotRect), with: .color(strokeColor.opacity(0.85)))
            }
        }
    }

    private func drawNodes(context: inout GraphicsContext, size: CGSize, time: TimeInterval) {
        let focus = focusedNodeIDs
        let activeSearch = searchMatchedIDs
        let isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let selectedID = selection?.nodeID

        // Draw micro-nodes first, then hubs/capsules on top
        let ordered = graph.nodes.sorted { lhs, rhs in
            let rank: (NeuralGraphNode) -> Int = { n in
                switch n.kind {
                case .tool: return 0
                case .entry: return 1
                case .repo: return 2
                case .globalHub: return 3
                case .capsule: return 4
                }
            }
            return rank(lhs) < rank(rhs)
        }

        for node in ordered {
            let pt = screenPoint(for: node.position, in: size)
            let r = node.baseRadius * min(1.35, max(0.75, zoomScale))
            let isSelected = (node.id == selectedID)
            let isHovered = (node.id == hoveredNodeID)
            let isMatch = activeSearch.contains(node.id)

            let alpha: Double = {
                if let focus {
                    return focus.contains(node.id) ? 1.0 : 0.20
                }
                if isSearching {
                    return isMatch ? 1.0 : 0.22
                }
                return 1.0
            }()

            var nodeContext = context
            nodeContext.opacity = alpha

            switch node.kind {
            case .capsule(let cap):
                drawCapsuleNode(
                    context: &nodeContext,
                    node: node,
                    capsule: cap,
                    at: pt,
                    radius: r,
                    isSelected: isSelected,
                    isHovered: isHovered,
                    isSearchMatch: isMatch,
                    time: time
                )
            case .globalHub:
                drawGlobalHubNode(context: &nodeContext, node: node, at: pt, radius: r, isHovered: isHovered)
            case .entry(let entry):
                drawEntryNode(
                    context: &nodeContext,
                    entry: entry,
                    at: pt,
                    radius: r,
                    isSelected: isSelected,
                    isHovered: isHovered,
                    isSearchMatch: isMatch
                )
            case .repo(let payload):
                drawRepoNode(
                    context: &nodeContext,
                    payload: payload,
                    at: pt,
                    radius: r,
                    isSelected: isSelected,
                    isHovered: isHovered,
                    isSearchMatch: isMatch
                )
            case .tool(let payload):
                drawToolNode(
                    context: &nodeContext,
                    payload: payload,
                    at: pt,
                    radius: r,
                    isSelected: isSelected,
                    isHovered: isHovered,
                    isSearchMatch: isMatch
                )
            }
        }
    }

    private func drawCapsuleNode(
        context: inout GraphicsContext,
        node: NeuralGraphNode,
        capsule: MemoryCapsule,
        at pt: CGPoint,
        radius r: CGFloat,
        isSelected: Bool,
        isHovered: Bool,
        isSearchMatch: Bool,
        time: TimeInterval
    ) {
        let accent = capsuleAccentColor(for: capsule)

        // Concentric pulse ripples when cruising or holding pending cruise proposals
        if node.isCruising || node.pendingProposalCount > 0 {
            let period = node.isCruising ? 1.8 : 2.8
            for ringIdx in 0..<2 {
                let p = ((time / period) + Double(ringIdx) * 0.5).truncatingRemainder(dividingBy: 1.0)
                let ringR = r + CGFloat(p) * 24.0
                let ringAlpha = (1.0 - p) * (node.isCruising ? 0.40 : 0.24)
                let ringRect = CGRect(x: pt.x - ringR, y: pt.y - ringR, width: ringR * 2, height: ringR * 2)
                context.stroke(Path(ellipseIn: ringRect), with: .color(accent.opacity(ringAlpha)), lineWidth: 1.2)
            }
        }

        // Soft breathing halo scaled by useCount
        let haloR = r + (isSelected || isHovered ? 9 : 6)
        let haloRect = CGRect(x: pt.x - haloR, y: pt.y - haloR, width: haloR * 2, height: haloR * 2)
        context.fill(Path(ellipseIn: haloRect), with: .color(accent.opacity(isSelected ? 0.20 : 0.09)))

        // Auto capsule dashed outer ring
        if capsule.origin == .auto {
            let autoR = r + 4.5
            let autoRect = CGRect(x: pt.x - autoR, y: pt.y - autoR, width: autoR * 2, height: autoR * 2)
            context.stroke(
                Path(ellipseIn: autoRect),
                with: .color(DS.Palette.warning.opacity(0.75)),
                style: StrokeStyle(lineWidth: 1.2, dash: [3.5, 3])
            )
        }

        // Core disc
        let coreRect = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
        context.fill(Path(ellipseIn: coreRect), with: .color(DS.Palette.surface))
        context.fill(Path(ellipseIn: coreRect), with: .color(accent.opacity(isSelected ? 0.22 : 0.12)))
        context.stroke(
            Path(ellipseIn: coreRect),
            with: .color(isSelected || isSearchMatch ? accent : accent.opacity(isHovered ? 0.9 : 0.58)),
            lineWidth: isSelected || isSearchMatch ? 2.2 : 1.4
        )

        if let symbol = context.resolveSymbol(id: "capsule-icon:\(capsule.id)") {
            context.draw(symbol, at: pt)
        }

        // Capsule name + useCount badge below
        let titleText = Text(capsule.name)
            .font(SwiftUI.Font.system(size: 11, weight: .medium))
            .foregroundStyle(DS.Palette.textPrimary)
        context.draw(titleText, at: CGPoint(x: pt.x, y: pt.y + r + 11), anchor: .center)

        if capsule.useCount > 0 {
            let badgeText = Text("\(capsule.useCount)")
                .font(SwiftUI.Font.system(size: 8.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(accent)
            let bx = pt.x + r * 0.72
            let by = pt.y - r * 0.72
            let badgeRect = CGRect(x: bx - 9, y: by - 7.5, width: 18, height: 15)
            context.fill(Path(roundedRect: badgeRect, cornerRadius: 7.5), with: .color(DS.Palette.surface))
            context.stroke(Path(roundedRect: badgeRect, cornerRadius: 7.5), with: .color(accent.opacity(0.45)), lineWidth: 1)
            context.draw(badgeText, at: CGPoint(x: bx, y: by), anchor: .center)
        }
    }

    private func drawGlobalHubNode(
        context: inout GraphicsContext,
        node: NeuralGraphNode,
        at pt: CGPoint,
        radius r: CGFloat,
        isHovered: Bool
    ) {
        let rect = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
        context.fill(Path(ellipseIn: rect), with: .color(DS.Palette.surfaceSecondary))
        context.stroke(
            Path(ellipseIn: rect),
            with: .color(isHovered ? DS.Palette.accent : DS.Palette.border),
            lineWidth: isHovered ? 1.5 : 1.1
        )
        if let symbol = context.resolveSymbol(id: "hub-icon:global") {
            context.draw(symbol, at: pt)
        }
        let label = Text("Global")
            .font(SwiftUI.Font.system(size: 9.5, weight: .medium, design: .monospaced))
            .foregroundStyle(DS.Palette.textSecondary)
        context.draw(label, at: CGPoint(x: pt.x, y: pt.y + r + 9), anchor: .center)
    }

    private func drawEntryNode(
        context: inout GraphicsContext,
        entry: MemoryEntryItem,
        at pt: CGPoint,
        radius r: CGFloat,
        isSelected: Bool,
        isHovered: Bool,
        isSearchMatch: Bool
    ) {
        let color = entry.bucket == .decisions ? DS.Palette.accent : Self.tealColor
        if isSelected || isHovered || isSearchMatch {
            let haloR = r + 4.5
            let halo = CGRect(x: pt.x - haloR, y: pt.y - haloR, width: haloR * 2, height: haloR * 2)
            context.fill(Path(ellipseIn: halo), with: .color(color.opacity(0.24)))
        }
        let rect = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
        context.fill(Path(ellipseIn: rect), with: .color(color.opacity(isSelected || isHovered ? 0.95 : 0.78)))
        if isSelected || isSearchMatch {
            context.stroke(Path(ellipseIn: rect), with: .color(DS.Palette.textPrimary), lineWidth: 1.2)
        }
    }

    private func drawRepoNode(
        context: inout GraphicsContext,
        payload: NeuralRepoNodePayload,
        at pt: CGPoint,
        radius r: CGFloat,
        isSelected: Bool,
        isHovered: Bool,
        isSearchMatch: Bool
    ) {
        let hasFacts = payload.factsStatus?.exists == true
        let ringColor = hasFacts ? DS.Palette.success : DS.Palette.unknown
        let outerR = r + 3.5

        // FACTS.md freshness arc around repo anchor
        var arc = Path()
        if hasFacts {
            let ratio = min(1.0, max(0.25, Double(payload.factsStatus?.lineCount ?? 30) / 60.0))
            arc.addArc(
                center: pt,
                radius: outerR,
                startAngle: .degrees(-90),
                endAngle: .degrees(-90 + 360 * ratio),
                clockwise: false
            )
            context.stroke(arc, with: .color(DS.Palette.success.opacity(0.85)), style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
        } else {
            arc.addEllipse(in: CGRect(x: pt.x - outerR, y: pt.y - outerR, width: outerR * 2, height: outerR * 2))
            context.stroke(arc, with: .color(DS.Palette.unknown.opacity(0.55)), style: StrokeStyle(lineWidth: 1.1, dash: [2.5, 2.5]))
        }

        let rect = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
        context.fill(Path(ellipseIn: rect), with: .color(DS.Palette.surface))
        context.fill(Path(ellipseIn: rect), with: .color(ringColor.opacity(0.14)))
        context.stroke(
            Path(ellipseIn: rect),
            with: .color(isSelected || isSearchMatch ? ringColor : ringColor.opacity(isHovered ? 0.9 : 0.6)),
            lineWidth: isSelected ? 1.8 : 1.1
        )

        let label = Text(payload.repo)
            .font(SwiftUI.Font.system(size: 9, weight: isSelected || isHovered ? .semibold : .medium, design: .monospaced))
            .foregroundStyle(DS.Palette.textSecondary)
        context.draw(label, at: CGPoint(x: pt.x, y: pt.y + outerR + 8), anchor: .center)
    }

    private func drawToolNode(
        context: inout GraphicsContext,
        payload: NeuralToolNodePayload,
        at pt: CGPoint,
        radius r: CGFloat,
        isSelected: Bool,
        isHovered: Bool,
        isSearchMatch: Bool
    ) {
        let color = payload.toolKind == .mcp ? DS.Palette.textSecondary : DS.Palette.synthetic
        var shape = Path()
        if payload.toolKind == .mcp {
            // Diamond drawn directly via Path points (never .rotationEffect on Canvas)
            shape.move(to: CGPoint(x: pt.x, y: pt.y - r))
            shape.addLine(to: CGPoint(x: pt.x + r, y: pt.y))
            shape.addLine(to: CGPoint(x: pt.x, y: pt.y + r))
            shape.addLine(to: CGPoint(x: pt.x - r, y: pt.y))
            shape.closeSubpath()
        } else {
            // Micro hexagon for Skills
            for step in 0..<6 {
                let a = Double(step) * Double.pi / 3.0 - Double.pi / 6.0
                let p = CGPoint(x: pt.x + cos(a) * r, y: pt.y + sin(a) * r)
                if step == 0 { shape.move(to: p) } else { shape.addLine(to: p) }
            }
            shape.closeSubpath()
        }
        context.fill(shape, with: .color(DS.Palette.surface))
        context.fill(shape, with: .color(color.opacity(isSelected || isHovered || isSearchMatch ? 0.30 : 0.14)))
        context.stroke(
            shape,
            with: .color(isSelected || isSearchMatch ? DS.Palette.accent : color.opacity(0.75)),
            lineWidth: isSelected || isSearchMatch ? 1.6 : 1.0
        )

        if isHovered || isSelected || isSearchMatch || zoomScale >= 1.15 {
            let short = String(payload.name.prefix(14))
            let label = Text(short)
                .font(SwiftUI.Font.system(size: 8.5, design: .monospaced))
                .foregroundStyle(DS.Palette.textTertiary)
            context.draw(label, at: CGPoint(x: pt.x, y: pt.y + r + 8), anchor: .center)
        }
    }

    // MARK: - Bezier Helpers & Colors

    private func bezierControlPoint(p1: CGPoint, p2: CGPoint, seed: String) -> CGPoint {
        let mid = CGPoint(x: (p1.x + p2.x) * 0.5, y: (p1.y + p2.y) * 0.5)
        let dx = p2.x - p1.x
        let dy = p2.y - p1.y
        let len = max(1, hypot(dx, dy))
        let sign: CGFloat = (seed.utf8.reduce(0) { $0 &+ Int($1) } % 2 == 0) ? 1 : -1
        let bow = min(22.0, len * 0.10) * sign
        return CGPoint(x: mid.x + (-dy / len) * bow, y: mid.y + (dx / len) * bow)
    }

    private func quadBezierPoint(p1: CGPoint, control: CGPoint, p2: CGPoint, t: CGFloat) -> CGPoint {
        let inv = 1 - t
        let x = inv * inv * p1.x + 2 * inv * t * control.x + t * t * p2.x
        let y = inv * inv * p1.y + 2 * inv * t * control.y + t * t * p2.y
        return CGPoint(x: x, y: y)
    }

    private func capsuleAccentColor(for cap: MemoryCapsule) -> Color {
        switch cap.origin {
        case .builtin: return DS.Palette.accent
        case .auto: return DS.Palette.warning
        case .custom: return DS.Palette.synthetic
        }
    }

    private func capsuleIconColor(for cap: MemoryCapsule) -> Color {
        capsuleAccentColor(for: cap)
    }

    private func validatedSymbol(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              NSImage(systemSymbolName: trimmed, accessibilityDescription: nil) != nil else {
            return "sparkles"
        }
        return trimmed
    }

    // MARK: - Floating Control Pills

    private func hoverBadge(for node: NeuralGraphNode) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(hoverBadgeColor(for: node))
                .frame(width: 6, height: 6)
            Text(node.label)
                .font(DS.Font.metaEmphasis)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
            if let subtitle = node.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textSecondary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(DS.Palette.border.opacity(0.85), lineWidth: 1))
    }

    private func hoverBadgeColor(for node: NeuralGraphNode) -> Color {
        switch node.kind {
        case .capsule(let cap): return capsuleAccentColor(for: cap)
        case .globalHub: return DS.Palette.textSecondary
        case .entry(let entry): return entry.bucket == .decisions ? DS.Palette.accent : Self.tealColor
        case .repo(let p): return p.factsStatus?.exists == true ? DS.Palette.success : DS.Palette.unknown
        case .tool(let p): return p.toolKind == .mcp ? DS.Palette.textSecondary : DS.Palette.synthetic
        }
    }

    private var bottomLeftLayerPill: some View {
        HStack(spacing: 4) {
            layerToggleChip(title: "仓库", dot: DS.Palette.success, isOn: $showRepos)
            layerToggleChip(title: "工具", dot: DS.Palette.synthetic, isOn: $showTools)
            layerToggleChip(title: "记忆条", dot: DS.Palette.accent, isOn: $showEntries)
        }
        .padding(4)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(DS.Palette.border.opacity(0.9), lineWidth: 1))
    }

    private func layerToggleChip(title: String, dot: Color, isOn: Binding<Bool>) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                isOn.wrappedValue.toggle()
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(isOn.wrappedValue ? dot : DS.Palette.textTertiary.opacity(0.4))
                    .frame(width: 5.5, height: 5.5)
                Text(title)
                    .font(DS.Font.mono(10, weight: isOn.wrappedValue ? .semibold : .regular))
                    .foregroundStyle(isOn.wrappedValue ? DS.Palette.textPrimary : DS.Palette.textTertiary)
            }
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(Capsule().fill(isOn.wrappedValue ? DS.Palette.surface.opacity(0.85) : Color.clear))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private var bottomRightControlPill: some View {
        HStack(spacing: 4) {
            Button {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                    selection = .newCapsule
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                    Text("新建记忆体")
                        .font(DS.Font.metaEmphasis)
                }
                .foregroundStyle(DS.Palette.accent)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(Capsule().fill(DS.Palette.accent.opacity(0.12)))
            }
            .buttonStyle(.plain)
            .focusable(false)

            Divider()
                .frame(height: 14)
                .overlay(DS.Palette.divider)

            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    zoomScale = max(0.45, zoomScale - 0.18)
                }
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .focusable(false)

            Text("\(Int((zoomScale * 100).rounded()))%")
                .font(DS.Font.mono(9.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textSecondary)
                .frame(minWidth: 34)

            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    zoomScale = min(2.4, zoomScale + 0.18)
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .focusable(false)

            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    panOffset = .zero
                    zoomScale = 1.0
                }
            } label: {
                Image(systemName: "scope")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("居中复位")
        }
        .padding(4)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(DS.Palette.border.opacity(0.9), lineWidth: 1))
    }
}

// MARK: - Scroll-Wheel Zoom Event Catcher

private struct ScrollWheelZoomCatcher: NSViewRepresentable {
    let onScrollZoom: (CGFloat) -> Void

    func makeNSView(context: Context) -> ScrollWheelNSView {
        let view = ScrollWheelNSView()
        view.onScrollZoom = onScrollZoom
        return view
    }

    func updateNSView(_ nsView: ScrollWheelNSView, context: Context) {
        nsView.onScrollZoom = onScrollZoom
    }

    final class ScrollWheelNSView: NSView {
        var onScrollZoom: ((CGFloat) -> Void)?
        private var monitor: Any?

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil, let activeMonitor = monitor {
                NSEvent.removeMonitor(activeMonitor)
                monitor = nil
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil && monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                    guard let self, let window = self.window, event.window == window else {
                        return event
                    }
                    let localPt = self.convert(event.locationInWindow, from: nil)
                    guard self.bounds.contains(localPt) else { return event }
                    let delta = event.scrollingDeltaY
                    if abs(delta) > 0.01 {
                        self.onScrollZoom?(event.hasPreciseScrollingDeltas ? delta * 0.45 : delta * 3.0)
                    }
                    return event
                }
            }
        }

        deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }
    }
}
