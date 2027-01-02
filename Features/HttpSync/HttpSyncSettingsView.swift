//
//  HttpSyncSettingsView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
import SwiftUI

/// Only these built-in controls may open the browser. Imported content keeps the
/// app's default policy of discarding external links.
enum SeiunWebsite: String {
    case account = "https://seiun.moe/book-sync?tab=sync"
    case support = "https://seiun.moe/support"
    case privacy = "https://seiun.moe/privacy"

    func link(_ title: LocalizedStringKey) -> some View {
        let destination = URL(string: rawValue)!
        return Link(title, destination: destination)
            .environment(\.openURL, OpenURLAction { url in
                url == destination ? .systemAction : .discarded
            })
    }
}

struct HttpSyncSettingsView: View {
    @State private var store = HttpSyncSettingsStore.shared
    @State private var manager = HttpSyncManager.shared
    @State private var usernameField = ""
    @State private var passwordField = ""
    private enum Field { case username, password }
    @FocusState private var focused: Field?
    @State private var connectionTask: Task<Void, Never>?
    @State private var accessError: String?
    @State private var showErrorDetails = false
    @State private var interrupted = HttpSyncDownloadCache.Summary()
    @State private var cleaning = false
    @State private var starting = false

    private var canSignIn: Bool {
        !usernameField.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !passwordField.isEmpty && connectionTask == nil
    }

    var body: some View {
        Form {
            if store.isConfigured {
                Section {
                    LabeledContent("Server", value: "seiun.moe")
                    if let username = store.username {
                        LabeledContent("Username", value: username)
                    }
                    Button("Disconnect this device", role: .destructive) {
                        do {
                            try store.disconnect()
                            manager.cancelSync()
                            HttpSyncBackgroundDownloads.shared.restore()
                            accessError = nil
                        } catch { accessError = error.localizedDescription }
                    }
                }
            } else {
                Section {
                    TextField("Username", text: $usernameField)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused, equals: .username)
                        .submitLabel(.next)
                        .onSubmit { focused = .password }
                        .disabled(connectionTask != nil)
                    SecureField("Password", text: $passwordField)
                        .textContentType(.password)
                        .focused($focused, equals: .password)
                        .submitLabel(.go)
                        .onSubmit { connect() }
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(connectionTask != nil)
                    Button {
                        connect()
                    } label: {
                        HStack {
                            Text("Sign in")
                            if connectionTask != nil { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(!canSignIn)
                    if let accessError { Text(accessError).foregroundStyle(.red) }
                } footer: {
                    Text("Sign in with your Book Sync account. You can also use a library token as your password. Books, reading activity, preferences and translation history, including saved image crops, can sync through seiun.moe.")
                }
            }
            Section {
                if !store.isConfigured {
                    SeiunWebsite.account.link("Create an account")
                        .accessibilityIdentifier("book-sync-account")
                }
                SeiunWebsite.account.link("Manage or delete account")
                    .accessibilityIdentifier("book-sync-delete")
            } header: {
                Text("Book Sync account")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if !store.isConfigured {
                        Text("New accounts include 500 MB.")
                    }
                    Text("Disconnecting leaves your library online. To delete an account you created, sign in on the website, check the username and choose Delete my account.")
                        .accessibilityIdentifier("book-sync-deletion-info")
                }
            }
            if store.isConfigured {
                if let accessError { Text(accessError).foregroundStyle(.red) }
                Section {
                    Label("Reading progress syncs automatically", systemImage: "arrow.triangle.2.circlepath")
                } footer: {
                    Text("Page turns, video playback positions, reading statistics and translation replies sync while this device is connected.")
                }

                Section {
                    Button {
                        starting = true
                        Task { await manager.syncNow(); starting = false }
                    } label: {
                        HStack {
                            Text("Sync now")
                            Spacer()
                            if manager.isSyncing || starting { ProgressView() }
                        }
                    }
                    .disabled(manager.isSyncing || starting || !store.isConfigured)

                    if let progress = manager.progress {
                        HttpSyncProgressView(progress: progress, transfer: manager.transferProgress)
                    }
                    if manager.isSyncing || starting || manager.progress != nil {
                        Button("Cancel sync", role: .cancel) { manager.cancelSync() }
                    }
                } footer: {
                    statusFooter
                }

                Section {
                    LabeledContent("Unused transfers", value: "\(interrupted.count)")
                    LabeledContent("Storage", value: ByteCountFormatter.string(fromByteCount: interrupted.bytes, countStyle: .file))
                    Button("Remove unused transfers", role: .destructive) {
                        cleaning = true
                        Task {
                            _ = await manager.cleanInterruptedDownloads()
                            interrupted = await manager.interruptedDownloadSummary()
                            cleaning = false
                        }
                    }
                    .disabled(cleaning || interrupted.count == 0)
                } header: { Text("Interrupted downloads") }
                  footer: { Text("Interrupted books resume on the next sync. Active transfers are kept; unused transfers older than a week are removed automatically.") }

                if !manager.lastErrors.isEmpty {
                    Section {
                        DisclosureGroup("Sync errors (\(manager.lastErrors.count))", isExpanded: $showErrorDetails) {
                            ForEach(Array(manager.lastErrors.enumerated()), id: \.offset) { _, error in
                                Text(error)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .seiunSettingsScreen()
        .navigationTitle("Private library")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            connectionTask?.cancel()
            passwordField = ""
            guard store.isConfigured else { return }
            manager.syncInBackground()
            HttpStatisticsLane.shared.schedule(flush: true)
        }
        .task(id: store.currentConfig().generation) { await store.restoreUsername() }
        .task(id: store.isConfigured) {
            if store.isConfigured { interrupted = await manager.interruptedDownloadSummary() }
        }
        .onChange(of: manager.isSyncing) { _, _ in
            Task { interrupted = await manager.interruptedDownloadSummary() }
        }
    }

    private func connect() {
        guard canSignIn else { return }
        focused = nil
        accessError = nil
        connectionTask = Task {
            defer { connectionTask = nil }
            do {
                try await store.signIn(username: usernameField, password: passwordField)
                passwordField = ""
                usernameField = ""
                await manager.syncNow()
            } catch is CancellationError {
            } catch let error as HttpSyncError {
                accessError = error.message
            } catch {
                accessError = "Could not reach Book Sync. Check your connection and try again."
            }
        }
    }

    @ViewBuilder
    private var statusFooter: some View {
        if let error = manager.lastError {
            Text(error).foregroundStyle(.red)
        } else if let status = manager.lastStatus {
            Text("Last sync: \(status)")
        }
    }

}

struct HttpSyncProgressView: View {
    let progress: HttpSyncProgress
    var transfer: HttpSyncTransferProgress? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let fraction = progress.fraction {
                ProgressView(value: fraction)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            if let transfer {
                if let fraction = transfer.fraction { ProgressView(value: fraction) }
                Text(transfer.label).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(progress.message)
                .font(.subheadline)
                .foregroundStyle(.primary)
            if let detail = progress.detail, !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
