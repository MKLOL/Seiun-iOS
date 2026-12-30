//
//  BookshelfView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import EPUBKit
import UniformTypeIdentifiers

struct BookshelfView: View {
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.horizontalSizeClass) private var contentSizeClass
    @Environment(UserConfig.self) private var userConfig
    @State private var viewModel = BookshelfViewModel()
    @State private var readerWindow = ReaderWindow()
    @State private var privateLibrary = HttpSyncSettingsStore.shared
    @State private var showDictionaries = false
    @State private var showAnkiSettings = false
    @State private var showAppearance = false
    @State private var showAdvanced = false
    @State private var showAbout = false
    @State private var showShelfManagement = false
    @State private var showMangaURL = false
    @State private var downloadedManga: URL?
    @State private var selectedTab = 0
    @State private var focusDictionarySearch = false
    @State private var setInitialTab = false
    @State private var navigationPath = NavigationPath()
    @State private var dictionaryRoute = DictionaryRoute()
    @State private var isSelecting = false
    @State private var selectedBooks = Set<UUID>()
    @State private var importingAnkiBackup: URL?
    @State private var showBulkDeleteConfirmation = false
    @State private var sasayakiBook: BookMetadata?
    @Binding var pendingImportURLs: [URL]
    @Binding var pendingLookup: String?
    @Binding var pendingTab: Int?
    @Binding var pendingTutorialBook: BookMetadata?

    // A Books restore replaces the library without changing the device's defaults.
    // Ignore unrelated shelf changes and wait for the welcome sheet to dismiss.
    private var welcomeSampleIDs: Set<UUID>? {
        guard !FirstLaunchSetup.shared.isBlockingPresentation else { return nil }
        // Earlier bundled samples had a local receipt but no metadata flag.
        let registered = WelcomeManga.registeredID
        return Set(viewModel.books.compactMap { $0.isBundledSample == true || $0.id == registered ? $0.id : nil })
    }
    
    // An image-only archive suspends until the shelf can present its OCR prompt. Wait for
    // welcome and any sample reader to finish dismissing before starting an Open In request.
    private var readyImportURL: URL? {
        guard let first = pendingImportURLs.first,
              !FirstLaunchSetup.shared.isBlockingPresentation, !FirstLaunchSetup.shared.isOpening,
              pendingTutorialBook == nil,
              !readerWindow.isPresenting, viewModel.importBooksProgress == nil,
              !viewModel.shouldShowError, !viewModel.shouldShowSuccess else { return nil }
        return first
    }

    private func importDownloadedManga() {
        // Wait until the sheet is gone so the recognition prompt can appear immediately.
        guard let url = downloadedManga else { return }
        downloadedManga = nil
        viewModel.importMangaBundles(result: .success([url]))
    }

    private var tabs: some View {
        TabView(selection: Binding(get: { selectedTab }, set: { newTab in
            if newTab == 1 && selectedTab == 1 {
                focusDictionarySearch.toggle()
            }
            selectedTab = newTab
        })) {
            Tab("Books", systemImage: "books.vertical", value: 0) {
                NavigationStack(path: $navigationPath) {
                    ScrollView {
                        VStack(spacing: contentSizeClass == .regular ? 24 : 20) {
                            let sections = viewModel.shelfSections(sortedBy: userConfig.bookshelfSortOption, showReading: userConfig.bookshelfShowReading)
                            if viewModel.books.isEmpty && !(privateLibrary.isConfigured && HttpSyncCloudBooks.shared.hasRecords) {
                                ContentUnavailableView {
                                    Label("No Books", systemImage: "books.vertical")
                                } description: {
                                    Text("Use the \(Image(systemName: "plus")) button to import a manga ZIP, CBZ or folder from Files, or paste a link to a ZIP or CBZ.")
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.top, 160)
                            } else {
                                ForEach(sections) { section in
                                    if section.books.count > 0 {
                                        ShelfView(
                                            viewModel: viewModel,
                                            section: section,
                                            showTitle: sections.count > 1,
                                            isSelecting: isSelecting,
                                            selectedBooks: $selectedBooks,
                                            onOpen: { openBook($0) },
                                            onMatch: { sasayakiBook = $0 }
                                        )
                                    }
                                }
                            }
                            if privateLibrary.isConfigured {
                                CloudBookshelfView(installedBooks: viewModel.books, sortOption: userConfig.bookshelfSortOption)
                            }
                        }
                        .padding(.horizontal, contentSizeClass == .regular ? 30 : 20)
                        .padding(.vertical, 10)
                    }
                    // iPadOS looks for something to give the keyboard focus after every change on the
                    // screen. Books are not offered for it, so it went through every one of them in
                    // vain, for 40 ms at a time while scrolling. It stops at a shelf that can take
                    // the focus. Full Keyboard Access does not use this focus and reaches every book.
                    .focusable(interactions: .activate)
                    .focusEffectDisabled()
                    .seiunBackground()
                    .navigationTitle("Books")
                    .scrollIndicators(.hidden)
                    .toolbar {
                        toolbarContent
                    }
                    .onAppear {
                        viewModel.loadBooks()
                    }
                    .task(id: welcomeSampleIDs) {
                        if let ids = welcomeSampleIDs,
                           await FirstLaunchSetup.shared.addWelcomeIfNeeded(restoredIDs: ids) {
                            viewModel.loadBooks()
                        }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .hoshiLibraryChanged)) { _ in
                        // A downloaded manga moves from Not downloaded onto its shelf.
                        withAnimation(.snappy) { viewModel.loadBooks() }
                    }
                    .fileImporter(
                        isPresented: $viewModel.isImporting,
                        allowedContentTypes: [UTType(filenameExtension: "cbz") ?? .data, .zip, .folder],
                        allowsMultipleSelection: true,
                        onCompletion: viewModel.importMangaBundles
                    )
                    .fileImporter(
                        isPresented: $viewModel.isImportingEpub,
                        allowedContentTypes: [.epub, .folder],
                        allowsMultipleSelection: true,
                        onCompletion: viewModel.importBooks
                    )
                    .sheet(isPresented: $showMangaURL, onDismiss: importDownloadedManga) {
                        MokuroLinkSheet { downloadedManga = $0 }
                    }
                    .sheet(isPresented: $showShelfManagement) {
                        ShelfManagementView(viewModel: viewModel)
                    }
                    .sheet(item: $sasayakiBook) { book in
                        SasayakiMatchView(book: book, viewModel: viewModel)
                    }
                    .alert(
                        "Delete \(selectionCount) book(s)?",
                        isPresented: $showBulkDeleteConfirmation
                    ) {
                        Button("Delete", role: .destructive) {
                            viewModel.deleteBooks(selectedBooks)
                            clearSelection()
                        }
                        Button("Cancel", role: .cancel) { }
                    }
                }
                .onChange(of: selectedTab) {
                    clearSelection()
                }
                .environment(\.horizontalSizeClass, contentSizeClass)
            }
            
            Tab("Dictionary", systemImage: "character.magnify.ja", value: 1) {
                NavigationStack {
                    DictionarySearchView(
                        initialQuery: dictionaryRoute.query,
                        initialAutofocus: dictionaryRoute.autofocus,
                        shouldFocus: focusDictionarySearch
                    )
                    .id(dictionaryRoute.id)
                }
                .environment(\.horizontalSizeClass, contentSizeClass)
            }
            
            // Everyone can add their own recordings; a library account may add lessons.
            Tab("Podcasts", systemImage: "headphones", value: 4) {
                PodcastsTab().environment(\.horizontalSizeClass, contentSizeClass)
            }
            Tab("Video", systemImage: "play.rectangle", value: 5) {
                VideoTab().environment(\.horizontalSizeClass, contentSizeClass)
            }
            Tab("Settings", systemImage: "gearshape", value: 2) {
                NavigationStack {
                    List {
                        Section {
                            Button {
                                showDictionaries = true
                            } label: {
                                SettingsLabel("Dictionaries", systemImage: "character.book.closed.ja", disclosure: true)
                            }
                            Button {
                                showAnkiSettings = true
                            } label: {
                                SettingsLabel("Anki", systemImage: "tray.full", disclosure: true)
                            }
                        }
                        Section {
                            Button {
                                showAppearance = true
                            } label: {
                                SettingsLabel("App & reading", systemImage: "paintpalette", disclosure: true)
                            }
                            NavigationLink {
                                MangaReaderSettingsView()
                            } label: {
                                SettingsLabel("Manga", systemImage: "book.pages")
                            }
                            .accessibilityIdentifier("settings-manga")
                            NavigationLink {
                                AppearanceView(userConfig: userConfig, showDismiss: false)
                            } label: {
                                SettingsLabel("EPUB", systemImage: "book")
                            }
                            .accessibilityIdentifier("settings-epub")
                        }
                        Section {
                            NavigationLink {
                                HttpSyncSettingsView()
                            } label: {
                                SettingsLabel("Book Sync", systemImage: "arrow.triangle.2.circlepath")
                            }
                            .accessibilityIdentifier("settings-book-sync")
                            Button {
                                showAdvanced = true
                            } label: {
                                SettingsLabel("Advanced", systemImage: "gearshape.2", disclosure: true)
                            }
                            NavigationLink {
                                PopupCardsView(userConfig: userConfig)
                            } label: {
                                SettingsLabel("Popup Cards", systemImage: "rectangle.on.rectangle")
                            }
                            .accessibilityIdentifier("settings-popup-cards")
                        }
                        Section {
                            Button {
                                FirstLaunchSetup.shared.showTutorial()
                            } label: {
                                SettingsLabel("Reader tutorial", systemImage: "book.pages")
                            }
                            NavigationLink {
                                BugReportView()
                            } label: {
                                SettingsLabel("Report a Bug", systemImage: "ladybug")
                            }
                            .accessibilityIdentifier("settings-report-bug")
                            NavigationLink {
                                DiagnosticsView()
                            } label: {
                                SettingsLabel("Diagnostics", systemImage: "stethoscope")
                            }
                            .accessibilityIdentifier("settings-diagnostics")
                            Button {
                                showAbout = true
                            } label: {
                                SettingsLabel("About", systemImage: "info.circle", disclosure: true)
                            }
                        }
                    }
                    .listSectionSpacing(contentSizeClass == .regular ? .default : .custom(20))
                    .scrollContentBackground(.hidden)
                    .seiunBackground(grouped: true)
                    .navigationTitle("Settings")
                    .navigationDestination(isPresented: $showDictionaries) {
                        DictionaryView()
                    }
                    .navigationDestination(isPresented: $showAnkiSettings) {
                        AnkiView()
                    }
                    .navigationDestination(isPresented: $showAdvanced) {
                        AdvancedView()
                    }
                    .navigationDestination(isPresented: $showAbout) {
                        AboutView()
                    }
                    .navigationDestination(isPresented: $showAppearance) {
                        AppReadingSettingsView(userConfig: userConfig)
                    }
                }
                .environment(\.horizontalSizeClass, contentSizeClass)
            }
        }
        // Give the tab controller its own bottom bar instead of sharing the toolbar on iPad or
        // unfolded iPhone Duo (where `contentSizeClass` is `.regular`). Restore the real size
        // class inside every tab so readers and split layouts retain their normal dimensions.
        .environment(\.horizontalSizeClass, .compact)
    }

    var body: some View {
        tabs
        .task { await privateLibrary.restoreLegacyAccess() }
        .onChange(of: privateLibrary.currentConfig(), initial: true) { old, config in
            if old != config {
                HttpSyncBackgroundDownloads.shared.restore()
                if old.isConfigured { HttpSyncManager.shared.cancelSync() }
            }
            HttpSyncCloudBooks.shared.activateScope(config: config)
            if config.isConfigured { HttpSyncManager.shared.syncInBackground() }
        }
        .task(id: PodcastStore.shared.configID) { await PodcastStore.shared.monitorAccess() }
        .onChange(of: pendingTab, initial: true) { _, tab in
            if let tab {
                if [0, 1, 2, 4, 5].contains(tab) {
                    readerWindow.dismiss()
                    selectedTab = tab
                    setInitialTab = true
                }
                pendingTab = nil
            }
        }
        .onChange(of: pendingTutorialBook?.folder, initial: true) { _, _ in
            guard let book = pendingTutorialBook else { return }
            selectedTab = 0
            setInitialTab = true
            viewModel.loadBooks()
            pendingTutorialBook = nil
            openBook(book, replayTutorial: true)
        }
        .onChange(of: pendingLookup, initial: true) { _, text in
            if let text {
                readerWindow.dismiss()
                selectedTab = 1
                setInitialTab = true
                dictionaryRoute = DictionaryRoute(
                    query: text,
                    autofocus: text.isEmpty
                )
                pendingLookup = nil
            }
        }
        .task(id: readyImportURL) {
            // Opening a book or an alert restarts this task. An Anki backup is still being read by the
            // earlier one, which also removes the file when it is done.
            guard let url = readyImportURL, !Task.isCancelled, importingAnkiBackup != url else { return }
            selectedTab = 0
            setInitialTab = true
            navigationPath = NavigationPath()
            switch url.pathExtension.lowercased() {
            case "colpkg", "apkg":
                importingAnkiBackup = url
                defer { importingAnkiBackup = nil }
                do {
                    try await viewModel.importInboxAnkiBackup(url)
                } catch {
                    viewModel.errorMessage = error.localizedDescription
                    viewModel.shouldShowError = true
                }
            case "cbz", "zip":
                viewModel.importMangaBundles(result: .success([url]))
            default:
                viewModel.importInboxBook(url)
            }
            if pendingImportURLs.first == url { pendingImportURLs.removeFirst() }
        }
        .alert("Recognize Japanese text?", isPresented: Binding(
            get: { viewModel.pendingOCRConfirmation != nil },
            set: { visible in
                if !visible, let pending = viewModel.pendingOCRConfirmation {
                    // Let an explicit button resolve its choice before handling a system dismissal.
                    Task { @MainActor in
                        if viewModel.pendingOCRConfirmation == pending { viewModel.cancelOCR() }
                    }
                }
            }
        )) {
            Button("Fast recognition") { viewModel.confirmOCR(fast: true) }
            Button("Accurate recognition") { viewModel.confirmOCR(fast: false) }
            Button("Import images only") { viewModel.declineOCR() }
            Button("Cancel", role: .cancel) { viewModel.cancelOCR() }
        } message: {
            Text("This manga has images but no Mokuro text. Recognize Japanese on this device to look up words by tapping them. Fast scans each page once. Accurate takes longer and checks smaller text in detail.")
        }
        .alert("Error", isPresented: $viewModel.shouldShowError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(viewModel.errorMessage)
        }
        .alert("", isPresented: $viewModel.shouldShowSuccess) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(viewModel.successMessage)
        }
        .overlay {
            if viewModel.isDownloading {
                LoadingOverlay("Downloading EPUB...")
            }
            if let importBooksProgress = viewModel.importBooksProgress {
                LoadingOverlay(importBooksProgress)
                    .safeAreaInset(edge: .bottom) {
                        if viewModel.isRecognizingManga {
                            Button("Cancel recognition", role: .cancel) { viewModel.cancelOCR() }
                                .buttonStyle(.borderedProminent)
                                .padding()
                        }
                    }
            }
        }
        .onAppear {
            guard !setInitialTab, pendingTab == nil, pendingLookup == nil, pendingTutorialBook == nil else {
                return
            }
            selectedTab = userConfig.dictionaryTabDefault ? 1 : 0
            setInitialTab = true
        }
    }
    
    private func openBook(_ selected: BookMetadata, replayTutorial: Bool = false) {
        guard let book = viewModel.bookForReading(selected) else { return }
        MangaStartupTrace.bookSelected(book.id)
        readerWindow.present {
            ReaderLoader(book: book, replayTutorial: replayTutorial).environment(userConfig)
        } onDismiss: {
            viewModel.loadBooks()
        }
    }

    private var welcomeMangaButton: some View {
        let setup = FirstLaunchSetup.shared
        return Button("Seiun Welcome · 3 pages", systemImage: "book.pages") {
            Task {
                guard !setup.isOpening else { return }
                guard let book = await setup.openSample() else {
                    if let error = setup.errorMessage {
                        viewModel.errorMessage = error
                        viewModel.shouldShowError = true
                    }
                    return
                }
                // Reuse the onboarding reader. Stay out of the way if the reader
                // switched tabs or opened another book while the sample installed.
                guard selectedTab == 0, navigationPath.isEmpty, !readerWindow.isPresenting,
                      !isSelecting, !setup.isBlockingPresentation, !viewModel.isImporting,
                      !viewModel.isImportingEpub, !showMangaURL, !showShelfManagement else {
                    viewModel.loadBooks()
                    return
                }
                pendingTutorialBook = book
            }
        }
        .accessibilityIdentifier("bookshelf-welcome-manga")
        .disabled(setup.isOpening || viewModel.importBooksProgress != nil)
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            NavigationLink { StatisticsOverviewView() } label: { Image(systemName: "chart.bar") }
                .accessibilityLabel("Statistics")
        }
        if isSelecting {
            ToolbarItem(placement: .topBarLeading) {
                Button("Done") {
                    clearSelection()
                }
                .fontWeight(.semibold)
            }
            
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        viewModel.moveBooks(selectedBooks, to: nil)
                        clearSelection()
                    } label: {
                        Label("None", systemImage: "tray")
                    }
                    ForEach(viewModel.shelves, id: \.name) { shelf in
                        Button {
                            viewModel.moveBooks(selectedBooks, to: shelf.name)
                            clearSelection()
                        } label: {
                            Label(shelf.name, systemImage: "folder")
                        }
                    }
                } label: {
                    Image(systemName: "folder")
                }
                .accessibilityLabel("Move to shelf")
                .disabled(selectionCount == 0)
            }
            
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showBulkDeleteConfirmation = true
                } label: {
                    Image(systemName: "trash")
                }
                .accessibilityLabel("Delete selected books")
                .disabled(selectionCount == 0)
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                HttpSyncBookshelfButton()
            }
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Picker("Sort books", selection: Bindable(userConfig).bookshelfSortOption) {
                        ForEach(SortOption.allCases) { option in
                            Label(option.rawValue, systemImage: option.icon).tag(option)
                        }
                    }
                    Button {
                        withAnimation(.default.speed(2)) { isSelecting = true }
                    } label: {
                        Label("Select books", systemImage: "checklist")
                    }
                    Button {
                        showShelfManagement = true
                    } label: {
                        Label("Manage shelves", systemImage: "folder.badge.gearshape")
                    }
                    Section {
                        Button { viewModel.isImportingEpub = true } label: {
                            Label("Import EPUB", systemImage: "book")
                        }
                    }
                } label: {
                    Label("Bookshelf options", systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                }
                .accessibilityIdentifier("bookshelf-options")
            }
            if #available(iOS 26, *) {
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("From Files…", systemImage: "folder") { viewModel.isImporting = true }
                        .accessibilityIdentifier("bookshelf-manga-files")
                    Button("From URL…", systemImage: "link") { showMangaURL = true }
                        .accessibilityIdentifier("bookshelf-manga-url")
                    Section { welcomeMangaButton }
                } label: {
                    Label("Add manga", systemImage: "plus")
                        .labelStyle(.iconOnly)
                }
                .seiunAddButton()
                .accessibilityIdentifier("bookshelf-add-manga")
            }
        }
    }
    
    /// Without the chosen books that a sync has removed since.
    private var selectionCount: Int { viewModel.books.count { selectedBooks.contains($0.id) } }

    private func clearSelection() {
        withAnimation(.default.speed(2)) {
            isSelecting = false
            selectedBooks.removeAll()
        }
    }
}

private struct SettingsLabel: View {
    let title: LocalizedStringKey
    let systemImage: String
    let disclosure: Bool

    init(_ title: LocalizedStringKey, systemImage: String, disclosure: Bool = false) {
        self.title = title
        self.systemImage = systemImage
        self.disclosure = disclosure
    }

    var body: some View {
        HStack(spacing: 14) {
            SeiunIcon(systemName: systemImage)
            Text(title).foregroundStyle(Color(uiColor: .label))
            // Buttons driving navigationDestination need the same cue as the links.
            if disclosure {
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color(uiColor: .tertiaryLabel))
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 28)
        .contentShape(Rectangle())
    }
}

private struct DictionaryRoute {
    let id = UUID()
    let query: String
    let autofocus: Bool
    
    init(query: String = "", autofocus: Bool = true) {
        self.query = query
        self.autofocus = autofocus
    }
}

private struct MokuroLinkSheet: View {
    let onDownload: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var failure: String?
    @State private var transfer: Task<Void, Never>?
    @State private var received: Int64 = 0
    @State private var expected: Int64 = 0

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://…", text: $input, axis: .vertical)
                        .accessibilityLabel("Manga URL")
                        .accessibilityIdentifier("manga-url-input")
                        .lineLimit(2...5)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .disabled(transfer != nil)
                        .onChange(of: input) { failure = nil }
                } header: {
                    Text("Manga URL")
                } footer: {
                    Text("Paste an https link to a CBZ or ZIP file, or a reader link containing one. Encoded links work too. Only download manga you have permission to use.")
                }
                Section {
                    if let url = try? MokuroLinkDownload.archiveURL(input) {
                        Label(url.lastPathComponent, systemImage: "doc.zipper")
                            .font(.subheadline)
                    }
                    if let failure {
                        Text(failure).foregroundStyle(.red).accessibilityIdentifier("manga-url-error")
                    }
                    if transfer == nil {
                        Button("Download and import", systemImage: "arrow.down.circle") { download() }
                            .accessibilityIdentifier("manga-url-download")
                            .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        let fraction = expected > 0 ? min(1, Double(received) / Double(expected)) : nil
                        ProgressView(value: fraction) {
                            Text("Downloading manga…")
                        } currentValueLabel: {
                            Text(ByteCountFormatter.string(fromByteCount: received, countStyle: .file))
                        }
                    }
                }
            }
            .navigationTitle("Import from URL")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { transfer?.cancel(); dismiss() }
                }
            }
        }
        .interactiveDismissDisabled(transfer != nil)
        .onDisappear { transfer?.cancel() }
    }

    private func download() {
        guard transfer == nil else { return }
        received = 0
        expected = 0
        failure = nil
        transfer = Task {
            defer { transfer = nil }
            do {
                let local = try await MokuroLinkDownload.fetch(input) { bytes, total in
                    Task { @MainActor in
                        received = bytes
                        expected = total
                    }
                }
                guard !Task.isCancelled else { MokuroLinkDownload.removeConsumedFile(local); return }
                onDownload(local)
                dismiss()
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}
