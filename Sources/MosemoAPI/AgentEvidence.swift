import Foundation
import OpenAPIRuntime

/// One answer evidence item, as the server stored it when it answered. Values are shown as they are.
public enum AgentEvidence: Equatable, Sendable {
    case lapsePattern(LapsePatternEvidence)
    case lapseContext(LapseContextEvidence)
    case usage(UsageEvidence)
    case targetTransitions(TargetTransitionsEvidence)
}

/// The account-time-zone dates the server queried, both ends included, as the server wrote them.
public struct EvidencePeriod: Equatable, Sendable {
    public let from: String
    public let to: String

    public init(from: String, to: String) {
        self.from = from
        self.to = to
    }
}

public struct EvidenceTarget: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case site
        case app
    }

    public let kind: Kind
    public let key: String
    public let displayName: String

    public init(kind: Kind, key: String, displayName: String) {
        self.kind = kind
        self.key = key
        self.displayName = displayName
    }
}

/// A target and a lapse count. A nil target is an unknown app (or, for previous focus, no previous focus).
public struct EvidenceTargetCount: Equatable, Sendable {
    public let target: EvidenceTarget?
    public let count: Int

    public init(target: EvidenceTarget?, count: Int) {
        self.target = target
        self.count = count
    }
}

public struct LapsePatternEvidence: Equatable, Sendable {
    public struct Composition: Equatable, Sendable {
        public let analysisUs: Int
        public let focusUs: Int
        public let lapseUs: Int
        public let unclassifiedUs: Int
        public let pendingUs: Int
        public let opaqueUs: Int
        public let unobservedUs: Int
        public let lapseCount: Int

        public init(analysisUs: Int, focusUs: Int, lapseUs: Int, unclassifiedUs: Int, pendingUs: Int,
                    opaqueUs: Int, unobservedUs: Int, lapseCount: Int) {
            self.analysisUs = analysisUs
            self.focusUs = focusUs
            self.lapseUs = lapseUs
            self.unclassifiedUs = unclassifiedUs
            self.pendingUs = pendingUs
            self.opaqueUs = opaqueUs
            self.unobservedUs = unobservedUs
            self.lapseCount = lapseCount
        }
    }

    public struct Distraction: Equatable, Sendable {
        public let target: EvidenceTarget?
        public let entries: Int
        public let lapseUs: Int

        public init(target: EvidenceTarget?, entries: Int, lapseUs: Int) {
            self.target = target
            self.entries = entries
            self.lapseUs = lapseUs
        }
    }

    /// The bin `[fromMinutes, toMinutes)`; a nil `toMinutes` is the bin after 60 minutes.
    public struct ElapsedBin: Equatable, Sendable {
        public let fromMinutes: Int
        public let toMinutes: Int?
        public let count: Int

        public init(fromMinutes: Int, toMinutes: Int?, count: Int) {
            self.fromMinutes = fromMinutes
            self.toMinutes = toMinutes
            self.count = count
        }
    }

    public struct Returns: Equatable, Sendable {
        public let returnedCount: Int
        public let returnedLapseUs: Int
        public let unreturnedCount: Int
        public let unreturnedLapseUs: Int

        public init(returnedCount: Int, returnedLapseUs: Int, unreturnedCount: Int, unreturnedLapseUs: Int) {
            self.returnedCount = returnedCount
            self.returnedLapseUs = returnedLapseUs
            self.unreturnedCount = unreturnedCount
            self.unreturnedLapseUs = unreturnedLapseUs
        }
    }

    public let period: EvidencePeriod
    public let labelID: UUID?
    public let sessionCount: Int
    public let composition: Composition
    public let entryTargets: [EvidenceTargetCount]
    public let distractions: [Distraction]
    public let previousFocusTargets: [EvidenceTargetCount]
    public let elapsedBinMinutes: Int
    public let elapsedBins: [ElapsedBin]
    public let returns: Returns
    public let insufficientEvidence: Bool

    public init(period: EvidencePeriod, labelID: UUID?, sessionCount: Int, composition: Composition,
                entryTargets: [EvidenceTargetCount], distractions: [Distraction],
                previousFocusTargets: [EvidenceTargetCount], elapsedBinMinutes: Int, elapsedBins: [ElapsedBin],
                returns: Returns, insufficientEvidence: Bool) {
        self.period = period
        self.labelID = labelID
        self.sessionCount = sessionCount
        self.composition = composition
        self.entryTargets = entryTargets
        self.distractions = distractions
        self.previousFocusTargets = previousFocusTargets
        self.elapsedBinMinutes = elapsedBinMinutes
        self.elapsedBins = elapsedBins
        self.returns = returns
        self.insufficientEvidence = insufficientEvidence
    }
}

public struct LapseContextEvidence: Equatable, Sendable {
    /// A previous-focus or first-lapse segment. Host and titles are for display only and are never stored.
    public struct Segment: Equatable, Sendable {
        public let target: EvidenceTarget?
        public let host: String?
        public let windowTitle: String?
        public let tabTitle: String?
        public let labelID: UUID?

        public init(target: EvidenceTarget?, host: String?, windowTitle: String?, tabTitle: String?, labelID: UUID?) {
            self.target = target
            self.host = host
            self.windowTitle = windowTitle
            self.tabTitle = tabTitle
            self.labelID = labelID
        }
    }

    public struct Item: Equatable, Sendable {
        public let focusSessionID: UUID
        public let startedAt: Date
        public let previousFocus: Segment?
        public let entry: Segment

        public init(focusSessionID: UUID, startedAt: Date, previousFocus: Segment?, entry: Segment) {
            self.focusSessionID = focusSessionID
            self.startedAt = startedAt
            self.previousFocus = previousFocus
            self.entry = entry
        }
    }

    public let period: EvidencePeriod
    public let labelID: UUID?
    public let entryTarget: String?
    public let items: [Item]

    public init(period: EvidencePeriod, labelID: UUID?, entryTarget: String?, items: [Item]) {
        self.period = period
        self.labelID = labelID
        self.entryTarget = entryTarget
        self.items = items
    }
}

public struct UsageEvidence: Equatable, Sendable {
    public struct App: Equatable, Sendable {
        public let bundleID: String
        public let displayName: String
        public let durationUs: Int

        public init(bundleID: String, displayName: String, durationUs: Int) {
            self.bundleID = bundleID
            self.displayName = displayName
            self.durationUs = durationUs
        }
    }

    public struct Target: Equatable, Sendable {
        public let target: EvidenceTarget
        public let durationUs: Int

        public init(target: EvidenceTarget, durationUs: Int) {
            self.target = target
            self.durationUs = durationUs
        }
    }

    public let period: EvidencePeriod
    public let apps: [App]
    public let targets: [Target]
    public let unknownAppUs: Int
    public let opaqueUs: Int
    public let observedUs: Int
    public let browserWithoutURLUs: Int

    public init(period: EvidencePeriod, apps: [App], targets: [Target], unknownAppUs: Int, opaqueUs: Int,
                observedUs: Int, browserWithoutURLUs: Int) {
        self.period = period
        self.apps = apps
        self.targets = targets
        self.unknownAppUs = unknownAppUs
        self.opaqueUs = opaqueUs
        self.observedUs = observedUs
        self.browserWithoutURLUs = browserWithoutURLUs
    }
}

public struct TargetTransitionsEvidence: Equatable, Sendable {
    public let period: EvidencePeriod
    public let count: Int
    public let shortDwellCount: Int

    public init(period: EvidencePeriod, count: Int, shortDwellCount: Int) {
        self.period = period
        self.count = count
        self.shortDwellCount = shortDwellCount
    }
}

/// Reads loosely typed evidence items through the generated schemas. An item of an unknown kind, or one that
/// does not match its schema, is skipped so the answer and the other evidence still show.
enum AgentEvidenceMapper {
    private struct Kind: Decodable {
        let kind: String
    }

    static func evidence(_ items: [OpenAPIValueContainer]) -> [AgentEvidence] {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let dates = MosemoDateTranscoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            try dates.decode(try decoder.singleValueContainer().decode(String.self))
        }
        return items.compactMap { item in
            guard let data = try? encoder.encode(item),
                  let kind = try? decoder.decode(Kind.self, from: data).kind else { return nil }
            switch kind {
            case "lapsePattern":
                return (try? decoder.decode(Components.Schemas.LapsePatternEvidenceResponse.self, from: data))
                    .flatMap(lapsePattern).map(AgentEvidence.lapsePattern)
            case "lapseContext":
                return (try? decoder.decode(Components.Schemas.LapseContextEvidenceResponse.self, from: data))
                    .flatMap(lapseContext).map(AgentEvidence.lapseContext)
            case "usage":
                return (try? decoder.decode(Components.Schemas.UsageEvidenceResponse.self, from: data))
                    .map(usage).map(AgentEvidence.usage)
            case "targetTransitions":
                return (try? decoder.decode(Components.Schemas.TargetTransitionsEvidenceResponse.self, from: data))
                    .map { .targetTransitions(.init(period: period($0.period), count: $0.count,
                                                    shortDwellCount: $0.shortDwellCount)) }
            default:
                return nil
            }
        }
    }

    private static func lapsePattern(_ response: Components.Schemas.LapsePatternEvidenceResponse) -> LapsePatternEvidence? {
        guard let labelID = optionalUUID(response.labelId) else { return nil }
        let composition = response.composition
        let returns = response.returns
        return LapsePatternEvidence(
            period: period(response.period),
            labelID: labelID,
            sessionCount: response.sessionCount,
            composition: .init(analysisUs: composition.analysisUs, focusUs: composition.focusUs,
                               lapseUs: composition.lapseUs, unclassifiedUs: composition.unclassifiedUs,
                               pendingUs: composition.pendingUs, opaqueUs: composition.opaqueUs,
                               unobservedUs: composition.unobservedUs, lapseCount: composition.lapseCount),
            entryTargets: response.entryTargets.map { .init(target: $0.target.map(target), count: $0.count) },
            distractions: response.distractions.map {
                .init(target: $0.target.map(target), entries: $0.entries, lapseUs: $0.lapseUs)
            },
            previousFocusTargets: response.previousFocusTargets.map { .init(target: $0.target.map(target), count: $0.count) },
            elapsedBinMinutes: response.elapsed.binMinutes,
            elapsedBins: response.elapsed.bins.map {
                .init(fromMinutes: $0.fromMinutes, toMinutes: $0.toMinutes, count: $0.count)
            },
            returns: .init(returnedCount: returns.returnedCount, returnedLapseUs: returns.returnedLapseUs,
                           unreturnedCount: returns.unreturnedCount, unreturnedLapseUs: returns.unreturnedLapseUs),
            insufficientEvidence: response.insufficientEvidence)
    }

    private static func lapseContext(_ response: Components.Schemas.LapseContextEvidenceResponse) -> LapseContextEvidence? {
        guard let labelID = optionalUUID(response.labelId) else { return nil }
        var items: [LapseContextEvidence.Item] = []
        for item in response.items {
            guard let focusSessionID = UUID(uuidString: item.focusSessionId),
                  let entry = segment(item.entry) else { return nil }
            var previousFocus: LapseContextEvidence.Segment?
            if let previous = item.previousFocus {
                guard let mapped = segment(previous) else { return nil }
                previousFocus = mapped
            }
            items.append(.init(focusSessionID: focusSessionID, startedAt: item.startedAt,
                               previousFocus: previousFocus, entry: entry))
        }
        return LapseContextEvidence(period: period(response.period), labelID: labelID,
                                    entryTarget: response.entryTarget, items: items)
    }

    private static func segment(_ response: Components.Schemas.EvidenceSegmentResponse) -> LapseContextEvidence.Segment? {
        guard let labelID = optionalUUID(response.labelId) else { return nil }
        return .init(target: response.target.map(target), host: response.host, windowTitle: response.windowTitle,
                     tabTitle: response.tabTitle, labelID: labelID)
    }

    private static func usage(_ response: Components.Schemas.UsageEvidenceResponse) -> UsageEvidence {
        UsageEvidence(
            period: period(response.period),
            apps: response.apps.map { .init(bundleID: $0.bundleId, displayName: $0.displayName, durationUs: $0.durationUs) },
            targets: response.targets.map { .init(target: target($0.target), durationUs: $0.durationUs) },
            unknownAppUs: response.unknownAppUs,
            opaqueUs: response.opaqueUs,
            observedUs: response.observedUs,
            browserWithoutURLUs: response.browserWithoutUrlUs)
    }

    private static func period(_ response: Components.Schemas.EvidencePeriodResponse) -> EvidencePeriod {
        EvidencePeriod(from: response.from, to: response.to)
    }

    private static func target(_ response: Components.Schemas.EvidenceTargetResponse) -> EvidenceTarget {
        EvidenceTarget(kind: response.kind == .site ? .site : .app, key: response.key, displayName: response.displayName)
    }

    /// `.some(nil)` for a null id, `nil` for an id that is not a UUID.
    private static func optionalUUID(_ value: String?) -> UUID?? {
        guard let value else { return .some(nil) }
        return UUID(uuidString: value).map { .some($0) }
    }
}
