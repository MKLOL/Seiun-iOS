//
//  BookView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI

struct BookView: View {
    let book: BookMetadata
    let progress: Double
    /// When set (mokuro books), shown in place of the percentage label.
    var pageLabel: String? = nil
    var isSelected: Bool = false
    var hasPretranslations: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            BookCover(
                book: book,
                isFinished: fraction >= 0.999,
                isSelected: isSelected,
                hasPretranslations: hasPretranslations
            )

            Text(book.title ?? "")
                .font(.callout.weight(.semibold))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    progressBar.frame(minWidth: 32)
                    progressLabel.fixedSize()
                }
                VStack(alignment: .leading, spacing: 5) {
                    progressBar
                    progressLabel
                }
            }
        }
        .contentShape(Rectangle())
    }

    private var fraction: Double {
        progress.isFinite ? min(1, max(0, progress)) : 0
    }

    private var progressBar: some View {
        ProgressView(value: fraction)
            .tint(Color.seiunAccent)
    }

    private var progressLabel: some View {
        Text(pageLabel ?? String(format: "%.1f%%", fraction * 100))
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(Color.seiunMetadata)
    }
}

extension View {
    func shelfArtwork() -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return clipShape(shape)
            .contentShape(shape)
            .overlay { shape.strokeBorder(.primary.opacity(0.1), lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.12), radius: 3, y: 2)
    }
}

struct BookCover: View {
    let book: BookMetadata
    var isFinished: Bool = false
    var isSelected: Bool = false
    var hasPretranslations: Bool = false
    
    private let coverAspectRatio: CGFloat = 0.709
    
    // The installed sample has its own shelf art. A Files import keeps its original cover.
    var showsTutorialCover: Bool {
        book.resolvedContentType == .mokuro && book.title == "Seiun Welcome" && book.id == WelcomeManga.registeredID
    }

    @ViewBuilder private var artwork: some View {
        if showsTutorialCover {
            Color(red: 2 / 255, green: 9 / 255, blue: 30 / 255)
                .aspectRatio(coverAspectRatio, contentMode: .fit)
                .overlay {
                    GeometryReader { frame in
                        VStack(spacing: 0) {
                            Image("SeiunMark")
                                .resizable()
                                .frame(width: frame.size.width, height: frame.size.width)
                                .accessibilityHidden(true)
                            Text("Tutorial")
                                .font(.system(size: frame.size.width * 0.15, weight: .bold, design: .serif))
                                .foregroundStyle(Color(red: 1, green: 0.96, blue: 0.89))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
        } else {
            CoverImage(url: book.coverURL, maxPixelSize: 768) { image in
                Color.clear
                    .aspectRatio(coverAspectRatio, contentMode: .fit)
                    .overlay { image.resizable().scaledToFill() }
            } placeholder: {
                Color.gray.opacity(0.3)
                    .aspectRatio(coverAspectRatio, contentMode: .fit)
            }
        }
    }

    var body: some View {
        artwork
            .shelfArtwork()
            .overlay(alignment: .topTrailing) {
                if isSelected {
                    checkmark(color: .seiunAccent)
                        .padding(6)
                }
            }
            .overlay(alignment: .topLeading) {
                if hasPretranslations {
                    Image(systemName: "translate")
                        .font(.system(size: 14, weight: .semibold))
                        .padding(5)
                        .background(.regularMaterial, in: Circle())
                        .padding(6)
                        .accessibilityLabel("Offline translations available")
                        .accessibilityIdentifier("book-pretranslation-badge")
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !isSelected, isFinished {
                    checkmark(color: .gray)
                        .padding(6)
                }
            }
    }
    
    private func checkmark(color: Color) -> some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.system(size: 22))
            .foregroundStyle(isSelected ? Color.seiunOnAccent : .white, color)
    }
}
