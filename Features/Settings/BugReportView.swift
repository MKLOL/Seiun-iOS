// SPDX-License-Identifier: GPL-3.0-or-later

import AVKit
import CoreTransferable
import PhotosUI
import UniformTypeIdentifiers
import MessageUI
import SwiftUI
import UIKit

/// Freeze only the typed technical events once. No raw logs, library contents or account details.
struct BugReportDraft {
    static let recipient = "ristachedragos@gmail.com"

    enum Area: String, CaseIterable {
        case general = "General"
        case manga = "Manga"
        case books = "Books & EPUB"
        case video = "Video"
        case podcasts = "Podcasts"
        case dictionary = "Dictionary"
        case anki = "Anki"
        case sync = "Book Sync"
        case statistics = "Statistics"
    }

    var area: Area = .general
    var description = ""
    let version: String
    let device: String
    var logSnapshot: SupportLog.Snapshot?
    var attachLogs = true

    var message: String { description.trimmingCharacters(in: .whitespacesAndNewlines) }
    var bookSyncLog: String? { attachLogs ? logSnapshot?.attachment(for: message) : nil }
    var logsNeedSpace: Bool { attachLogs && logSnapshot != nil && bookSyncLog == nil }
    // Mail and Share are still available if the typed text fills Book Sync's allowance.
    var previewLog: String? { attachLogs ? bookSyncLog ?? logSnapshot?.attachment(for: "") : nil }

    mutating func refreshLogsIfNeeded(from source: SupportLog = .shared) {
        guard logSnapshot?.isCurrent == false else { return }
        logSnapshot = source.snapshot()
    }

    static var current: Self {
        let device = UIDevice.current
        let platform: String
        if ProcessInfo.processInfo.isiOSAppOnMac {
            let os = ProcessInfo.processInfo.operatingSystemVersion
            platform = "Mac (iPad app) · macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        } else {
            platform = "\(device.model) · \(device.systemName) \(device.systemVersion)"
        }
        return Self(version: DiagnosticsReport.installedVersion, device: platform, logSnapshot: SupportLog.shared.snapshot())
    }

    var subject: String { "Seiun bug report – \(area.rawValue) – \(version)" }

    var body: String {
        let details = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompts = """
        What happened?


        What did you expect?


        How can I reproduce it?
        """
        let report = (details.isEmpty ? prompts : details) + "\n\n\nSeiun \(version) · \(area.rawValue)\n\(device)"
        return report + (previewLog.map { "\n\n" + $0 } ?? "")
    }

    var mailURL: URL? {
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = Self.recipient
        parts.queryItems = [
            URLQueryItem(name: "subject", value: subject),
            URLQueryItem(name: "body", value: body.replacingOccurrences(of: "\n", with: "\r\n")),
        ]
        // Keep a literal plus in a description even in clients that parse query items as forms.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url
    }
}

/// Photos provides a short-lived file. Hold a private copy only while exporting
/// the reviewed MP4. The original filename and Photos identifiers stay local.
private nonisolated final class PickedReportMovie: Transferable {
    let url: URL
    private init(_ source: URL) throws {
        let ext = source.pathExtension.lowercased() == "mov" ? "mov" : "mp4"
        url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        try FileManager.default.copyItem(at: source, to: url)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try PickedReportMovie($0.file) }
    }
}

private struct ReportMoviePreview: View {
    @State private var player: AVPlayer
    init(_ video: BugReportVideo) {
        _player = State(initialValue: AVPlayer(url: video.url))
    }
    var body: some View {
        VideoPlayer(player: player).onDisappear { player.pause() }
    }
}

struct BugReportView: View {
    let area: BugReportDraft.Area
    let source: BugReportSource?
    @State private var draftID = UUID()

    init(area: BugReportDraft.Area = .general, source: BugReportSource? = nil) {
        self.area = area
        self.source = source
    }

    var body: some View {
        // Give each report its own delivery ID, picker tasks, text and private
        // media. Starting another never reuses a completed report's state.
        BugReportEditor(area: area, source: source) { draftID = UUID() }
            .id(draftID)
            .onAppear { if source == nil { BugReportPresenter.shared.inSettings = true } }
            .onDisappear { if source == nil { BugReportPresenter.shared.inSettings = false } }
    }
}

private struct BugReportEditor: View {
    private enum CopyItem { case address, template, reportID }
    private enum Sheet: String, Identifiable {
        case mail, share, preview, videoPreview, logs
        var id: String { rawValue }
    }
    let source: BugReportSource?
    let initialArea: BugReportDraft.Area
    let another: () -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var draft: BugReportDraft
    @State private var copied: CopyItem?
    @State private var selection: PhotosPickerItem?
    @State private var attachment: BugReportImage?
    @State private var video: BugReportVideo?
    @State private var pickedMovie: PhotosPickerItem?
    @State private var pickingFile = false
    @State private var movieFile: URL?
    private var importingVideo: Bool { pickedMovie != nil || movieFile != nil }
    @State private var capturingScreen = false
    private var preparing: Bool { capturingScreen || loading || selection != nil || importingVideo }
    @State private var loading = false
    @State private var sheet: Sheet?
    @State private var notice: String?
    @State private var mailResult: MFMailComposeResult?
    @State private var delivery = BookSyncBugDelivery()
    @State private var confirming = false
    @State private var confirmingDiscard = false
    @State private var connectionAtReview: UInt64 = 0
    @Environment(\.dismiss) private var dismiss

    init(area: BugReportDraft.Area, source: BugReportSource?, another: @escaping () -> Void) {
        self.source = source
        self.initialArea = area
        self.another = another
        var draft = BugReportDraft.current
        draft.area = area
        _draft = State(initialValue: draft)
    }

    private var connected: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if Self.offlineReceipt { return true }
        #endif
        return BookSyncBugReport.canSend(using: HttpSyncSettingsStore.shared.currentConfig())
    }

    private var hasDraft: Bool {
        delivery.receipt == nil && (draft.area != initialArea || !draft.description.isEmpty ||
            attachment != nil || video != nil || preparing)
    }

    private func close() {
        guard !delivery.sending else { return }
        if source == nil { dismiss() } else { BugReportPresenter.shared.close() }
    }

    @ViewBuilder private var draftFields: some View {
        Group {
            Section {
                Picker("Area", selection: $draft.area) {
                    ForEach(BugReportDraft.Area.allCases, id: \.self) { area in
                        Text(verbatim: area.rawValue).tag(area)
                    }
                }
                .accessibilityIdentifier("bug-report-area")
                TextField("What happened? How can we reproduce it?", text: $draft.description, axis: .vertical)
                    .lineLimit(3...8)
                    .accessibilityIdentifier("bug-report-message")
            } footer: {
                if source == nil && !ProcessInfo.processInfo.isiOSAppOnMac {
                    Text("When you see a problem, give your iPhone or iPad a gentle shake or take a screenshot. Tap Report a Bug at the top of the screen, then attach a screenshot or a video.")
                        .accessibilityIdentifier("bug-report-shake-help")
                }
            }
            attachmentSection
            logSection
            if connected { bookSyncSection }
            Section {
                Button {
                    send()
                } label: {
                    Label(shareInstead ? "Share report" : "Open email draft",
                          systemImage: shareInstead ? "square.and.arrow.up" : "envelope")
                }
                .disabled(preparing)
                .accessibilityIdentifier("bug-report-email")
                Button {
                    UIPasteboard.general.string = BugReportDraft.recipient
                    copied = .address
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(copied == .address ? "Email address copied" : "Copy email address")
                        Text(verbatim: BugReportDraft.recipient)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("bug-report-copy-address")
            } footer: {
                if shareInstead {
                    Text("Copy the address, choose your email app and check the recipient and attachment before sending.")
                } else {
                    Text("Review the draft before sending. Leave out passwords, tokens and API keys.")
                }
            }

            if !connected { bookSyncSection }
            Section {
                LabeledContent("Seiun", value: draft.version)
                LabeledContent("Device", value: draft.device)
                Button(copied == .template ? "Report template copied" : "Copy report template") {
                    UIPasteboard.general.string = draft.subject + "\n\n" + draft.body
                    copied = .template
                }
                .accessibilityIdentifier("bug-report-copy-template")
                SeiunWebsite.support.link("Seiun support")
                    .accessibilityIdentifier("bug-report-support")
            } header: {
                Text("Report details")
            } footer: {
                Text("Your report includes these details and the selected area. Copying includes text and any selected logs, without screenshots or video.")
            }
        }
    }

    var body: some View {
        Form {
            if delivery.receipt == nil {
                draftFields
            } else {
                bookSyncSection
                Button("Report Another Bug", systemImage: "plus", action: another)
                    .accessibilityIdentifier("bug-report-another")
                if source == nil {
                    Button("Done", action: close)
                }
            }
        }
        .seiunSettingsScreen()
        .disabled(delivery.sending)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Report a Bug")
        .navigationBarTitleDisplayMode(.inline)
        // Prevent swipe-back and sheet dismissal from bypassing confirmation.
        .navigationBarBackButtonHidden(delivery.sending || hasDraft)
        .interactiveDismissDisabled(delivery.sending || hasDraft)
        .toolbar {
            if source != nil || hasDraft {
                ToolbarItem(placement: .cancellationAction) {
                    Button(delivery.receipt != nil ? "Done" : (hasDraft ? "Cancel" : "Close")) {
                        if hasDraft { confirmingDiscard = true } else { close() }
                    }
                    .disabled(delivery.sending)
                    .accessibilityIdentifier("close-bug-report")
                    .alert("Discard this report?", isPresented: $confirmingDiscard) {
                        Button("Keep Editing", role: .cancel) {}
                        Button("Discard", role: .destructive, action: close)
                    } message: {
                        Text("Your description and any attachment will be lost.")
                    }
                }
            }
        }
        .onChange(of: HttpSyncSettingsStore.shared.currentConfig().generation) {
            confirming = false
            draft.refreshLogsIfNeeded()
            if delivery.receipt == nil { edited() }
        }
        .onChange(of: draft.area) { edited() }
        .onChange(of: draft.description) { edited() }
        .onChange(of: draft.attachLogs) { edited() }
        .onChange(of: attachment?.jpeg) { edited() }
        .onChange(of: video?.url) { edited() }
        .fileImporter(isPresented: $pickingFile, allowedContentTypes: [.movie]) { result in
            do { movieFile = try result.get() }
            catch { notice = "Couldn’t open that video. Choose another file." }
        }
        .task(id: movieFile) {
            guard let file = movieFile else { return }
            defer { movieFile = nil }
            let granted = file.startAccessingSecurityScopedResource()
            defer { if granted { file.stopAccessingSecurityScopedResource() } }
            await prepareVideo { file }
        }
        .task(id: pickedMovie) {
            guard let item = pickedMovie else { return }
            defer { pickedMovie = nil }
            var copy: PickedReportMovie?
            defer { withExtendedLifetime(copy) {} }
            await prepareVideo {
                copy = try await item.loadTransferable(type: PickedReportMovie.self)
                guard let copy else { throw BugReportVideo.Failure.unreadable }
                return copy.url
            }
        }
        .task(id: capturingScreen) {
            guard capturingScreen, let source else { return }
            defer { capturingScreen = false }
            guard let data = await source.capture() else {
                if !Task.isCancelled { notice = "This screen couldn’t be captured. Choose a saved screenshot instead." }
                return
            }
            await prepareScreenshot { data }
        }
        .task(id: selection) {
            guard let item = selection else { return }
            loading = true
            await prepareScreenshot { try await item.loadTransferable(type: Data.self) }
            selection = nil
        }
        .sheet(item: $sheet, onDismiss: finishDelivery) { item in
            switch item {
            case .mail:
                BugReportMailComposer(subject: draft.subject, message: draft.body, jpeg: attachment?.jpeg) { result in
                    mailResult = result
                    sheet = nil
                }
                .interactiveDismissDisabled()
            case .share:
                BugReportShareSheet(subject: draft.subject, message: draft.body, jpeg: attachment?.jpeg, video: video)
            case .logs:
                NavigationStack {
                    ScrollView {
                        Text(verbatim: draft.previewLog ?? "")
                            .font(.system(.footnote, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("bug-report-log-text")
                            .padding()
                    }
                    .navigationTitle("Attached logs")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { sheet = nil }.accessibilityIdentifier("bug-report-close-logs") }
                }
            case .videoPreview:
                if let video {
                    NavigationStack {
                        ReportMoviePreview(video)
                            .navigationTitle("Video preview")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar { Button("Done") { sheet = nil } }
                    }
                }
            case .preview:
                if let attachment {
                    NavigationStack {
                        image(attachment)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .seiunScreen()
                            .navigationTitle("Screenshot")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar { Button("Done") { sheet = nil } }
                    }
                }
            }
        }
        .alert("Report a Bug", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(notice ?? "") }
    }

    private func edited() {
        copied = nil
        delivery.edited()
    }

    @ViewBuilder private var bookSyncSection: some View {
        let report = BookSyncBugReport(draft: draft, attachment: attachment, video: video)
        Section {
            if let id = delivery.receipt {
                Label("Sent to Book Sync", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                LabeledContent("Report ID") {
                    Text(verbatim: id).monospaced().textSelection(.enabled)
                }
                .accessibilityIdentifier("bug-report-id")
                Button(copied == .reportID ? "Report ID copied" : "Copy report ID") {
                    UIPasteboard.general.string = id
                    copied = .reportID
                }
                .accessibilityIdentifier("bug-report-copy-id")
            } else if delivery.sending {
                ProgressView("Sending to Book Sync…")
            } else {
                if connected {
                    Button {
                        connectionAtReview = HttpSyncSettingsStore.shared.currentConfig().generation
                        confirming = true
                    } label: {
                        Label(delivery.failure == nil ? "Send to Book Sync" : "Retry with Book Sync",
                              systemImage: "paperplane")
                    }
                    .disabled(preparing || report.validationError != nil)
                    .accessibilityIdentifier("bug-report-send")
                    .alert("Send to Book Sync?", isPresented: $confirming) {
                        Button("Cancel", role: .cancel) {}
                        Button("Send") {
                            Task {
                                let config = HttpSyncSettingsStore.shared.currentConfig()
                                guard config.generation == connectionAtReview else {
                                    notice = "Your Book Sync connection changed. Review the report and try again."
                                    return
                                }
                                #if DEBUG && targetEnvironment(simulator)
                                if Self.offlineReceipt {
                                    await submitOffline(report)
                                    return
                                }
                                #endif
                                await delivery.submit(report, config: config)
                            }
                        }
                        .accessibilityIdentifier("bug-report-confirm")
                    } message: {
                        let logging = draft.attachLogs ? "Includes recent app logs." : "No logs included."
                        let included = video != nil ? "Includes the selected video and any recorded sound."
                            : (attachment == nil ? "No screenshot or video." : "Includes the screenshot shown above.")
                        Text("\(report.area) · Seiun \(report.version)\n\(report.device)\n\n\(included) \(logging) Your description and these details go to the Book Sync administrator at seiun.moe through your account. Reports expire after 30 days. Check for private information before sending.")
                    }
                }
                if let failure = delivery.failure {
                    Text(failure.message).foregroundStyle(.red)
                        .accessibilityIdentifier("bug-report-error")
                }
                if !connected || delivery.failure == .connection {
                    NavigationLink {
                        HttpSyncSettingsView()
                    } label: {
                        Label(connected ? "Book Sync settings" : "Connect to Book Sync",
                              systemImage: "arrow.triangle.2.circlepath")
                    }
                    .accessibilityIdentifier("bug-report-connect")
                }
            }
        } footer: {
            if delivery.receipt != nil {
                Text("Keep the ID for follow-up. Only the administrator can read the report for up to 30 days.")
            } else if !connected {
                Text("Connecting enables library sync and private bug reports. You can also use email without an account.")
            } else if let problem = report.validationError {
                Text(problem.message)
            } else {
                Text("Only the Book Sync administrator can read your report. It expires after 30 days. Leave out passwords, tokens and API keys.")
            }
        }
    }

    private var logSection: some View {
        Section {
            HStack {
                Button { draft.attachLogs.toggle() } label: {
                    Label("Attach logs", systemImage: draft.attachLogs ? "checkmark.square.fill" : "square")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("bug-report-logs")
                .accessibilityValue(draft.attachLogs ? "Checked" : "Unchecked")
                .accessibilityAddTraits(draft.attachLogs ? .isSelected : [])
                if draft.attachLogs {
                    Button("Preview") { sheet = .logs }
                        .frame(minHeight: 44)
                        .accessibilityLabel("Preview logs")
                        .accessibilityIdentifier("bug-report-preview-logs")
                }
            }
            .buttonStyle(.borderless)
        } footer: {
            Text("Recent app events and times, such as playback or sync errors. No file names, reading content, account details or passwords. Included only when you send or share this report.")
        }
    }

    @ViewBuilder private var attachmentSection: some View {
        Section {
            if let attachment {
                Button { sheet = .preview } label: {
                    image(attachment).frame(maxWidth: .infinity, maxHeight: sizeClass == .compact ? 120 : 190)
                }
                .accessibilityLabel("Preview screenshot")
                .accessibilityIdentifier("bug-report-preview")
                Button("Remove screenshot", role: .destructive) { self.attachment = nil }
                    .accessibilityIdentifier("bug-report-remove")
            }
            if let video {
                Button { sheet = .videoPreview } label: {
                    Label("Preview video · \(Int(video.duration.rounded()))s · \(ByteCountFormatter.string(fromByteCount: Int64(video.byteCount), countStyle: .binary))",
                          systemImage: "play.rectangle")
                }
                .accessibilityIdentifier("bug-report-video-preview")
                Button("Remove video", role: .destructive) { self.video = nil }
                    .accessibilityIdentifier("bug-report-video-remove")
            }
            if preparing {
                ProgressView(importingVideo ? "Preparing video…" : "Preparing screenshot…")
            } else {
                if source != nil {
                    Button { capturingScreen = true } label: {
                        Label("Capture app screen", systemImage: "camera.viewfinder")
                    }
                    .accessibilityIdentifier("bug-report-capture")
                }
                PhotosPicker(selection: $selection, matching: .images) {
                    Label("Choose saved screenshot", systemImage: "photo")
                }
                .accessibilityIdentifier("bug-report-pick")
                PhotosPicker(selection: $pickedMovie, matching: .videos) {
                    Label("Choose video from Photos", systemImage: "video")
                }
                .accessibilityIdentifier("bug-report-video-photos")
                Button { pickingFile = true } label: {
                    Label("Choose video from Files", systemImage: "folder")
                }
                .accessibilityIdentifier("bug-report-video-files")
            }
        } header: {
            Text("Attachment (optional)")
        } footer: {
            Text("Attach one screenshot or video. Check the picture and sound before sending. Compressed video limit is 10 MB, or 40 MB for Book Sync admins.")
        }
        .disabled(preparing)
    }

    private func image(_ attachment: BugReportImage) -> some View {
        Image(decorative: attachment.pixels, scale: 1)
            .resizable().scaledToFit()
    }

    private func prepareScreenshot(_ load: () async throws -> Data?) async {
        defer { loading = false }
        do {
            guard let data = try await load() else { throw CocoaError(.fileReadCorruptFile) }
            try Task.checkCancellation()
            let prepared = try await Task.detached(priority: .userInitiated) {
                try BugReportImage.sanitized(data)
            }.value
            try Task.checkCancellation()
            video = nil
            attachment = prepared
        } catch {
            if !Task.isCancelled {
                notice = attachment == nil && video == nil ? "Couldn’t open that image. Choose another screenshot."
                    : "Couldn’t open that image. The previous attachment is still here."
            }
        }
    }

    private func prepareVideo(_ load: () async throws -> URL) async {
        do {
            let file = try await load()
            try Task.checkCancellation()
            let config = HttpSyncSettingsStore.shared.currentConfig()
            let limit = await BookSyncBugReport.videoLimit(config: config)
            let prepared = try await BugReportVideo.prepare(file, maximumBytes: limit)
            try Task.checkCancellation()
            attachment = nil
            video = prepared
        } catch {
            guard !Task.isCancelled else { return }
            let reason = (error as? BugReportVideo.Failure)?.errorDescription ?? "Couldn’t open the video. Try another file."
            notice = reason + (attachment == nil && video == nil ? "" : " The previous attachment is still here.")
        }
    }

    private var shareInstead: Bool {
        video != nil || !MFMailComposeViewController.canSendMail() && (attachment != nil || (draft.mailURL?.absoluteString.utf8.count ?? 0) > 1800)
    }

    private func send() {
        if shareInstead {
            sheet = .share
        } else if MFMailComposeViewController.canSendMail() {
            sheet = .mail
        } else if let url = draft.mailURL {
            // Only this built-in mailto is opened. Imported links remain blocked.
            UIApplication.shared.open(url) { opened in
                if !opened { notice = "Couldn’t open an email app. Copy the address and report text below to use webmail." }
            }
        }
    }

    private func finishDelivery() {
        defer { mailResult = nil }
        if mailResult == .failed { notice = "Mail couldn’t send the report. Your draft is still here." }
        if mailResult == .sent { close() }
    }

    #if DEBUG && targetEnvironment(simulator)
    private static let offlineReceipt = HoshiAutomation.fixtureEnvironment["HOSHI_UI_TESTING_OFFLINE_REPORT"] == "1"

    /// Exercise the real receipt path without an account or a network request.
    private func submitOffline(_ report: BookSyncBugReport) async {
        guard report.video == nil else { return } // Video uses a separate file transport.
        let config = HttpSyncConfig(baseURL: HttpSyncSettingsStore.defaultBaseURL, token: "offline-fixture")
        await delivery.submit(report, config: config) { request in
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: nil)
            else { throw URLError(.badURL) }
            return (try JSONEncoder().encode(["id": url.lastPathComponent]), response)
        }
    }
    #endif
}
