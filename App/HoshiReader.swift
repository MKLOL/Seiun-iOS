//
//  HoshiReader.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import UIKit
import WebKit

@main
struct SeiunApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var firstLaunchSetup = FirstLaunchSetup.shared
    @State private var userConfig = UserConfig()
    @State private var pendingImportURLs: [URL] = []
    @State private var pendingLookup: String?
    @State private var pendingTab: Int?

    @State private var pendingTutorialBook: BookMetadata?
    @State private var sampleAfterWelcome: BookMetadata?
    private var shortcutHandler = ShortcutHandler.shared
    
    init() {
        #if SEIUN_MAC_BUILD
        DiagnosticsCollector.startPlaybackTrace()
        #endif
        if HoshiAutomation.isDeviceAcceptance { return }
        BugReportShortcut.shared.start()
        DiagnosticsCollector.shared.start()
        HttpSyncBackgroundDownloads.shared.restore()
        RetiredDriveSync.removeLeftovers()
        BookStorage.migrateFromDocuments()
        if let appDirectory = try? BookStorage.getAppDirectory() {
            recoverInterruptedBackupRestores(in: appDirectory)
        }
        if let books = try? BookStorage.getBooksDirectory() {
            HttpSyncPayloadCodec().recoverInterruptedReplacements(booksDirectory: books)
            // An import, sync or deletion the app was closed during leaves a whole book behind.
            for prefix in BookStorage.unfinishedPrefixes { BookStorage.removeInterruptedStaging(in: books, prefix: prefix) }
        }
        if let appDirectory = try? BookStorage.getAppDirectory() {
            for folder in ["Audio", "Fonts"] {
                BookStorage.removeInterruptedStaging(in: appDirectory.appendingPathComponent(folder), prefix: BookStorage.replacementPrefix)
            }
        }
        WebViewPreloader.shared.warmup()
        _ = DictionaryManager.shared
        configureTabBarAppearance()
        #if DEBUG
        let fixtures = HoshiAutomation.fixtureEnvironment
        if fixtures["HOSHI_UI_TESTING_ZOOM"] == "1" {
            HttpSyncSettingsStore.shared.token = ""
            if fixtures["HOSHI_UI_TESTING_MANGA_PRETRANSLATIONS"] == "1" {
                // Reset just the synthetic reader before testing the switch in both states.
                userConfig.mangaHideCopyForSavedTranslation = true
            }
            do { try ZoomUITestFixture.seed(lookup: fixtures["HOSHI_UI_TESTING_MANGA_LOOKUP"] == "1") }
            catch { assertionFailure("Could not prepare the zoom fixture: \(error)") }
        }
        // Seed the ordinary library. Opening an external URL during a UI
        // test can start another automation session and lose the reader's state.
        if fixtures["HOSHI_UI_TESTING_ZOOM"] == "1",
           let clip = fixtures["HOSHI_UI_TESTING_LIBRARY_MOVIE"] {
            Task { await VideoLibraryStore.shared.importURLs([URL(fileURLWithPath: clip)]) }
        }
        if fixtures["HOSHI_UI_TESTING_STATISTICS"] == "1" {
            HttpSyncSettingsStore.shared.token = ""
            UserDefaults.standard.set(3, forKey: ReadingDay.resetKey)
            UserDefaults.standard.set(10, forKey: ReadingDay.goalKey)
        }
        if let folder = fixtures["HOSHI_UI_TESTING_VIDEO_OPEN"] {
            if fixtures["HOSHI_UI_TESTING_SYNC_TOKEN"] == nil { HttpSyncSettingsStore.shared.token = "" }
            VideoUITestFixture.writeClipToOpen(in: folder)
        }
        // Other UI scenarios run without sync, whatever an earlier scenario configured.
        if fixtures["HOSHI_UI_TESTING_PODCAST"] == "1" { HttpSyncSettingsStore.shared.token = "" }
        // CloudMangaDownloadUITests: the gate's local sync server, as a pasted shared token would.
        if let url = fixtures["HOSHI_UI_TESTING_SYNC_URL"], let token = fixtures["HOSHI_UI_TESTING_SYNC_TOKEN"] {
            HttpSyncSettingsStore.shared.baseURL = url
            HttpSyncSettingsStore.shared.token = token
        }
        #endif
    }
    
    private func configureTabBarAppearance() {
        let tab = UITabBarAppearance()
        tab.configureWithDefaultBackground()
        for layout in [tab.stackedLayoutAppearance, tab.inlineLayoutAppearance, tab.compactInlineLayoutAppearance] {
            layout.selected.iconColor = .seiunAccent
            layout.selected.titleTextAttributes = [.foregroundColor: UIColor.seiunAccent]
        }
        UITabBar.appearance().tintColor = .seiunAccent
        UITabBar.appearance().standardAppearance = tab
        UITabBar.appearance().scrollEdgeAppearance = tab
    }
    
    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if HoshiAutomation.isDeviceAcceptance {
                Group {
                    if ProcessInfo.processInfo.environment["HOSHI_UI_TESTING"] == "1" {
                        LocalPodcastsView()
                            .environment(userConfig)
                            .environment(\.openURL, OpenURLAction { _ in .discarded })
                    } else {
                        Text("Seiun device tests")
                    }
                }
                .task {
                    // Hold across transcription, playback and short rebuilds while this
                    // test host is foregrounded. Bound the hold if a run is interrupted.
                    ScreenAwake.set(.diagnostics, true)
                    defer { ScreenAwake.set(.diagnostics, false) }
                    try? await Task.sleep(for: .seconds(15 * 60))
                }
            } else { reader }
            #else
            reader
            #endif
        }
        #if SEIUN_MAC_BUILD
        // A single typed value lets the player raise the same window across episodes.
        // Only the library should receive files, URLs and launch-time setup.
        WindowGroup("Live Translation", for: VideoTranslationWindow.Destination.self) { _ in
            VideoTranslationWindow(playback: .shared, library: .shared, config: userConfig)
                .environment(userConfig)
                .handlesExternalEvents(preferring: [], allowing: [])
                .environment(\.openURL, OpenURLAction { _ in .discarded })
        }
        .handlesExternalEvents(matching: [])
        #endif
    }

    private var reader: some View {
        Group {
            #if DEBUG
            if HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_PODCAST"] == "1" {
                PodcastTranscriptUITestFixture.shared
            } else if HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_STATISTICS"] == "1" {
                StatisticsUITestFixture()
            } else if HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_VIDEO"] == "1" {
                VideoUITestFixture()
            } else { bookshelf }
            #else
            bookshelf
            #endif
        }
        .environment(userConfig)
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .preferredColorScheme(userConfig.appColorScheme)
        .onAppear { BugReportPresenter.shared.userConfig = userConfig }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active:
                // Device diagnostics must not ask the user to keep unlocking during capture.
                // This process-only flag is absent from normal launches; quitting restores
                // UIKit's default idle timer without changing a system preference.
                if MangaStartupTrace.isEnabled { ScreenAwake.set(.diagnostics, true) }
                LocalFileServer.shared.endBackgroundTask()
                LocalFileServer.shared.setAudioServer(enabled: userConfig.enableLocalAudio)
                HttpSyncManager.shared.resumePolling()
                VideoTransfers.reconnectIfNeeded()
                Task { await HttpStatisticsLane.shared.refresh() }
                ICloudReadingStatistics.shared.onForeground()
                AnonymousStatsReporter.shared.onForeground()
            case .background:
                ICloudReadingStatistics.shared.onBackground()
                HttpSyncManager.shared.suspendPolling()
                Task {
                    async let bookmarks: Void = HttpSyncManager.shared.flushBookmarkSync()
                    await HttpStatisticsLane.shared.refresh()
                    await bookmarks
                }
                LocalFileServer.shared.startBackgroundTask()
            default:
                break
            }
        }
        .onChange(of: HttpSyncSettingsStore.shared.currentConfig().generation) { _, _ in
            VideoTransfers.reconnectIfNeeded()
        }
        .onChange(of: userConfig.enableLocalAudio) { _, _ in
            LocalFileServer.shared.setAudioServer(enabled: userConfig.enableLocalAudio)
        }
        .onOpenURL { url in
            handleURL(url)
        }
        .modifier(OrientationTraitObserver())
        .onChange(of: shortcutHandler.pendingType, initial: true) { _, type in
            switch type {
            case "com.ristache.seiun.books":
                pendingTab = 0
            case "com.ristache.seiun.dictionary":
                pendingLookup = ""
            default:
                break
            }
            shortcutHandler.pendingType = nil
        }
    }
    
    private var bookshelf: some View {
        BookshelfView(
                pendingImportURLs: $pendingImportURLs,
                pendingLookup: $pendingLookup,
                pendingTab: $pendingTab,
                pendingTutorialBook: $pendingTutorialBook
            )
            .sheet(isPresented: Binding(
                get: { firstLaunchSetup.isShowingSheet },
                set: { if !$0 { firstLaunchSetup.finish() } }
            ), onDismiss: {
                // ReaderWindow presents from the frontmost controller. Wait for UIKit to finish
                // dismissing welcome so neither the tutorial reader nor a queued video collides with it.
                if sampleAfterWelcome != nil {
                    VideoLibraryStore.shared.requestedPlayback = nil
                }
                firstLaunchSetup.didDismissSheet()
                pendingTutorialBook = sampleAfterWelcome
                sampleAfterWelcome = nil
            }) {
                FirstLaunchSetupView(setup: firstLaunchSetup) { book in
                    sampleAfterWelcome = book
                    firstLaunchSetup.finish()
                }
            }
    }

    private func handleURL(_ url: URL) {
        if url.scheme == "seiun" || url.scheme == "suimanga" {
            if url.host == "ankiFetch" {
                AnkiManager.shared.fetch()
            } else if url.host == "ankiSuccess" {
                AnkiManager.shared.confirmAnkiMobileNote(url)
            } else if url.host == "search" {
                let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
                pendingLookup = components?.queryItems?.first(where: { $0.name == "text" })?.value ?? ""
            } else if url.host == "podcasts" {
                pendingTab = 4
            }
        } else if url.isFileURL {
            if VideoOpenedFile.accepts(url) {
                // A video or subtitle file opened from Files or Finder goes to Video and plays.
                pendingTab = 5
                Task { await VideoLibraryStore.shared.openReceivedFile(url) }
            } else if !pendingImportURLs.contains(url) {
                pendingImportURLs.append(url)
            }
        }
    }
}

private struct OrientationTraitObserver: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    func body(content: Content) -> some View {
        content
            .onChange(of: horizontalSizeClass, initial: true) { _, _ in VideoOrientation.traitsChanged() }
            .onChange(of: verticalSizeClass, initial: true) { _, _ in VideoOrientation.traitsChanged() }
            .onGeometryChange(for: Bool.self) { min($0.size.width, $0.size.height) >= 600 } action: { _, _ in
                VideoOrientation.traitsChanged()
            }
    }
}

@Observable
class ShortcutHandler {
    static let shared = ShortcutHandler()
    var pendingType: String?
    func handle(_ shortcutItem: UIApplicationShortcutItem) {
        pendingType = shortcutItem.type
    }
}

class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = ShortcutSceneDelegate.self
        return config
    }

    /// Upright only on a compact phone (or folded Duo), except while a video is playing.
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        VideoOrientation.allowed(for: window)
    }

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        // `UIApplicationDelegate` is `@MainActor`, so this runs on the main actor — the manager's
        // (main-actor) handler store is reachable directly.
        if identifier == PodcastDownloads.identifier {
            PodcastDownloads.shared.registerBackgroundCompletion(completionHandler)
            PodcastDownloads.shared.restore()
            return
        }
        if identifier == HttpSyncBackgroundDownloads.identifier {
            HttpSyncBackgroundDownloads.shared.registerBackgroundCompletion(completionHandler)
            HttpSyncBackgroundDownloads.shared.restore()
            VideoTransfers.reconnectIfNeeded()
            return
        }
        completionHandler()
    }
}

class ShortcutSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        if let shortcutItem = connectionOptions.shortcutItem {
            ShortcutHandler.shared.handle(shortcutItem)
        }
    }
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem, completionHandler: @escaping (Bool) -> Void) {
        ShortcutHandler.shared.handle(shortcutItem)
        completionHandler(true)
    }

    @available(iOS 26.0, *)
    func windowScene(_ windowScene: UIWindowScene, didUpdateEffectiveGeometry previousEffectiveGeometry: UIWindowScene.Geometry) {
        VideoOrientation.traitsChanged()
    }

    @available(iOS 27.0, *)
    func supportedInterfaceOrientations(for windowScene: UIWindowScene) -> UIInterfaceOrientationMask {
        VideoOrientation.allowed(for: windowScene)
    }
}

class WebViewPreloader {
    static let shared = WebViewPreloader()
    func warmup() {
        DispatchQueue.main.async {
            MangaWebViewPreloader.shared.warmup()
            PopupWebView.pool.warmup()
        }
    }

    func close() {
        DispatchQueue.main.async { MangaWebViewPreloader.shared.discardIdle() }
    }
}

#if DEBUG
/// Generated only inside an explicitly requested UI-test process. Each launch resets this one
/// synthetic book, so zoom scenarios do not depend on a developer's library or a seeded simulator.
@MainActor private enum ZoomUITestFixture {
    static func seed(lookup: Bool) throws {
        let title = "IDB Zoom Fixture"
        let root = try BookStorage.getBooksDirectory().appendingPathComponent(title, isDirectory: true)
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("images"), withIntermediateDirectories: true)
        // The chrome fixture fills the mini's portrait viewport with white artwork, making
        // the History/options backgrounds visible in the interaction screenshots.
        let textPreview = ProcessInfo.processInfo.environment["HOSHI_UI_TESTING_TEXT_SIZE"] == "1"
        let width = textPreview ? 400 : 1179
        let height = textPreview ? 600 : (ProcessInfo.processInfo.environment["HOSHI_UI_TESTING_CHROME"] == "1" ? 1796 : 2556)
        let blocks: [[String: Any]] = lookup ? [
            ["box": [345, 1480, 650, 1650], "vertical": false, "font_size": 95, "lines": ["猫犬"]],
            ["box": [345, 760, 650, 920], "vertical": true, "font_size": 55, "lines": ["学校"]]
        ] : textPreview ? [
            ["box": [85, 65, 285, 105], "vertical": false, "font_size": 12, "lines": ["学校で本を読む"]],
            ["box": [85, 180, 285, 225], "vertical": false, "font_size": 20, "lines": ["こんにちは"]],
            ["box": [85, 400, 295, 465], "vertical": false, "font_size": 40, "lines": ["大きな文字"]]
        ] : [
            ["box": [200, 900, 760, 1050], "vertical": false, "font_size": 72,
             "lines": ["日本語のテキスト"], "lines_coords": [[[200, 900], [760, 900], [760, 1050], [200, 1050]]]],
            ["box": [200, 1700, 700, 1850], "vertical": false, "font_size": 72,
             "lines": ["二回目のテスト"], "lines_coords": [[[200, 1700], [700, 1700], [700, 1850], [200, 1850]]]]
        ]
        var pages: [[String: Any]] = []
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: CGFloat(width), height: CGFloat(height)), format: format).image { context in
            UIColor.white.setFill(); context.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            if textPreview {
                UIColor.darkGray.setStroke()
                for rect in [CGRect(x: 8, y: 8, width: 384, height: 284), CGRect(x: 8, y: 306, width: 384, height: 286)] {
                    let path = UIBezierPath(rect: rect); path.lineWidth = 2; path.stroke()
                }
                for rect in [CGRect(x: 45, y: 40, width: 285, height: 235), CGRect(x: 45, y: 350, width: 305, height: 190)] {
                    let path = UIBezierPath(ovalIn: rect); path.lineWidth = 2; path.stroke()
                }
            } else {
                UIColor.lightGray.setFill()
                context.fill(CGRect(x: 200, y: 900, width: 560, height: 150))
                context.fill(CGRect(x: 200, y: 1700, width: 500, height: 150))
            }
        }
        guard let data = image.pngData() else { throw CocoaError(.fileWriteUnknown) }
        for index in 0..<3 {
            let path = "images/page\(index).png"
            try data.write(to: root.appendingPathComponent(path))
            pages.append(["img_width": width, "img_height": height, "img_path": path, "blocks": textPreview || index == 0 ? blocks : []])
        }
        try JSONSerialization.data(withJSONObject: ["title": title, "pages": pages])
            .write(to: root.appendingPathComponent(FileNames.mokuro))
        let metadata = BookMetadata(title: title, cover: nil, folder: title, lastAccess: Date(),
                                    contentType: .mokuro, syncId: "ui_zoom_fixture_\(UUID().uuidString)")
        try BookStorage.save(metadata, inside: root, as: FileNames.metadata)
        try BookStorage.save(Bookmark(chapterIndex: 0, progress: 0, characterCount: 0), inside: root, as: FileNames.bookmark)
        if ProcessInfo.processInfo.environment["HOSHI_UI_TESTING_MANGA_PRETRANSLATIONS"] == "1",
           let syncId = metadata.syncId {
            // Same sidecar as Book Sync. Only the first bubble has an offline entry.
            let text = "日本語のテキスト"
            let entry = ["text": text, "hash": PretranslationStore.textHash(text),
                         "translation": "Japanese text", "explanation": "The particle の links the nouns."]
            let blob: [String: Any] = ["version": 1, "syncId": syncId, "model": "fixture",
                                       "entries": ["p0b0": entry]]
            try JSONSerialization.data(withJSONObject: blob)
                .write(to: root.appendingPathComponent(FileNames.pretranslations), options: .atomic)
        }
        if ProcessInfo.processInfo.environment["HOSHI_UI_TESTING_STRESS_HISTORY"] == "1" {
            // Keep this opt-in fixture inside the disposable test book. Its 40 full-size
            // pages exercise thumbnail loading and the last row tests an invalid date.
            let shot = ["mimeType": "image/png", "base64Data": data.base64EncodedString()]
            var entries = (0..<40).map { index -> [String: Any] in
                ["bubbleText": "STRESS_LOG entry \(index)", "prompt": "stress", "model": "stress-test",
                 "response": "Stress reply \(index)", "timestampSeconds": 800_000_000 + index, "screenshotImage": shot]
            }
            entries.append(["bubbleText": "STRESS_LOG invalid timestamp", "prompt": "stress",
                            "model": "stress-test", "response": "Invalid date", "timestampSeconds": 1e300])
            try JSONSerialization.data(withJSONObject: ["entries": entries])
                .write(to: root.appendingPathComponent(FileNames.aiChatLog))
        }
        if lookup {
            let dictionaries = try BookStorage.getAppDirectory().appendingPathComponent("Dictionaries/Term", isDirectory: true)
            _ = try UITestLookupDictionary.install(in: dictionaries)
            DictionaryManager.shared.loadDictionaries()
            DictionaryManager.shared.rebuildLookupQuery()
        }
    }
}

@MainActor enum UITestLookupDictionary {
    static func install(in dictionaries: URL) throws -> URL {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let archive = work.appendingPathComponent("dictionary.zip")
        // A generated two-file Yomitan archive with separate entries for 猫 and 犬.
        let fixture = Data(base64Encoded: """
            UEsDBBQAAAAIALgSbl2je7jNYwAAAHgAAAAKAAAAaW5kZXguanNvbjWMQQrDMAwEv2J07iX01j/0mAcoWC4iimVsuQ2U/D1WIMednd0/GJsQvAK8MX8wiOraS0i8W68EjwBJ64Y2jOcIlb7cWLMPJm+5zSWi4XKdJJRGTnOkfa7imltRf1kU442OE1BLAwQUAAAACAC4Em5dThMcqE0AAABzAAAAEAAAAHRlcm1fYmFua18xLmpzb26LjlZ63rNaSUfpcePax42TgQwwMtCJVnLLrCgpLUpVSE4sUUhJTcvMyyzJzM9TitUxBKqIBSp43rUGrLHlceMabBpT8tNRNRqBNMYCAFBLAQIUAxQAAAAIALgSbl2je7jNYwAAAHgAAAAKAAAAAAAAAAAAAACAAQAAAABpbmRleC5qc29uUEsBAhQDFAAAAAgAuBJuXU4THKhNAAAAcwAAABAAAAAAAAAAAAAAAIABiwAAAHRlcm1fYmFua18xLmpzb25QSwUGAAAAAAIAAgB2AAAABgEAAAAA
            """)!
        try fixture.write(to: archive)
        let name = try DictionaryDownloads.importArchive(at: archive, to: dictionaries)
        return dictionaries.appendingPathComponent(name)
    }
}
#endif
