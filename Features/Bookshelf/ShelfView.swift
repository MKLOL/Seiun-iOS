//
//  ShelfView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI

/// Installed and cloud shelves share the same grid. The collapsed preview
/// shows exactly one row, even in a narrow window.
enum ShelfLayout {
    static let expanded = [GridItem(.adaptive(minimum: 152), spacing: 20, alignment: .top)]
    private nonisolated static let previewWidth: CGFloat = 80
    private nonisolated static let previewSpacing: CGFloat = 12
    static let compact = [GridItem(.adaptive(minimum: previewWidth), spacing: previewSpacing)]

    nonisolated static func previewCount(width: CGFloat) -> Int {
        max(1, Int((width + previewSpacing) / (previewWidth + previewSpacing)))
    }
}

struct ShelfHeading: View {
    let title: String
    let count: Int
    var expanded: Bool? = nil

    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.title2.bold()).lineLimit(1)
            Text(count, format: .number).font(.subheadline).foregroundStyle(Color.seiunMetadata)
            Spacer(minLength: 0)
            if let expanded {
                Image(systemName: "chevron.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

struct ShelfView: View {
    @State private var isCollapsed: Bool
    @State private var compactRowCount = 4
    var viewModel: BookshelfViewModel
    var section: ShelfSection
    var showTitle: Bool = true
    var isSelecting: Bool = false
    @Binding var selectedBooks: Set<UUID>
    let onOpen: (BookMetadata) -> Void
    var onMatch: (BookMetadata) -> Void
    
    init(
        viewModel: BookshelfViewModel,
        section: ShelfSection,
        showTitle: Bool = true,
        isSelecting: Bool = false,
        selectedBooks: Binding<Set<UUID>>,
        onOpen: @escaping (BookMetadata) -> Void,
        onMatch: @escaping (BookMetadata) -> Void
    ) {
        self.viewModel = viewModel
        self.section = section
        self.showTitle = showTitle
        self.isSelecting = isSelecting
        self._selectedBooks = selectedBooks
        self.onOpen = onOpen
        self.onMatch = onMatch
        self._isCollapsed = State(initialValue: !section.isReading)
    }
    
    var body: some View {
        VStack(spacing: 6) {
            if showTitle {
                if let shelf = section.shelf {
                    Button {
                        withAnimation(.default.speed(1.5)) {
                            isCollapsed.toggle()
                        }
                    } label: {
                        ShelfHeading(title: shelf.name, count: section.books.count, expanded: !isCollapsed)
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(isCollapsed ? "Collapsed" : "Expanded")
                } else {
                    ShelfHeading(title: String(localized: "Unshelved"), count: section.books.count)
                }
            }
            
            if isCollapsed && section.shelf != nil {
                LazyVGrid(columns: ShelfLayout.compact, spacing: 12) {
                    ForEach(section.books.prefix(compactRowCount)) { book in
                        Button {
                            withAnimation(.default.speed(1.5)) {
                                isCollapsed = false
                            }
                        } label: {
                            BookCover(book: book, hasPretranslations: viewModel.pretranslatedBookIds.contains(book.id))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier(book.resolvedContentType == .mokuro ? "manga-book-\(book.id.uuidString.lowercased())" : "book-\(book.id.uuidString.lowercased())")
                    }
                }
                .onGeometryChange(for: Int.self) { proxy in
                    ShelfLayout.previewCount(width: proxy.size.width)
                } action: { count in
                    compactRowCount = count
                }
            } else {
                LazyVGrid(columns: ShelfLayout.expanded, spacing: 22) {
                    ForEach(section.books) { book in
                        BookCell(
                            book: book,
                            viewModel: viewModel,
                            currentShelf: section.shelf?.name,
                            hideMove: section.isReading,
                            onSelect: { onOpen(book) },
                            onMatch: { onMatch(book) },
                            isSelecting: isSelecting,
                            selectedBooks: $selectedBooks
                        )
                        .disabled(FirstLaunchSetup.shared.isOpening && book.id == WelcomeManga.registeredID)
                    }
                }
            }
        }
    }
}
