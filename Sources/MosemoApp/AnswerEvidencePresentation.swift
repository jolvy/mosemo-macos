import Foundation
import MosemoAPI

/// Display rules for answer evidence. Values come from the server as they are; nothing is recalculated
/// except the 「그 밖 N개」 sums of the shortened rankings.
enum EvidenceFormat {
    static let unknownApp = "앱 미확인"
    static let noPreviousFocusOrUnknownApp = "직전 집중 없음·앱 미확인"
    static let noPreviousFocus = "직전 집중 없음"

    /// Floors microseconds to minutes: 「0분」, 「1분 미만」, 「N분」 or 「N시간 M분」.
    static func duration(_ microseconds: Int) -> String {
        guard microseconds > 0 else { return "0분" }
        let minutes = microseconds / 60_000_000
        if minutes == 0 { return "1분 미만" }
        if minutes < 60 { return "\(minutes)분" }
        return "\(minutes / 60)시간 \(minutes % 60)분"
    }

    static func elapsedBin(fromMinutes: Int, toMinutes: Int?) -> String {
        guard let toMinutes else { return "\(fromMinutes)분 이후" }
        return "\(fromMinutes)–\(toMinutes)분"
    }

    static func period(_ period: EvidencePeriod) -> String {
        "\(period.from) ~ \(period.to)"
    }

    static func target(_ target: EvidenceTarget?, whenNil: String = unknownApp) -> String {
        target?.displayName ?? whenNil
    }
}

/// One row of a shortened ranking. `id` is the row position, so equal names stay separate rows.
struct EvidenceRankRow: Equatable, Identifiable {
    let id: Int
    let name: String
    let value: Int
    var secondValue: Int?
    var isRemainder = false
}

enum EvidenceRanking {
    static let visibleCount = 5

    /// Server order; the first five rows, then one 「그 밖 N개」 row that sums each value of the rest.
    static func rows<Item>(_ items: [Item], name: (Item) -> String, value: (Item) -> Int,
                           secondValue: ((Item) -> Int)? = nil) -> [EvidenceRankRow] {
        var rows = items.prefix(visibleCount).enumerated().map { index, item in
            EvidenceRankRow(id: index, name: name(item), value: value(item), secondValue: secondValue?(item))
        }
        let rest = items.dropFirst(visibleCount)
        if !rest.isEmpty {
            rows.append(EvidenceRankRow(
                id: visibleCount, name: "그 밖 \(rest.count)개", value: rest.reduce(0) { $0 + value($1) },
                secondValue: secondValue.map { second in rest.reduce(0) { $0 + second($1) } }, isRemainder: true))
        }
        return rows
    }

    static func targetCounts(_ items: [EvidenceTargetCount], whenNil: String = EvidenceFormat.unknownApp) -> [EvidenceRankRow] {
        rows(items, name: { EvidenceFormat.target($0.target, whenNil: whenNil) }, value: \.count)
    }

    /// `value` is the entry count and `secondValue` the lapse time.
    static func distractions(_ items: [LapsePatternEvidence.Distraction]) -> [EvidenceRankRow] {
        rows(items, name: { EvidenceFormat.target($0.target) }, value: \.entries, secondValue: \.lapseUs)
    }
}

struct EvidenceFact: Equatable, Identifiable {
    let label: String
    let value: String
    var id: String { label }
}

struct EvidenceBin: Equatable, Identifiable {
    let label: String
    let count: Int
    var id: String { label }
}

struct LapsePatternCard: Equatable {
    static let noLapses = "이 기간에 집중 이탈이 없습니다."

    let insufficientEvidence: Bool
    let summary: [EvidenceFact]
    /// Set when there were no lapses; the charts and tables are not shown then.
    let emptyMessage: String?
    let entryTargets: [EvidenceRankRow]
    let elapsedBins: [EvidenceBin]
    let previousFocusTargets: [EvidenceRankRow]
    let distractions: [EvidenceRankRow]
    let returns: String

    init(_ evidence: LapsePatternEvidence) {
        let composition = evidence.composition
        insufficientEvidence = evidence.insufficientEvidence
        summary = [
            .init(label: "세션", value: "\(evidence.sessionCount)개"),
            .init(label: "이탈", value: "\(composition.lapseCount)건"),
            .init(label: "이탈 시간", value: EvidenceFormat.duration(composition.lapseUs)),
            .init(label: "판정 대기", value: EvidenceFormat.duration(composition.pendingUs)),
        ]
        emptyMessage = composition.lapseCount == 0 ? Self.noLapses : nil
        entryTargets = EvidenceRanking.targetCounts(evidence.entryTargets)
        elapsedBins = evidence.elapsedBins.map {
            .init(label: EvidenceFormat.elapsedBin(fromMinutes: $0.fromMinutes, toMinutes: $0.toMinutes), count: $0.count)
        }
        previousFocusTargets = EvidenceRanking.targetCounts(
            evidence.previousFocusTargets, whenNil: EvidenceFormat.noPreviousFocusOrUnknownApp)
        distractions = EvidenceRanking.distractions(evidence.distractions)
        let returns = evidence.returns
        self.returns = "복귀 \(returns.returnedCount)건 · \(EvidenceFormat.duration(returns.returnedLapseUs)), "
            + "복귀하지 않음 \(returns.unreturnedCount)건 · \(EvidenceFormat.duration(returns.unreturnedLapseUs))"
    }
}

struct LapseContextCard: Equatable {
    static let noItems = "해당하는 이탈이 없습니다."
    static let collapsedCount = 10

    struct Cell: Equatable {
        let title: String
        /// Host and title (tab title first), leaving out missing values; nil when both are missing.
        let detail: String?
    }

    struct Row: Equatable, Identifiable {
        let id: Int
        let startedAt: String
        let previousFocus: Cell
        let entry: Cell
    }

    let rows: [Row]

    init(_ evidence: LapseContextEvidence, timeZone: TimeZone = .current) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "M월 d일 HH:mm"
        rows = evidence.items.enumerated().map { index, item in
            Row(id: index, startedAt: formatter.string(from: item.startedAt),
                previousFocus: item.previousFocus.map(Self.cell) ?? Cell(title: EvidenceFormat.noPreviousFocus, detail: nil),
                entry: Self.cell(item.entry))
        }
    }

    var emptyMessage: String? { rows.isEmpty ? Self.noItems : nil }
    var hasMore: Bool { rows.count > Self.collapsedCount }

    func visibleRows(expanded: Bool) -> [Row] {
        expanded ? rows : Array(rows.prefix(Self.collapsedCount))
    }

    private static func cell(_ segment: LapseContextEvidence.Segment) -> Cell {
        let detail = [segment.host, segment.tabTitle ?? segment.windowTitle].compactMap { $0 }.joined(separator: " · ")
        return Cell(title: EvidenceFormat.target(segment.target), detail: detail.isEmpty ? nil : detail)
    }
}

struct UsageCard: Equatable {
    let observed: String
    let targets: [EvidenceRankRow]
    let apps: [EvidenceRankRow]
    /// Only the values that are not zero.
    let extraLines: [EvidenceFact]

    init(_ evidence: UsageEvidence) {
        observed = EvidenceFormat.duration(evidence.observedUs)
        targets = EvidenceRanking.rows(evidence.targets, name: { $0.target.displayName }, value: \.durationUs)
        apps = EvidenceRanking.rows(evidence.apps, name: \.displayName, value: \.durationUs)
        extraLines = [
            ("앱 미확인", evidence.unknownAppUs),
            ("내용을 가린 활동", evidence.opaqueUs),
            ("사이트를 알 수 없는 브라우저 시간", evidence.browserWithoutURLUs),
        ].filter { $0.1 != 0 }.map { EvidenceFact(label: $0.0, value: EvidenceFormat.duration($0.1)) }
    }
}

struct EvidenceCard: Identifiable, Equatable {
    enum Content: Equatable {
        case lapsePattern(LapsePatternCard)
        case lapseContext(LapseContextCard)
        case usage(UsageCard)
        case transitions([EvidenceFact])
    }

    let id: Int
    let title: String
    let period: String
    let content: Content

    static func cards(from evidence: [AgentEvidence], timeZone: TimeZone = .current) -> [EvidenceCard] {
        evidence.enumerated().map { index, item in
            switch item {
            case .lapsePattern(let value):
                EvidenceCard(id: index, title: "이탈 패턴", period: EvidenceFormat.period(value.period),
                             content: .lapsePattern(.init(value)))
            case .lapseContext(let value):
                EvidenceCard(id: index, title: "이탈 직전 문맥", period: EvidenceFormat.period(value.period),
                             content: .lapseContext(.init(value, timeZone: timeZone)))
            case .usage(let value):
                EvidenceCard(id: index, title: "사용 시간", period: EvidenceFormat.period(value.period),
                             content: .usage(.init(value)))
            case .targetTransitions(let value):
                EvidenceCard(id: index, title: "전환", period: EvidenceFormat.period(value.period),
                             content: .transitions([
                                 .init(label: "전환", value: "\(value.count)회"),
                                 .init(label: "5초 미만 머문 뒤 전환", value: "\(value.shortDwellCount)회"),
                             ]))
            }
        }
    }
}
