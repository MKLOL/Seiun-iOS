import XCTest
@testable import Sui_Manga

nonisolated final class AiRequestLifetimeTests: XCTestCase {
    @MainActor func testScreenshotHistoryDisplayPreservesOrderAndCancelsWithoutRewritingSync() async throws {
        let folder = "HistoryRead-\(UUID())"
        let root = try BookStorage.getBooksDirectory().appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let book = BookMetadata(title: "Fixture", cover: nil, folder: folder, lastAccess: .now, contentType: .mokuro)
        try BookStorage.save(book, inside: root, as: FileNames.metadata)
        let image = AiChatImage(mimeType: "image/png", base64Data: Data(repeating: 255, count: 256 * 1024).base64EncodedString())
        let crop = AiChatEntry(bubbleText: "Screenshot", prompt: "Translate", model: "Fixture",
                               response: "猫", timestampSeconds: 1, screenshotImage: image)
        let text = AiChatEntry(bubbleText: "犬", prompt: "Translate", model: "Fixture",
                               response: "Dog", timestampSeconds: 2)
        let file = root.appendingPathComponent(FileNames.aiChatLog)
        let legacy = try JSONEncoder().encode(AiChatLog(entries: [crop]))
        try legacy.write(to: file, options: .atomic)
        let store = AiChatHistoryStore()
        let original = await store.loadForDisplay(folder: folder)
        XCTAssertEqual(original?.entries, [crop])
        XCTAssertEqual(try Data(contentsOf: file), legacy)

        XCTAssertTrue(store.append(text, folder: folder).added)
        XCTAssertFalse(store.append(crop, folder: folder).added)
        let appended = await store.loadForDisplay(folder: folder)
        XCTAssertEqual(appended?.entries, [crop, text])
        XCTAssertEqual(appended, store.load(folder: folder))
        XCTAssertLessThan(try Data(contentsOf: file).count, image.base64Data.utf8.count + 2048)

        let cancelled = Task { @MainActor in await store.loadForDisplay(folder: folder) }
        cancelled.cancel()
        let synced = AiChatLog(entries: [text])
        try BookStorage.save(synced, inside: root, as: FileNames.aiChatLog)
        let result = await cancelled.value
        XCTAssertNil(result)
        let reloaded = await store.loadForDisplay(folder: folder)
        XCTAssertEqual(reloaded, synced)
        XCTAssertEqual(store.load(folder: folder), synced)
    }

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

    @MainActor func testCustomModelEditsCannotReassignAProviderKey() {
        let google = "gemini-example"
        XCTAssertNil(AiSettingsView.keyProvider(for: "", savedModel: google))
        XCTAssertNil(AiSettingsView.keyProvider(for: "   ", savedModel: google))
        XCTAssertNil(AiSettingsView.keyProvider(for: "gpt-5", savedModel: google))
        XCTAssertNil(AiSettingsView.keyProvider(for: " \(google) ", savedModel: google))
        XCTAssertEqual(AiSettingsView.keyProvider(for: " claude-example ", savedModel: "claude-example"), ChatModelCatalog.anthropic)
        XCTAssertEqual(AiSettingsView.keyProvider(for: "gpt-5", savedModel: "gpt-5"), ChatModelCatalog.openAI)
    }

    @MainActor func testSavedSyncedAndCustomGeminiModelsStayDisabledWithoutFallback() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("gemini-2.5-flash", forKey: "aiChat.model")
        defaults.set(["google", "openai"], forKey: "aiChat.consentedProviders.v1")
        let settings = AiChatSettingsStore(defaults: defaults)
        XCTAssertFalse(ChatModelCatalog.providers.contains(ChatModelCatalog.google))
        XCTAssertFalse(ChatModelCatalog.models.contains { $0.provider == ChatModelCatalog.google })
        XCTAssertEqual(settings.model, "gemini-2.5-flash")
        XCTAssertNil(settings.lastEditedAt)
        XCTAssertEqual(settings.currentProvider, ChatModelCatalog.google)
        XCTAssertFalse(settings.isConfigured)
        XCTAssertFalse(settings.canTranslate)
        XCTAssertTrue(settings.applyFromSync(model: "gemini-3.6-flash", promptText: "Text", imagePromptText: "Panel",
                                             remoteLastEditedAt: "2026-10-01T00:00:00Z"))
        XCTAssertEqual(settings.currentBlob()?.model, "gemini-3.6-flash")
        XCTAssertFalse(settings.canTranslate)
        for id in ["gemini", " GEMINI-custom ", "models/gemini-3.1-pro-preview", "google/gemini-other", "google:gemini-test"] {
            settings.setModel(id)
            XCTAssertEqual(settings.currentProvider, ChatModelCatalog.google, id)
            XCTAssertNil(settings.authorizedKey(for: settings.currentProvider), id)
            XCTAssertFalse(settings.canTranslate, id)
        }
        for model in ChatModelCatalog.models {
            XCTAssertTrue(model.provider.isAvailable)
            XCTAssertEqual(ChatModelCatalog.provider(forModelId: model.id), model.provider)
        }
        XCTAssertEqual(ChatModelCatalog.provider(forModelId: "other-custom-id"), ChatModelCatalog.openAI)
    }

    @MainActor func testRetiredProviderOnlyAllowsRemovingAnExistingKey() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let provider = ChatProvider(id: "google", displayName: "Fixture", baseURL: "", wireFormat: .unavailable, keychainKey: suite)
        defer { Keychain.set(nil, for: suite); defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(Keychain.set("fixture", for: suite))
        defaults.set(["google"], forKey: "aiChat.consentedProviders.v1")
        let settings = AiChatSettingsStore(defaults: defaults)
        XCTAssertNil(settings.authorizedKey(for: provider))
        XCTAssertFalse(settings.setApiKey("replacement", for: provider))
        XCTAssertEqual(settings.apiKey(for: provider), "fixture")
        XCTAssertTrue(settings.setApiKey("", for: provider))
        XCTAssertNil(Keychain.get(suite))
    }

    func testGeminiIsBlockedAtBothTransportsEvenWithADifferentProvider() async {
        // Empty key keeps this test offline even if routing regresses.
        let image = AiChatImage(mimeType: "image/png", base64Data: "")
        for (provider, model) in [(ChatModelCatalog.google, "gpt-5"), (ChatModelCatalog.openAI, "models/Gemini-test")] {
            do {
                _ = try await CloudChat.complete(provider: provider, apiKey: "", model: model, prompt: "", bubbleText: "猫")
                XCTFail("Text translation should be unavailable")
            } catch { XCTAssertEqual(error.localizedDescription, CloudChat.unavailableMessage) }
            do {
                _ = try await CloudChat.completeImage(provider: provider, apiKey: "", model: model, prompt: "", image: image)
                XCTFail("Image translation should be unavailable")
            } catch { XCTAssertEqual(error.localizedDescription, CloudChat.unavailableMessage) }
        }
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

    @MainActor func testSavedMangaWithoutPermissionNeverSendsARequestOrWritesHistory() async throws {
        let (settings, book, root) = try translationFixture()
        let provider = settings.currentProvider
        settings.setSharingAllowed(false, for: provider)
        let folder = try XCTUnwrap(book.folder)
        let file = root.appendingPathComponent(FileNames.pretranslations)
        let hash = PretranslationStore.textHash("猫だ")
        let blob = #"{"version":1,"entries":{"p0b0":{"text":"猫だ","hash":"\#(hash)","translation":"A cat.","explanation":"Saved."}}}"#
        try Data(blob.utf8).write(to: file, options: .atomic)
        PretranslationStore.invalidate(root: root)
        defer { PretranslationStore.invalidate(root: root) }
        var sent = 0
        let controller = MangaAiController(settings: settings) { _, _, _, _, _ in
            sent += 1
            XCTFail("A saved bubble should never need the API")
            return ""
        }
        controller.onEntryPersisted = { _, _ in XCTFail("Saved content is not a live conversation") }
        for id in ["p0b0", "p1b9"] {
            controller.ask(bubbleText: "猫だ", blockId: id, book: book, offlineOnly: true)
            guard case .result(let reply) = controller.state else { return XCTFail("Missing saved translation") }
            XCTAssertTrue(controller.isShowingPretranslation)
            XCTAssertTrue(reply.response.contains("A cat."))
            controller.askLive()
            controller.dismiss()
        }
        controller.ask(bubbleText: "犬だ", blockId: "p0b0", book: book)
        XCTAssertFalse(controller.isPresented)
        XCTAssertTrue(AiChatHistoryStore.shared.load(folder: folder).entries.isEmpty)
        settings.setSharingAllowed(true, for: provider)
        try FileManager.default.removeItem(at: file)
        PretranslationStore.invalidate(root: root)
        controller.ask(bubbleText: "猫だ", blockId: "p0b0", book: book, offlineOnly: true)
        XCTAssertFalse(controller.isPresented, "A stale EN control must not start a live translation")
        await Task.yield()
        XCTAssertEqual(sent, 0)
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

    /// Every provider reports in its own way that a reply ended at a length limit or in a safety
    /// filter. The first is shown and saved with a note, unless no answer had begun; the second is
    /// always an error, and so is a reply that a failure of the service ended.
    @MainActor func testAReplyCutOffAtALengthLimitSaysSoAndIsSavedThatWay() async throws {
        func anthropic(_ text: String, _ reason: String) throws -> String {
            try AnthropicChatClient.parseResponse(JSONSerialization.data(withJSONObject: [
                "content": text.isEmpty ? [] : [["type": "text", "text": text]], "stop_reason": reason]))
        }
        func openAi(_ text: String, _ reason: String) throws -> String {
            try OpenAiChatClient.parseResponse(JSONSerialization.data(withJSONObject: [
                "choices": [["message": ["content": text], "finish_reason": reason]]]))
        }
        let clients: [(name: String, parse: (String, String) throws -> String, complete: String, limits: [String], filters: [String], failures: [String])] = [
            ("Anthropic", anthropic, "end_turn", ["max_tokens", "model_context_window_exceeded"], ["refusal"], []),
            ("OpenAI", openAi, "stop", ["length"], ["content_filter"], ["insufficient_system_resource", "aborted"]),
        ]
        for client in clients {
            XCTAssertEqual(try client.parse("The cat sleeps.", client.complete), "The cat sleeps.", client.name)
            for limit in client.limits {
                let reply = try client.parse("The cat", limit)
                XCTAssertTrue(reply.hasPrefix("The cat\n"), client.name)
                let shown = String(try TranslationMarkdownParser().attributedString(for: AiThinkingTextSanitizer.strip(reply)).characters)
                XCTAssertTrue(shown.contains("This reply was cut off"), "\(client.name): \(shown)")
                // A model can spend the whole limit before it answers.
                for empty in ["", "<think>The bubble says"] {
                    XCTAssertThrowsError(try client.parse(empty, limit), client.name) { error in
                        XCTAssertTrue(error.localizedDescription.contains("length limit"), "\(client.name): \(error.localizedDescription)")
                    }
                }
            }
            // A safety filter can stop a reply halfway or before it begins. Neither is an answer.
            for filter in client.filters {
                for text in ["The cat", ""] {
                    XCTAssertThrowsError(try client.parse(text, filter), "\(client.name), \(filter)") { error in
                        XCTAssertTrue(error.localizedDescription.contains("declined to answer"), "\(client.name), \(filter): \(error.localizedDescription)")
                    }
                }
            }
            for failure in client.failures {
                XCTAssertThrowsError(try client.parse("The cat", failure), "\(client.name), \(failure)") { error in
                    XCTAssertTrue(error.localizedDescription.contains("before the reply was complete (\(failure))"), "\(client.name): \(error.localizedDescription)")
                }
            }
        }
        // Current Claude models think before they answer, and the limit counts that too. What they
        // thought is not the answer.
        func thinking(_ answer: [String], _ reason: String) throws -> String {
            let blocks: [[String: Any]] = [["type": "thinking", "thinking": "The bubble says", "signature": "x"]] + answer.map { ["type": "text", "text": $0] }
            return try AnthropicChatClient.parseResponse(JSONSerialization.data(withJSONObject: ["content": blocks, "stop_reason": reason]))
        }
        XCTAssertEqual(try thinking(["The cat sleeps."], "end_turn"), "The cat sleeps.")
        XCTAssertThrowsError(try thinking([], "max_tokens")) { XCTAssertTrue($0.localizedDescription.contains("length limit"), $0.localizedDescription) }
        let request = try JSONSerialization.jsonObject(with: AnthropicChatClient.buildRequestBody(
            model: "claude-haiku-4-5", maxTokens: AnthropicChatClient.maxTokens, prompt: "Translate", bubbleText: "猫")) as? [String: Any]
        XCTAssertEqual(request?["max_tokens"] as? Int, 8192)
        // A compatible service's own name for a complete reply, and OpenAI's words for a refusal.
        XCTAssertEqual(try openAi("The cat sleeps.", "eos"), "The cat sleeps.")
        XCTAssertThrowsError(try OpenAiChatClient.parseResponse(Data(#"{"choices": [{"message": {"content": null, "refusal": "I can't help with that."}, "finish_reason": "stop"}]}"#.utf8))) { error in
            XCTAssertTrue(error.localizedDescription.contains("declined to answer"), error.localizedDescription)
        }

        let (settings, book, root) = try translationFixture()
        let controller = MangaAiController(settings: settings, isWorker: true) { _, _, _, _, _ in try anthropic("The cat", "max_tokens") }
        controller.ask(bubbleText: "猫が", book: book)
        try await finished(controller)
        guard case .result(let entry) = controller.state else { return XCTFail("\(controller.state)") }
        XCTAssertTrue(entry.response.contains("This reply was cut off"))
        let saved = AiChatHistoryStore.shared.load(folder: root.lastPathComponent).entries
        XCTAssertEqual(saved.map(\.response), [entry.response], "the saved reply carries the note as well")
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
