// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import UniformTypeIdentifiers

/// Preserve each cover's space while reading disk or Book Sync, so an arriving
/// image cannot move a transfer button under the reader's finger.
struct VideoShowShelf<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ViewBuilder let content: () -> Content

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 245 : 126, maximum: typeSize.isAccessibilitySize ? 340 : 215),
                                    spacing: 16, alignment: .top)], alignment: .leading, spacing: 20) {
            content()
        }
        .padding(.vertical, 4)
        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }
}

struct VideoShowTile<Action: View>: View {
    let artwork: VideoShowArtwork
    let show: String
    let name: String
    let caption: String
    let identifier: String
    var remote = true
    let open: () -> Void
    @ViewBuilder let action: () -> Action

    private struct LoadID: Equatable {
        let show: String
        let connection: UInt64
        let refresh: UInt64?
    }

    var body: some View {
        let cover = artwork.image(for: show)
        VStack(alignment: .leading, spacing: 5) {
            Button(action: open) {
                Rectangle()
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
                    .aspectRatio(0.70, contentMode: .fit)
                    .overlay {
                        if let cover {
                            Image(uiImage: cover)
                                .resizable().scaledToFill()
                        } else {
                            VStack(spacing: 12) {
                                Image(systemName: "folder.fill").font(.largeTitle).foregroundStyle(.tint)
                                Text(name).font(.headline).multilineTextAlignment(.center)
                            }
                            .padding(10)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open show \(name)")
            .accessibilityValue(cover == nil ? "Folder" : "Cover artwork")
            .accessibilityIdentifier(identifier)
            HStack(spacing: 2) {
                Text(caption).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                action()
            }
        }
        .task(id: LoadID(show: show, connection: HttpSyncSettingsStore.shared.currentConfig().generation,
                         refresh: remote ? artwork.refreshID : nil)) {
            await artwork.load(show, remote: remote)
        }
    }
}

/// Choosing a file affects only this device until the reader explicitly publishes it.
struct VideoShowArtworkMenu: View {
    let artwork: VideoShowArtwork
    let show: String
    var remote = true
    @State private var importing = false
    @State private var confirming = false
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        Menu {
            Button("Choose artwork…", systemImage: "photo") { importing = true }
            if artwork.hasLocal(show) {
                if HttpSyncSettingsStore.shared.isConfigured {
                    Button("Upload artwork…", systemImage: "icloud.and.arrow.up") { confirming = true }
                }
                Button("Remove local artwork", systemImage: "trash", role: .destructive) {
                    perform {
                        try artwork.removeLocal(show)
                        await artwork.load(show, remote: remote)
                    }
                }
            }
        } label: {
            if busy { ProgressView() } else { Label("Show artwork", systemImage: "photo.on.rectangle") }
        }
        .accessibilityIdentifier("video-show-artwork")
        .disabled(busy)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image]) { result in
            perform { try await artwork.choose(result.get(), for: show) }
        }
        .confirmationDialog("Replace this show’s artwork in Book Sync?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Upload to Book Sync") {
                perform {
                    try await artwork.upload(show)
                    message = "Artwork uploaded to Book Sync."
                }
            }
        }
        .alert("Show artwork", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: { Text(message ?? "") }
        .task { await artwork.load(show, remote: false) }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        busy = true
        Task {
            defer { busy = false }
            do { try await operation() }
            catch is CancellationError { }
            catch { message = error.localizedDescription }
        }
    }
}
