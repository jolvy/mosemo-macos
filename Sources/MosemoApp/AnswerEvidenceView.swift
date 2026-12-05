import Charts
import MosemoAPI
import SwiftUI

/// Answer evidence cards in server order. Host and window/tab titles are only shown here, never stored.
struct AnswerEvidenceList: View {
    let evidence: [AgentEvidence]

    var body: some View {
        let cards = EvidenceCard.cards(from: evidence)
        if !cards.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(cards) { EvidenceCardView(card: $0) }
            }
        }
    }
}

private struct EvidenceCardView: View {
    let card: EvidenceCard

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(card.title).font(.headline)
                if case .lapsePattern(let pattern) = card.content, pattern.insufficientEvidence {
                    Text("근거 부족")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.12), in: Capsule())
                        .accessibilityIdentifier("chat-evidence-insufficient")
                }
                Spacer()
                Text(card.period).font(.caption).foregroundStyle(.secondary)
            }
            switch card.content {
            case .lapsePattern(let pattern): LapsePatternContent(card: pattern)
            case .lapseContext(let context): LapseContextContent(card: context)
            case .usage(let usage): UsageContent(card: usage)
            case .transitions(let facts): EvidenceFacts(facts: facts)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).stroke(.secondary.opacity(0.3)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-evidence-card")
    }
}

private struct LapsePatternContent: View {
    let card: LapsePatternCard

    var body: some View {
        EvidenceFacts(facts: card.summary)
        if let emptyMessage = card.emptyMessage {
            Text(emptyMessage).font(.callout).foregroundStyle(.secondary)
        } else {
            EvidenceSection("이탈이 시작된 곳") {
                EvidenceBarChart(rows: card.entryTargets, valueName: "건수") { "\($0)건" }
            }
            EvidenceSection("세션 시작 뒤 이탈까지") {
                Chart(card.elapsedBins) { bin in
                    BarMark(x: .value("구간", bin.label), y: .value("건수", bin.count))
                        .foregroundStyle(Color.mint)
                }
                .chartXScale(domain: card.elapsedBins.map(\.label))
                .frame(height: 140)
            }
            EvidenceSection("이탈 직전에 하던 것") {
                EvidenceTable(headers: ["대상", "건수"], rows: card.previousFocusTargets) { ["\($0.value)건"] }
            }
            EvidenceSection("이탈 중 들어간 곳") {
                EvidenceTable(headers: ["대상", "진입", "이탈 시간"], rows: card.distractions) {
                    ["\($0.value)회", EvidenceFormat.duration($0.secondValue ?? 0)]
                }
            }
        }
        Text(card.returns).font(.callout)
    }
}

private struct LapseContextContent: View {
    let card: LapseContextCard
    @State private var expanded = false

    var body: some View {
        if let emptyMessage = card.emptyMessage {
            Text(emptyMessage).font(.callout).foregroundStyle(.secondary)
        } else {
            Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    Text("이탈 시작")
                    Text("직전 집중")
                    Text("이탈 진입")
                }
                .font(.caption).foregroundStyle(.secondary)
                ForEach(card.visibleRows(expanded: expanded)) { row in
                    GridRow {
                        Text(row.startedAt).monospacedDigit()
                        cell(row.previousFocus)
                        cell(row.entry)
                    }
                    .font(.callout)
                }
            }
            if card.hasMore && !expanded {
                Button("더 보기") { expanded = true }
                    .buttonStyle(.borderless).font(.caption)
                    .accessibilityIdentifier("chat-evidence-more")
            }
        }
    }

    private func cell(_ cell: LapseContextCard.Cell) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(cell.title)
            if let detail = cell.detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }
}

private struct UsageContent: View {
    let card: UsageCard

    var body: some View {
        EvidenceFacts(facts: [.init(label: "전체 관찰 시간", value: card.observed)])
        EvidenceSection("많이 쓴 곳") {
            EvidenceBarChart(rows: card.targets, valueName: "시간") { EvidenceFormat.duration($0) }
        }
        EvidenceSection("앱") {
            EvidenceTable(headers: ["앱", "시간"], rows: card.apps) { [EvidenceFormat.duration($0.value)] }
        }
        ForEach(card.extraLines) { line in
            Text("\(line.label) \(line.value)").font(.callout).foregroundStyle(.secondary)
        }
    }
}

private struct EvidenceFacts: View {
    let facts: [EvidenceFact]

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 18) {
            ForEach(facts) { fact in
                VStack(alignment: .leading, spacing: 2) {
                    Text(fact.label).font(.caption).foregroundStyle(.secondary)
                    Text(fact.value).font(.callout.weight(.semibold)).monospacedDigit()
                }
            }
        }
    }
}

private struct EvidenceSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold))
            content
        }
    }
}

/// A horizontal bar chart in server order. Bars are keyed by row position so equal names stay apart.
private struct EvidenceBarChart: View {
    let rows: [EvidenceRankRow]
    let valueName: String
    let valueText: (Int) -> String

    var body: some View {
        if rows.isEmpty {
            Text("없음").font(.callout).foregroundStyle(.secondary)
        } else {
            Chart(rows) { row in
                BarMark(x: .value(valueName, row.value), y: .value("대상", String(row.id)))
                    .foregroundStyle(row.isRemainder ? Color.secondary : Color.mint)
                    .annotation(position: .trailing) {
                        Text(valueText(row.value)).font(.caption2).foregroundStyle(.secondary)
                    }
            }
            .chartYScale(domain: rows.map { String($0.id) })
            .chartYAxis {
                AxisMarks { value in
                    AxisValueLabel {
                        if let key = value.as(String.self), let row = rows.first(where: { String($0.id) == key }) {
                            Text(row.name).lineLimit(1)
                        }
                    }
                }
            }
            .chartXAxis(.hidden)
            .frame(height: CGFloat(rows.count) * 26 + 8)
        }
    }
}

private struct EvidenceTable: View {
    let headers: [String]
    let rows: [EvidenceRankRow]
    let values: (EvidenceRankRow) -> [String]

    var body: some View {
        if rows.isEmpty {
            Text("없음").font(.callout).foregroundStyle(.secondary)
        } else {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { index, header in
                        Text(header).gridColumnAlignment(index == 0 ? .leading : .trailing)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                ForEach(rows) { row in
                    GridRow {
                        Text(row.name).foregroundStyle(row.isRemainder ? .secondary : .primary)
                        ForEach(Array(values(row).enumerated()), id: \.offset) { _, value in
                            Text(value).monospacedDigit()
                        }
                    }
                    .font(.callout)
                }
            }
        }
    }
}
