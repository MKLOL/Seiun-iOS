// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import Textual

/// The same saved notes appear in the paused player and in translation history.
struct VideoStudyNotes: View {
    let markdown: String

    var body: some View {
        StructuredText(markdown, parser: VideoStudyNotesParser())
            .textual.tableStyle(VideoWordTable())
            .textual.structuredTextStyle(
                HoshiMarkdownStyle(useUniformTextSize: AiChatSettingsStore.shared.useUniformMarkdownTextSize)
            )
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A single header rule, as in the original viewer. Filling the gaps between
/// measured text bounds produces wide bands beside short, single-line rows.
private struct VideoWordTable: StructuredText.TableStyle {
    func makeBody(configuration: Configuration) -> some View {
        Overflow { state in
            let compact = (state.containerWidth ?? .infinity) < 465
            // Leave a little space for the grid to round each column to whole pixels.
            let width = state.containerWidth.map { max(0, $0 - 20) }
            FittingTable(width: width) {
                configuration.label
                    .textual.tableCellStyle(VideoWordCell(compact: compact))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(minWidth: width, alignment: .leading)
            .textual.tableOverlay { layout in
                if layout.numberOfRows > 1 {
                    let ruleY = (layout.rowBounds(0).maxY + layout.rowBounds(1).minY) / 2
                    Divider().offset(y: ruleY)
                }
            }
            .padding(8)
        }
        .textual.tableCellSpacing(horizontal: 9, vertical: 10)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        .textual.blockSpacing(.fontScaled(top: 0.75, bottom: 0.75))
    }
}

private struct VideoWordCell: StructuredText.TableCellStyle {
    let compact: Bool

    func makeBody(configuration: Configuration) -> some View {
        let header = configuration.row == 0
        let word = configuration.column == 0
        // Keep the Japanese and romanization readable, leaving the most room
        // for the definition. On phones only the table can scroll sideways.
        let minimum: CGFloat = switch configuration.column {
        case 0: compact ? 3.3 : 4.25
        case 1: compact ? 3.7 : 5.6
        case 2: compact ? 3.65 : 5.0
        case 3: compact ? 5.25 : 7.5
        default: 4
        }
        let size: CGFloat = compact ? (word ? 0.86 : 0.8) : (word ? 1 : 0.90)
        let label = StudyWordCell(content: configuration.label, row: configuration.row, word: word && !header)
        label
            .textual.fontScale(header ? 0.76 : size)
            .fontWeight(header ? .semibold : word ? .medium : .regular)
            .foregroundStyle(header ? .secondary : .primary)
            .textual.lineSpacing(.fontScaled(0.08))
            .fixedSize(horizontal: false, vertical: true)
            .textual.frame(minWidth: .fontScaled(minimum), alignment: .leading)
    }
}

private struct StudyWordCell: View {
    let content: StructuredText.TableCellStyleConfiguration.Label
    let row: Int
    let word: Bool
    @Environment(\.studyTableAction) private var action
    @State private var hovered = false

    var body: some View {
        if word, let action, let entry = action.rows[row] {
            // Textual installs a link gesture over every fragment, even plain
            // text. Keep its sizing and typography, but let one button own the
            // entire hit area, including the glyphs themselves.
            content
                .foregroundStyle(hovered ? Color.white : Color.seiunAccent)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .padding(.horizontal, 3)
                #if SEIUN_MAC_BUILD
                .frame(minWidth: 28, minHeight: 24)
                #else
                .frame(minWidth: 44, minHeight: 36)
                #endif
                .background(Color.seiunAccent.opacity(hovered ? 0.46 : 0.09),
                            in: RoundedRectangle(cornerRadius: 5))
                .overlay {
                    Button { action.select(entry) } label: {
                        Color.clear.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("study-table-word-\(row)")
                    .accessibilityLabel(Text(verbatim: entry.surface))
                    .accessibilityHint("Review for Anki")
                }
                .onHover { inside in
                    hovered = inside
                    action.hover(entry, inside)
                }
                .onDisappear { if hovered { action.hover(entry, false) } }
        } else {
            content
        }
    }
}

/// Offer the viewport to the grid, but report its actual width to the scroll
/// view when large text or additional columns need more room.
private struct FittingTable: Layout {
    let width: CGFloat?
    private var gridProposal: ProposedViewSize { ProposedViewSize(width: width, height: nil) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let grid = subviews.first else { return .zero }
        return grid.sizeThatFits(gridProposal)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: gridProposal)
    }
}
