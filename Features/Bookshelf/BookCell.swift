//
//  BookCell.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
import SwiftUI

struct BookCell: View {
    @Environment(UserConfig.self) var userConfig
    @State private var showDeleteConfirmation = false
    @State private var markReadConfirmation = false
    let book: BookMetadata
    var viewModel: BookshelfViewModel
    var currentShelf: String?
    var hideMove: Bool = false
    var onSelect: () -> Void
    var onMatch: () -> Void
    var isSelecting: Bool = false
    /// By ID: a sync can replace the book itself while books are being chosen.
    @Binding var selectedBooks: Set<UUID>
    
    private var isSelected: Bool {
        selectedBooks.contains(book.id)
    }
    
    var body: some View {
        Button {
            if isSelecting {
                withAnimation(.default.speed(2)) {
                    if isSelected {
                        selectedBooks.remove(book.id)
                    } else {
                        selectedBooks.insert(book.id)
                    }
                }
            } else {
                onSelect()
            }
        } label: {
            BookView(book: book, progress: viewModel.progress(for: book), pageLabel: viewModel.pageLabel(for: book), isSelected: isSelecting && isSelected, hasPretranslations: viewModel.pretranslatedBookIds.contains(book.id))
        }
        .buttonStyle(.plain)
        // While choosing books for a move or deletion, VoiceOver says which ones are chosen.
        .accessibilityAddTraits(isSelecting && isSelected ? .isSelected : [])
        .accessibilityIdentifier(book.resolvedContentType == .mokuro ? "manga-book-\(book.id.uuidString.lowercased())" : "book-\(book.id.uuidString.lowercased())")
        .contextMenu(isSelecting ? nil : ContextMenu {
            if !hideMove {
                Menu {
                    Button {
                        viewModel.moveBook(book.id, to: nil)
                    } label: {
                        Label("None", systemImage: "tray")
                    }
                    .disabled(currentShelf == nil)
                    ForEach(viewModel.shelves, id: \.name) { shelf in
                        Button {
                            viewModel.moveBook(book.id, to: shelf.name)
                        } label: {
                            Label(shelf.name, systemImage: "folder")
                        }
                        .disabled(shelf.name == currentShelf)
                    }
                } label: {
                    Label("Move", systemImage: "folder")
                }
            }
            
            if book.resolvedContentType == .epub && userConfig.enableSasayaki {
                Button {
                    onMatch()
                } label: {
                    Label("Match", systemImage: "waveform.badge.magnifyingglass")
                }
            }
            
            Button {
                markReadConfirmation = true
            } label: {
                Label("Mark Read", systemImage: "checkmark")
            }
            
            Button(role: .destructive) {
                showDeleteConfirmation = true
            } label: {
                Label("Delete", systemImage: "trash")
            }
        })
        .confirmationDialog(
            "Delete \"\(book.title ?? "")\"?",
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                viewModel.deleteBook(book)
            }
        }
        .confirmationDialog(
            "Mark \"\(book.title ?? "")\" as read?",
            isPresented: $markReadConfirmation,
            titleVisibility: .visible
        ) {
            Button("Confirm") {
                viewModel.markRead(book: book)
            }
        }
    }
}
