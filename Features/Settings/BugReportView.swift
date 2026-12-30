// SPDX-License-Identifier: GPL-3.0-or-later

import PhotosUI
import MessageUI
import SwiftUI
import UIKit

/// Never read diagnostics, account details, file names or reading history for a draft.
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

    static var current: Self {
        let device = UIDevice.current
        let platform: String
        if ProcessInfo.processInfo.isiOSAppOnMac {
            let os = ProcessInfo.processInfo.operatingSystemVersion
            platform = "Mac (iPad app) · macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        } else {
            platform = "\(device.model) · \(device.systemName) \(device.systemVersion)"
        }
        return Self(version: DiagnosticsReport.installedVersion, device: platform)
    }

    var subject: String { "Seiun bug report – \(area.rawValue) – \(version)" }

    var body: String {
        let details = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompts = """
        What happened?


        What did you expect?


        How can I reproduce it?
        """
        return (details.isEmpty ? prompts : details) + "\n\n\nSeiun \(version) · \(area.rawValue)\n\(device)"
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

struct BugReportView: View {
    private enum CopyItem { case address, template, reportID }
    private enum Sheet: String, Identifiable {
        case mail, share, preview
        var id: String { rawValue }
    }
    let source: BugReportSource?
    @State private var draft: BugReportDraft
    @State private var copied: CopyItem?
    @State private var selection: PhotosPickerItem?
    @State private var attachment: BugReportImage?
    @State private var loading = false
    @State private var sheet: Sheet?
    @State private var notice: String?
    @State private var mailResult: MFMailComposeResult?
    @State private var delivery = BookSyncBugDelivery()
    @State private var confirming = false
    @State private var connectionAtReview: UInt64 = 0
    @Environment(\.dismiss) private var dismiss

    init(area: BugReportDraft.Area = .general, source: BugReportSource? = nil) {
        self.source = source
        var draft = BugReportDraft.current
        draft.area = area
        _draft = State(initialValue: draft)
    }

    private var connected: Bool {
        BookSyncBugReport.canSend(using: HttpSyncSettingsStore.shared.currentConfig())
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
                    Text("When you see a problem, give your iPhone or iPad a gentle shake or take a screenshot. Tap Report a Bug at the top of the screen, then capture the app screen or choose your saved screenshot.")
                        .accessibilityIdentifier("bug-report-shake-help")
                }
            }
            screenshotSection
            if connected { bookSyncSection }
            Section {
                Button {
                    send()
                } label: {
                    Label(shareInstead ? "Share report" : "Open email draft",
                          systemImage: shareInstead ? "square.and.arrow.up" : "envelope")
                }
                .disabled(loading || selection != nil)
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
                Text("Seiun includes these details and your selected area. No logs or library files are attached. Copying the report copies text only.")
            }
        }
    }

    var body: some View {
        Form {
            if delivery.receipt == nil {
                draftFields
            } else {
                // Keep the confirmed ID visible until the user closes this report.
                // The old form and its alternate send actions are no longer active.
                bookSyncSection
                if source == nil {
                    Button("Done") { dismiss() }
                }
            }
        }
        .seiunSettingsScreen()
        .disabled(delivery.sending)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Report a Bug")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(delivery.sending)
        .interactiveDismissDisabled(delivery.sending)
        .toolbar {
            if source != nil {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { BugReportPresenter.shared.close() }
                        .disabled(delivery.sending)
                        .accessibilityIdentifier("close-bug-report")
                }
            }
        }
        .onAppear { if source == nil { BugReportPresenter.shared.inSettings = true } }
        .onDisappear { if source == nil { BugReportPresenter.shared.inSettings = false } }
        .onChange(of: draft.area) { edited() }
        .onChange(of: draft.description) { edited() }
        .onChange(of: attachment?.jpeg) { edited() }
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
                BugReportShareSheet(subject: draft.subject, message: draft.body, jpeg: attachment?.jpeg)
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
        let report = BookSyncBugReport(draft: draft, attachment: attachment)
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
                    .disabled(loading || selection != nil || report.validationError != nil)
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
                                await delivery.submit(report, config: config)
                            }
                        }
                        .accessibilityIdentifier("bug-report-confirm")
                    } message: {
                        let image = attachment == nil ? "No screenshot attached." : "Includes the screenshot shown above."
                        Text("\(report.area) · Seiun \(report.version)\n\(report.device)\n\n\(image) Your description and these details go to the Book Sync administrator at dragos.games through your account. Reports expire after 30 days. Check for private information before sending.")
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

    @ViewBuilder private var screenshotSection: some View {
        Section {
            if let attachment {
                Button { sheet = .preview } label: {
                    image(attachment).frame(maxWidth: .infinity, maxHeight: 190)
                }
                .accessibilityLabel("Preview screenshot")
                .accessibilityIdentifier("bug-report-preview")
                Button("Remove screenshot", role: .destructive) { self.attachment = nil }
                    .accessibilityIdentifier("bug-report-remove")
            }
            if loading {
                ProgressView("Preparing screenshot…")
            } else {
                if let source {
                    Button {
                        guard let data = source.capture() else {
                            notice = "This screen couldn’t be captured. Choose a saved screenshot instead."
                            return
                        }
                        loading = true
                        Task { await prepareScreenshot { data } }
                    } label: {
                        Label("Capture app screen", systemImage: "camera.viewfinder")
                    }
                    .accessibilityIdentifier("bug-report-capture")
                }
                PhotosPicker(selection: $selection, matching: .images) {
                    Label("Choose saved screenshot", systemImage: "photo")
                }
                .accessibilityIdentifier("bug-report-pick")
            }
        } header: {
            Text("Screenshot (optional)")
        } footer: {
            Text("Check the image for personal information. For video, choose a saved screenshot if the picture is missing.")
        }
        .disabled(loading || selection != nil)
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
            attachment = prepared
        } catch {
            if !Task.isCancelled {
                notice = attachment == nil ? "Couldn’t open that image. Choose another screenshot."
                    : "Couldn’t open that image. The previous screenshot is still attached."
            }
        }
    }

    private var shareInstead: Bool {
        !MFMailComposeViewController.canSendMail() && (attachment != nil || (draft.mailURL?.absoluteString.utf8.count ?? 0) > 1800)
    }

    private func send() {
        if MFMailComposeViewController.canSendMail() {
            sheet = .mail
        } else if shareInstead {
            sheet = .share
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
        guard mailResult == .sent else { return }
        if source == nil { dismiss() } else { BugReportPresenter.shared.close() }
    }
}
