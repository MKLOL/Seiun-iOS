import XCTest
@testable import Sui_Manga

nonisolated final class AiRequestLifetimeTests: XCTestCase {
    @MainActor func testDismissalLeavesRequestRunningAndReplyDoesNotReopenPopup() {
        let registry = AiChatRequests()
        let item = registry.request(key: "book:bubble", bookKey: "book", bubbleText: "猫") { _ in }
        let popup = MangaAiController()
        popup.follow(item)
        XCTAssertTrue(popup.isPresented)
        popup.dismiss()
        XCTAssertTrue(item.isRunning)
        registry.update(item, state: .result(reply()), backend: "Test")
        XCTAssertFalse(popup.isPresented)
        XCTAssertFalse(item.seen)
    }

    @MainActor func testConcurrentPopupsOwnTheirObservers() {
        let registry = AiChatRequests()
        let item = registry.request(key: "book:bubble", bookKey: "book", bubbleText: "猫") { _ in }
        let first = MangaAiController(), second = MangaAiController()
        first.follow(item); second.follow(item)
        first.dismiss()
        registry.update(item, state: .result(reply()), backend: "Test")
        XCTAssertFalse(first.isPresented)
        XCTAssertEqual(second.state, .result(reply()))
        XCTAssertTrue(item.seen)
    }

    @MainActor func testIdenticalRunningOrUnseenRequestIsJoinedWithoutAnotherStart() {
        let registry = AiChatRequests()
        var starts = 0
        let start: @MainActor (AiChatRequest) -> Void = { _ in starts += 1 }
        let first = registry.request(key: "a", bookKey: "book", bubbleText: "猫", start: start)
        let second = registry.request(key: "a", bookKey: "book", bubbleText: "猫", force: true, start: start)
        XCTAssertTrue(first === second)
        registry.update(first, state: .result(reply()), backend: "Test")
        let unseen = registry.request(key: "a", bookKey: "book", bubbleText: "猫", start: start)
        XCTAssertTrue(first === unseen)
        XCTAssertEqual(starts, 1)
        let explicit = registry.request(key: "a", bookKey: "book", bubbleText: "猫", force: true, start: start)
        XCTAssertFalse(first === explicit)
        XCTAssertEqual(starts, 2)
        registry.update(explicit, state: .result(reply()), backend: "Test")
    }

    @MainActor func testDistinctRequestsContinueAndFailedRequestCanRetry() {
        let registry = AiChatRequests()
        var starts = 0
        let first = registry.request(key: "a", bookKey: "book", bubbleText: "猫") { _ in starts += 1 }
        let second = registry.request(key: "b", bookKey: "book", bubbleText: "犬") { _ in starts += 1 }
        XCTAssertTrue(first.isRunning); XCTAssertTrue(second.isRunning)
        registry.update(first, state: .error("Offline"), backend: "Test")
        first.retry?()
        XCTAssertTrue(first.isRunning); XCTAssertEqual(starts, 3)
        registry.update(first, state: .error("Offline"), backend: "Test")
        registry.dismissFailure(first)
        XCTAssertEqual(registry.requests.count, 1)
        registry.update(second, state: .result(reply()), backend: "Test")
    }

    @MainActor func testConsentIsLocalToProviderAndClearedWhenRemovingKey() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let provider = ChatProvider(id: suite, displayName: "Fixture", baseURL: "", wireFormat: .openAICompatible,
                                    keychainKey: suite)
        let settings = AiChatSettingsStore(defaults: defaults)
        defer { settings.setApiKey("", for: provider); defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(settings.setApiKey("test-key", for: provider))
        XCTAssertFalse(settings.permitsRequests(to: provider))
        settings.setSharingAllowed(true, for: provider)
        XCTAssertTrue(AiChatSettingsStore(defaults: defaults).permitsRequests(to: provider))
        XCTAssertFalse(settings.permitsRequests(to: ChatModelCatalog.google))
        XCTAssertTrue(settings.setApiKey("", for: provider))
        XCTAssertTrue(settings.setApiKey("replacement", for: provider))
        XCTAssertFalse(settings.permitsRequests(to: provider))
    }

    /// "Get a fresh translation" replaces a cached reply on screen. When the network fails, showing
    /// that reply again would pass it off as the fresh one.
    @MainActor func testFreshTranslationReportsANetworkFailureInsteadOfTheCachedReply() async throws {
        let (settings, book, root) = try translationFixture()
        let blob = #"{"version":1,"syncId":"s","title":"t","model":"cached-model","promptId":"p","generatedAt":"g","entries":{"p0b0":{"text":"猫だ","hash":"","translation":"It is a cat.","explanation":"Cached."}}}"#
        try Data(blob.utf8).write(to: root.appendingPathComponent(FileNames.pretranslations))
        PretranslationStore.invalidate(root: root)
        var requests = 0
        let controller = MangaAiController(settings: settings, isWorker: true) { _, _, _, _, _ in
            requests += 1
            throw URLError(.notConnectedToInternet)
        }
        controller.ask(bubbleText: "猫だ", blockId: "p0b0", book: book)
        guard case .result(let cached) = controller.state else { return XCTFail("\(controller.state)") }
        XCTAssertTrue(cached.response.contains("It is a cat."))
        XCTAssertEqual(requests, 0, "a cached reply needs no request")

        controller.ask(bubbleText: "猫だ", blockId: "p0b0", book: book, forceLive: true)
        try await finished(controller)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(controller.state, .error(URLError(.notConnectedToInternet).localizedDescription))
        XCTAssertFalse(controller.isShowingPretranslation)
    }

    /// A book folder in the library and settings allowed to translate with a made-up key.
    @MainActor private func translationFixture() throws -> (AiChatSettingsStore, BookMetadata, URL) {
        let folder = "AiRequestTest-\(UUID().uuidString)", suite = folder
        let root = try BookStorage.getBooksDirectory().appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = AiChatSettingsStore(defaults: defaults)
        settings.setModel("claude-haiku-4-5")
        let provider = settings.currentProvider, key = settings.apiKey(for: provider)
        XCTAssertTrue(settings.setApiKey("test-key", for: provider))
        settings.setSharingAllowed(true, for: provider)
        addTeardownBlock { @MainActor in
            settings.setApiKey(key, for: provider)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let book = BookMetadata(title: "Fixture", cover: nil, folder: folder, lastAccess: .now, contentType: .mokuro)
        try BookStorage.save(book, inside: root, as: FileNames.metadata)
        return (settings, book, root)
    }

    @MainActor private func finished(_ controller: MangaAiController) async throws {
        let deadline = Date().addingTimeInterval(10)
        while case .loading = controller.state {
            guard Date() < deadline else { return XCTFail("the request did not end") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor func testTranslationMarkdownKeepsTextWithoutLinkOrRemoteImageActions() throws {
        let parsed = try TranslationMarkdownParser().attributedString(for:
            "**Reading** [example](https://example.org/path) ![panel](https://example.org/panel.jpg)")
        XCTAssertTrue(String(parsed.characters).contains("Reading"))
        XCTAssertTrue(String(parsed.characters).contains("example"))
        XCTAssertFalse(parsed.runs.contains { $0.link != nil || $0.imageURL != nil })
    }

    private func reply() -> AiChatEntry {
        .init(bubbleText: "猫", prompt: "Translate", model: "test", response: "Cat", timestampSeconds: 1)
    }
}
