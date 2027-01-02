import SwiftUI

/// Keep the full store identity inside the app and the short name on the Home Screen.
struct SeiunHeader: View {
    var isWelcome = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .title) private var size: CGFloat = 68

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(spacing: 16))
        layout {
            let edge = min(isWelcome ? size * 1.1 : size, 80)
            Image("SeiunMark")
                .resizable()
                .frame(width: edge, height: edge)
                .clipShape(RoundedRectangle(cornerRadius: edge * 0.225, style: .continuous))
                .shadow(color: .black.opacity(isWelcome ? 0.09 : 0), radius: 10, y: 4)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("Seiun")
                    .font(.system(.largeTitle, design: .serif, weight: .bold))
                Text("Japanese Immersion")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Seiun – Japanese Immersion")
        .accessibilityAddTraits(.isHeader)
    }
}

struct FirstLaunchSetupView: View {
    let setup: FirstLaunchSetup
    let onOpen: (BookMetadata) -> Void
    @State private var dictionaries = DictionaryManager.shared
    @State private var showingTutorial = false
    @State private var downloadFailure: String?
    @ScaledMetric(relativeTo: .title2) private var headingSize: CGFloat = 24
    @ScaledMetric(relativeTo: .body) private var dictionaryTextInset: CGFloat = 28

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if showingTutorial {
                        tutorial
                    } else {
                        dictionarySetup
                    }
                }
                .labelStyle(.titleAndIcon)
                .frame(maxWidth: showingTutorial ? 560 : 506)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .seiunScreen()
            .navigationTitle("Welcome to Seiun")
            .navigationBarTitleDisplayMode(.inline)
        }
        .interactiveDismissDisabled()
    }

    @ViewBuilder private var dictionarySetup: some View {
        SeiunHeader(isWelcome: true)
            .padding(.bottom, 20)
        VStack(alignment: .leading, spacing: 10) {
            Text("Set up your dictionaries")
                .font(.system(size: headingSize, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Text("Download these once to look up Japanese while you read offline.")
                .lineSpacing(2)
        }
        VStack(alignment: .leading, spacing: 0) {
            dictionaryRow("JMdict gives you English definitions.", systemImage: "character.book.closed.ja")
            Divider().padding(.leading, dictionaryTextInset + 14)
            dictionaryRow("Jiten shows how common each word is.", systemImage: "chart.bar")
        }
        .padding(.leading, 19)
        .background(Color.seiunAccent.opacity(0.06), in: RoundedRectangle(cornerRadius: 20))
        .padding(.vertical, 5)
        if dictionaries.hasRecommendedDictionaries {
            Label("Both dictionaries are installed.", systemImage: "checkmark.circle.fill")
            Button {
                showingTutorial = true
            } label: {
                Text("Continue to tutorial")
                    .frame(maxWidth: .infinity)
            }
            .setupPrimaryAction()
            .accessibilityIdentifier("dictionary-setup-continue")
        } else {
            downloadActions
        }
    }

    private func dictionaryRow(_ title: LocalizedStringKey, systemImage: String) -> some View {
        HStack(spacing: 14) {
            SeiunIcon(systemName: systemImage)
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.trailing, 19)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 11)
        .frame(minHeight: 59)
    }

    private var downloadActions: some View {
        VStack(alignment: .leading, spacing: 0) {
            if dictionaries.isImporting || dictionaries.isUpdating {
                ProgressView(dictionaries.currentImport)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .accessibilityIdentifier("dictionary-setup-progress")
            } else {
                if let downloadFailure {
                    Text(downloadFailure).font(.footnote).foregroundStyle(.red)
                        .padding(.bottom, 12)
                }
                Button {
                    downloadFailure = nil
                    dictionaries.importRecommendedDictionaries { success in
                        if !success { downloadFailure = dictionaries.errorMessage }
                    }
                } label: {
                    Text(downloadFailure == nil ? "Download dictionaries (22 MB)" : "Retry download")
                        .frame(maxWidth: .infinity)
                }
                .setupPrimaryAction()
                .accessibilityIdentifier("dictionary-setup-download")
            }
            Button {
                showingTutorial = true
            } label: {
                Text(dictionaries.isImporting || dictionaries.isUpdating ? "Continue to tutorial" : "Continue without downloading")
                    .setupSecondaryLabel()
            }
            .accessibilityIdentifier("dictionary-setup-continue")
            Text("The sample manga has its own offline glossary. You can also download dictionaries later in Settings.")
                .font(.footnote).foregroundStyle(.secondary)
                .lineSpacing(2)
        }
    }

    @ViewBuilder private var tutorial: some View {
        Image("SeiunWelcomePreview")
            .resizable()
            .scaledToFit()
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .accessibilityLabel("Narwhy the narwhal, Pandica the panda and Manatoto the manatee.")
        Text("Seiun Welcome")
            .font(.system(.largeTitle, design: .serif, weight: .bold))
            .accessibilityAddTraits(.isHeader)
        Text("Meet Narwhy, Manatoto and Pandica in three pages of Japanese manga with a built-in glossary.")
        Label("Tap the text in a bubble, then tap a word to look it up.", systemImage: "hand.tap")
        Label("Swipe right for page 2. Tap the bottom bubble, then EN for its English translation.", systemImage: "character.book.closed")
        Label("To see the + on a word card, choose a deck and note type in Anki settings.", systemImage: "plus.square")
        if let error = setup.errorMessage {
            Text("Couldn’t open the sample. \(error)").foregroundStyle(.red)
        }
        VStack(spacing: 0) {
            Button {
                Task {
                    if let book = await setup.openSample() { onOpen(book) }
                }
            } label: {
                HStack {
                    if setup.isOpening { ProgressView().tint(Color.seiunOnAccent) }
                    Text(setup.isOpening ? "Opening sample…" : "Read sample manga")
                }.frame(maxWidth: .infinity)
            }
            .setupPrimaryAction()
            .accessibilityIdentifier("read-tutorial-manga")
            Button {
                setup.finish()
            } label: {
                Text("Go to my library").setupSecondaryLabel()
            }
        }
        .disabled(setup.isOpening)
    }
}

private extension View {
    func setupPrimaryAction() -> some View {
        self
            .font(.headline)
            .multilineTextAlignment(.center)
            .seiunProminentButton()
            .buttonBorderShape(.capsule)
            .controlSize(.large)
    }

    func setupSecondaryLabel() -> some View {
        self
            .font(.body.weight(.medium))
            .multilineTextAlignment(.center)
            .padding(.vertical, 15)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
    }
}

struct PrivacyPolicyView: View {
    var body: some View {
        List {
            Section("Your library") {
                Text("Seiun stores your imported books, dictionaries and reading history on this device. Removing a book from your library keeps its reading history in Statistics. Optional usage reporting is separate. The tutorial and its glossary work offline.")
                Text("Seiun stores and transcribes imported recordings on this device. For the first transcription, iOS downloads Apple’s Japanese speech model. Back up saves a recording to your connected library or, if you have no library connected, to iCloud. Depending on your settings, device backups may also include local recordings and transcripts. Remove backup deletes only the copy Seiun made and does not change your device backups. You can also export a line of text and its audio to Anki without making a backup.")
                Text("When you import a link, Seiun contacts the site in that link to download the archive and, for supported reader links, its catalogue information and matching text file. Optional text recognition for manga images runs on this device.")
                Text("Videos and subtitle files stay on your device or drive unless you choose Upload in Video → Book Sync. This sends the video, title, Japanese subtitles and translated SRT to your private library at seiun.moe. Anyone using that library can download the three files. Removing a local video leaves the library copy intact. When connected, Seiun automatically syncs playback positions for matching videos, including local and linked files. These small records include a movie fingerprint, a device identifier, position, duration and save time. If you turn on iCloud video positions, Seiun saves the video identifier, position, duration and save time to your private iCloud database. Devices using the same Apple Account can resume the video. When a library is connected, positions are specific to that library. This option sends no video or subtitles to iCloud. Imported SRT translations work offline without a provider key. Seiun does not send the video, subtitle files or their translations to a translation provider. Optional Japanese speech recognition runs on device.")
                Text("When you choose Upload artwork and confirm, Seiun sends the show artwork to your connected Book Sync library. Apple Vision recognizes text in video frames on your device. Optional subtitle translation with Apple Translation runs on your device and may require a language download.")
                Text("Video and podcast histories include titles, times, playback positions, pauses, taps and study actions. For regular readers these detailed records stay on this device unless you share an export. To stop recording, export or clear either history, open the chart in Video or Podcasts, then Episodes → History Options.")
            }
            Section("Video and podcast statistics") {
                Text("You can turn on statistics sync separately for videos and podcasts using iCloud or Book Sync. This combines existing and new activity across devices using the same Apple Account or Book Sync library. Anyone with access to that library can see the totals you share there.")
                Text("These summaries include dates, random installation identifiers, daily and all-time playback and study time, interaction counts, goals and streaks. They exclude episode titles, detailed timelines, footage, audio, subtitle and transcript text and looked-up words. Turning off a sync option stops further transfers from this device. It leaves previously synced records in place.")
            }
            Section("Optional staff diagnostics") {
                Text("Only employees and QA testers using an administrator library can opt in to sending new video and podcast interactions to Book Sync for product testing. The server checks administrator access. Switching libraries clears this choice. The service records the library account, opaque session and episode identifiers, timestamps, actions such as taps and seeks, controls used, playback positions, speed, time spent and subtitle timing. It excludes titles, recordings, images, words and subtitle or transcript text. Devices do not download this archive.")
                Text("Turning off staff uploads stops future transfers. Clearing local history leaves previously sent batches on the server. Book Sync removes them during daily cleanup after 365 days. Backups can retain older copies until they rotate out. Contact the operator for earlier removal.")
            }
            Section("iCloud reading statistics") {
                Text("If you turn on iCloud in Statistics, reading totals are stored in your private iCloud account and merged across your devices. Records use a hashed book identifier and include dates, time zones, per-installation identifiers, reading time and reading counts. Your book pages, titles, looked-up words and credentials stay out of these records. You can turn off syncing in Statistics.")
            }
            Section("Optional services") {
                Text("When you download dictionaries or play online word audio, the source receives the request. A word audio request includes the word and its reading.")
                Text("Saved study bookmarks and queued words stay on this device. Confirming a batch sends selected cards through AnkiConnect and can request word audio from your enabled pronunciation sources. When you add a card, Seiun sends the fields you choose to AnkiMobile or your configured AnkiConnect server. These can include a word, a definition, a sentence, an image such as a video frame, a pronunciation and a short audio clip. With AnkiConnect enabled, Seiun can send words from dictionary popups to that server to check for duplicates before you add a card. Turn off AnkiConnect in Anki settings to stop these requests.")
                Text("If you connect a private library, its books, progress, preferences, reading activity and translation history can sync to the library server at seiun.moe. History can include selected text and cropped images. Disconnect in private library settings to remove the token from this device and stop future transfers. Downloaded books remain in your library.")
                Text("If you enable a translation provider, it receives the selected text or cropped image and your prompt when you request a translation. Provider keys are kept in the device Keychain. You can remove a key in provider settings.")
            }
            Section("Book Sync accounts") {
                Text("Seiun sends your username and a value derived from your password or library token to seiun.moe to sign in. The app keeps the username and library token in the Keychain. Existing connections retrieve their username automatically. The service stores your email, username, password hash and sign-up date. The administrator can see your email, username, storage use, last sync and library token. The token gives access to your library.")
                Text("To remove an account you created, sign in and choose Delete my account. Your online library is deleted with it. Backups may retain data until replaced. Local files stay on your device.")
                SeiunWebsite.account.link("Delete my account on seiun.moe")
            }
            Section("Usage reporting and diagnostics") {
                Text("If you opt in to help improve Seiun, usage reporting sends a random installation identifier, app and device details and aggregate settings and counts to seiun.moe. Reports exclude titles and reading text. The server keeps 90 days of activity and expires the installation record after 90 days of inactivity. Turn reporting off in Advanced to withdraw consent and clear the local identifier.")
                Text("Diagnostics stay on your device unless you share them. Seiun does not use advertising or cross-app tracking.")
            }
            Section {
                SeiunWebsite.privacy.link("Full privacy policy")
            }
            Section("Privacy contact") {
                Text("Bug reports include your description, the selected area, app version, build, device type and system version. You can add a screenshot or video. Review the picture and any recorded sound before sharing.")
                Text("Attach logs is checked by default. You can preview recent app events and their timing or uncheck the box before sending, sharing or copying. Logs exclude filenames, reading content, account details and passwords. Opening a report sends nothing.")
                Text("If you confirm Send to Book Sync, your connected account sends the report to seiun.moe. Only the administrator can read it. Reports expire after 30 days. Save the report ID for follow-up. Email works without an account.")
                Text("Dragos Ristache (United States) operates Seiun and Book Sync. Email ristachedragos@gmail.com to request a copy, correction or deletion of your data, or to ask a privacy question. Leave passwords, tokens and API keys out of the message.")
                    .textSelection(.enabled)
            }
        }
        .seiunSettingsScreen()
        .navigationTitle("Privacy")
    }
}
