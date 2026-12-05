import Foundation
import MosemoAPI

enum LabelReviewSelection: Equatable, Hashable, Sendable {
    case label(id: UUID)
    case unclassified
}

enum LabelReviewProposalStrength: Equatable, Sendable {
    case strong
    case weak
}

enum LabelReviewProposal: Equatable, Sendable {
    /// Only a label proposal can be weak; an unclassified proposal is always `.strong`.
    case ready(LabelReviewSelection, strength: LabelReviewProposalStrength = .strong)
    case waiting
    case processing
    case failed

    var selection: LabelReviewSelection? {
        guard case .ready(let selection, _) = self else { return nil }
        return selection
    }

    var isWeak: Bool {
        guard case .ready(.label, .weak) = self else { return false }
        return true
    }

    /// Strength is not a grouping boundary, so groups compare proposals without it.
    var ignoringStrength: Self {
        guard case .ready(let selection, _) = self else { return self }
        return .ready(selection)
    }
}

struct LabelReviewLabel: Identifiable, Equatable, Sendable {
    let id: UUID
    let displayName: String
    let archivedAt: Date?
}

struct LabelReviewSegment: Identifiable, Equatable, Sendable {
    let id: UUID
    let version: String
    let startedAt: Date
    let endedAt: Date
    let appName: String
    let context: LabelReviewActivityContext
    var title: String { context.title ?? "수집 불가" }
    let proposal: LabelReviewProposal
    let sourceGroupVersion: String?

    var durationSeconds: Int { Int(endedAt.timeIntervalSince(startedAt)) }
    var durationMinutes: Int { Int(endedAt.timeIntervalSince(startedAt) / 60) }
}

struct LabelReviewDecision: Equatable, Sendable {
    let segmentID: UUID
    let segmentVersion: String
    let selection: LabelReviewSelection
}

struct LabelReviewGroup: Identifiable, Equatable, Sendable {
    let segments: [LabelReviewSegment]

    var id: UUID { segments[0].id }
    var first: LabelReviewSegment { segments[0] }
    var last: LabelReviewSegment { segments[segments.count - 1] }
    /// Drawn as weak only when every segment of the group is a weak proposal.
    var proposal: LabelReviewProposal {
        segments.allSatisfy(\.proposal.isWeak) ? first.proposal : first.proposal.ignoringStrength
    }
    /// Counts the server's proposals, independent of the choices made in the menu.
    var weakProposalCount: Int { segments.filter(\.proposal.isWeak).count }
    var durationMinutes: Int { segments.reduce(0) { $0 + $1.durationMinutes } }
}

struct LabelReviewSnapshot: Equatable, Sendable {
    let labels: [LabelReviewLabel]
    let segments: [LabelReviewSegment]

    init(response: LabelReviewResponseDTO) {
        labels = response.labels.map {
            LabelReviewLabel(id: $0.id, displayName: $0.displayName, archivedAt: $0.archivedAt)
        }
        segments = response.segments.map { segment in
            LabelReviewSegment(
                id: segment.id,
                version: segment.version,
                startedAt: segment.startedAt,
                endedAt: segment.endedAt,
                appName: segment.appName,
                context: segment.context,
                proposal: Self.proposal(from: segment.proposal),
                sourceGroupVersion: segment.sourceGroupVersion
            )
        }
    }

    private static func proposal(from dto: LabelReviewProposalDTO) -> LabelReviewProposal {
        switch dto {
        case .ready(let selection, let strength):
            switch selection {
            case .label(let id): .ready(.label(id: id), strength: strength)
            case .unclassified: .ready(.unclassified)
            }
        case .waiting: .waiting
        case .processing: .processing
        case .failed: .failed
        }
    }
}

struct LabelReviewState: Equatable, Sendable {
    let snapshot: LabelReviewSnapshot
    private let confirmedVersions: [UUID: String]
    private let pinnedGroups: [[UUID]]

    init(snapshot: LabelReviewSnapshot) {
        self.snapshot = snapshot
        confirmedVersions = [:]
        pinnedGroups = []
    }

    private init(snapshot: LabelReviewSnapshot, confirmedVersions: [UUID: String], pinnedGroups: [[UUID]]) {
        self.snapshot = snapshot
        self.confirmedVersions = confirmedVersions
        let currentIDs = Set(snapshot.segments.map(\.id))
        self.pinnedGroups = pinnedGroups.map { $0.filter(currentIDs.contains) }.filter { !$0.isEmpty }
    }

    var labels: [LabelReviewLabel] { snapshot.labels }

    var pendingSegments: [LabelReviewSegment] {
        snapshot.segments
            .filter { confirmedVersions[$0.id] != $0.version }
    }

    var groups: [LabelReviewGroup] {
        var groupedSegments: [[LabelReviewSegment]] = []
        let segments = pendingSegments
        let pinnedByID = Dictionary(uniqueKeysWithValues: pinnedGroups.flatMap { group in
            group.map { ($0, group) }
        })
        var index = 0
        while index < segments.count {
            let segment = segments[index]
            if let pinned = pinnedByID[segment.id] {
                var members = [segment]
                var next = index + 1
                while next < segments.count,
                      pinned.contains(segments[next].id),
                      members.last?.endedAt == segments[next].startedAt {
                    members.append(segments[next])
                    next += 1
                }
                groupedSegments.append(members)
                index += members.count
                continue
            }
            if let previous = groupedSegments.last?.last,
               pinnedByID[previous.id] == nil,
               previous.endedAt == segment.startedAt,
               previous.sourceGroupVersion == segment.sourceGroupVersion,
               previous.proposal.ignoringStrength == segment.proposal.ignoringStrength {
                groupedSegments[groupedSegments.count - 1].append(segment)
            } else {
                groupedSegments.append([segment])
            }
            index += 1
        }
        return groupedSegments.map(LabelReviewGroup.init(segments:))
    }

    func canSelect(_ selection: LabelReviewSelection) -> Bool {
        switch selection {
        case .label(let id): labels.contains(where: { $0.id == id && $0.archivedAt == nil })
        case .unclassified: true
        }
    }

    func applying(_ decisions: [LabelReviewDecision]) -> Self {
        var nextConfirmedVersions = confirmedVersions
        for decision in decisions {
            guard snapshot.segments.contains(where: {
                $0.id == decision.segmentID && $0.version == decision.segmentVersion
            }) else { continue }
            nextConfirmedVersions[decision.segmentID] = decision.segmentVersion
        }
        return Self(snapshot: snapshot, confirmedVersions: nextConfirmedVersions, pinnedGroups: pinnedGroups)
    }

    func replacing(with snapshot: LabelReviewSnapshot) -> Self {
        Self(snapshot: snapshot, confirmedVersions: confirmedVersions, pinnedGroups: pinnedGroups)
    }

    func pinning(_ group: LabelReviewGroup) -> Self {
        let ids = group.segments.map(\.id)
        let members = Set(ids)
        if pinnedGroups.contains(where: { members.isSubset(of: Set($0)) }) { return self }
        var next = pinnedGroups.filter { Set($0).isDisjoint(with: ids) }
        next.append(ids)
        return Self(snapshot: snapshot, confirmedVersions: confirmedVersions, pinnedGroups: next)
    }

    func keepingPinnedGroups(intersecting segmentIDs: Set<UUID>) -> Self {
        let next = pinnedGroups.filter { !Set($0).isDisjoint(with: segmentIDs) }
        return Self(snapshot: snapshot, confirmedVersions: confirmedVersions, pinnedGroups: next)
    }
}
