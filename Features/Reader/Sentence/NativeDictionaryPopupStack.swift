import SwiftUI

/// Shared nested dictionary cards for search, sentence mode, podcasts and video.
struct NativeDictionaryPopupStack: View {
    @Environment(\.videoMiningContext) private var videoMiningContext
    let userConfig: UserConfig
    @Binding var popups: [PopupItem]
    let screenSize: CGSize
    var coverURL: URL? = nil
    var documentTitle: String? = nil
    var sentenceAudio: (@MainActor () async -> Data?)? = nil
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    let onTextSelected: (SelectionData) async -> Int?
    let onDismiss: () -> Void
    let onCloseChildren: (Int) -> Void

    func select(_ selection: SelectionData, in id: UUID) async -> Int? {
        guard !Task.isCancelled, let index = popups.visiblePopupIndex(id) else { return nil }
        onCloseChildren(index)
        return await onTextSelected(selection)
    }

    func dismissPopup(_ id: UUID) {
        guard let index = popups.visiblePopupIndex(id) else { return }
        if index == 0 {
            onDismiss()
        } else {
            var kept = Array(popups.prefix(index))
            kept[index - 1].clearSelection.toggle()
            popups = kept
            onCloseChildren(index - 1)
        }
    }

    var body: some View {
        ForEach(popups) { popup in
            let popupId = popup.id
            PopupView(
                userConfig: userConfig,
                isVisible: .constant(popup.showPopup),
                selectionData: popup.currentSelection,
                lookupResults: popup.lookupResults,
                dictionaryStyles: popup.dictionaryStyles,
                screenSize: screenSize,
                isVertical: popup.isVertical,
                isFullWidth: popup.isFullWidth,
                topInset: topInset,
                bottomInset: bottomInset,
                coverURL: coverURL,
                documentTitle: documentTitle,
                // Video mining keeps the paused line and frame across nested lookups.
                // In a reader or podcast the child definition is a separate sentence.
                sentenceAudio: videoMiningContext != nil || popups.first?.id == popupId ? sentenceAudio : nil,
                clearSelection: popup.clearSelection,
                onTextSelected: { await select($0, in: popupId) },
                onTapOutside: {
                    if let index = popups.visiblePopupIndex(popupId) {
                        onCloseChildren(index)
                    }
                },
                onSwipeDismiss: { dismissPopup(popupId) }
            )
            .zIndex(Double(100 + (popups.visiblePopupIndex(popupId) ?? 0)))
        }
    }
}
