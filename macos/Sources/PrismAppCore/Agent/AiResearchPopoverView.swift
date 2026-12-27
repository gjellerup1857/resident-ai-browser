import PrismCoreService
import SwiftUI

/// Lightweight native SwiftUI popover presenting Semantic Reader summaries,
/// `@active_tab` × `@sidepanel` comparison tables, and clickable `[來源 N]` citation pills.
///
/// Follows AGENTS.md §1: SwiftUI is permitted exclusively for Settings and Popovers.
public struct AiResearchPopoverView: View {
    @ObservedObject private var controller: AiReaderResearchController

    public init(controller: AiReaderResearchController) {
        self.controller = controller
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            actionButtonsSection

            if let errorMessage = controller.lastErrorMessage {
                errorBanner(errorMessage)
            }

            if let report = controller.currentReport {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(report.title)
                            .font(.subheadline.weight(.semibold))

                        if !report.comparisonRows.isEmpty {
                            comparisonTableSection(report.comparisonRows, citations: report.citations)
                        } else {
                            Text(report.summaryMarkdown)
                                .font(.caption)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if !report.citations.isEmpty {
                            citationsSection(report.citations)
                        }
                    }
                }
                .frame(maxHeight: 340)
            } else if controller.lastErrorMessage == nil {
                emptyStateSection
            }
        }
        .padding(16)
        .frame(width: 440)
    }

    private var headerSection: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text("AI 閱讀與跨頁深度研究")
                    .font(.headline)
                Text("Semantic Reader · @active_tab × @sidepanel")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if controller.isLoading {
                ProgressView()
                    .controlSize(.small)
            }
        }
    }

    private var actionButtonsSection: some View {
        HStack(spacing: 8) {
            Button {
                _ = try? controller.summarizePage()
            } label: {
                Label("單頁摘要", systemImage: "doc.text.magnifyingglass")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(controller.isLoading)

            Button {
                _ = try? controller.compareActiveTabAndSidePanel()
            } label: {
                Label("跨頁比對 @sidepanel", systemImage: "rectangle.split.2x1")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(controller.isLoading)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "shield.lefthalf.filled.trianglebadge.exclamationmark")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
    }

    private func comparisonTableSection(
        _ rows: [ResearchComparisonRow],
        citations: [ResearchCitation]
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("維度")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 68, alignment: .leading)
                Text("主分頁 (@active_tab)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("側邊欄 (@sidepanel)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))

            ForEach(rows) { row in
                HStack(alignment: .top, spacing: 8) {
                    Text(row.dimension)
                        .font(.caption.weight(.medium))
                        .frame(width: 68, alignment: .leading)

                    comparisonCell(
                        text: row.activeTabValue,
                        citationIndex: row.activeTabCitationIndex,
                        citations: citations
                    )

                    comparisonCell(
                        text: row.sidePanelValue,
                        citationIndex: row.sidePanelCitationIndex,
                        citations: citations
                    )
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    private func comparisonCell(
        text: String,
        citationIndex: Int,
        citations: [ResearchCitation]
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            if let citation = citations.first(where: { $0.index == citationIndex }) {
                citationPillButton(citation)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func citationsSection(_ citations: [ResearchCitation]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("引用來源（點擊自動切頁並反白原文）")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(citations) { citation in
                HStack(alignment: .top, spacing: 8) {
                    citationPillButton(citation)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(citation.targetKind == .sidePanel ? "@sidepanel" : "@active_tab")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text("·")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(citation.title)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Text(citation.excerpt)
                            .font(.caption)
                            .lineLimit(2)
                            .foregroundStyle(.primary)
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    controller.activeCitation?.index == citation.index
                        ? Color.accentColor.opacity(0.14)
                        : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6)
                )
            }
        }
    }

    private func citationPillButton(_ citation: ResearchCitation) -> some View {
        let isHighlighted = (controller.activeCitation?.index == citation.index)
        return Button {
            controller.navigateToCitation(citation)
        } label: {
            Text(citation.markerText)
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    isHighlighted ? Color.accentColor : Color.accentColor.opacity(0.16),
                    in: Capsule()
                )
                .foregroundStyle(isHighlighted ? Color.white : Color.accentColor)
        }
        .buttonStyle(.plain)
    }

    private var emptyStateSection: some View {
        Text("點擊「單頁摘要」取得精簡 Reader Markdown，或點擊「跨頁比對 @sidepanel」對照主分頁與側邊欄內容並附可跳轉的 [來源 N] 引用。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
