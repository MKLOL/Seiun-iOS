import SwiftUI

/// Keep the full store identity inside the app and the short name on the Home Screen.
struct SeiunHeader: View {
    @ScaledMetric(relativeTo: .title) private var size: CGFloat = 68

    var body: some View {
        HStack(spacing: 16) {
            let edge = min(size, 80)
            Image("SeiunMark")
                .resizable()
                .frame(width: edge, height: edge)
                .clipShape(RoundedRectangle(cornerRadius: edge * 0.225, style: .continuous))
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
    @ScaledMetric(relativeTo: .body) private var padding: CGFloat = 24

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
                .frame(maxWidth: 560)
                .padding(padding)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Welcome to Seiun")
            .navigationBarTitleDisplayMode(.inline)
        }
        .interactiveDismissDisabled()
    }

    @ViewBuilder private var dictionarySetup: some View {
        SeiunHeader()
        Text("Set up your dictionaries")
            .font(.title2.bold())
            .accessibilityAddTraits(.isHeader)
        Text("Download these once to look up Japanese while you read offline.")
        Label("JMdict gives you English definitions.", systemImage: "character.book.closed")
        Label("Jiten shows how common each word is.", systemImage: "chart.bar")
        if dictionaries.hasRecommendedDictionaries {
            Label("Both dictionaries are installed.", systemImage: "checkmark.circle.fill")
            Button {
                showingTutorial = true
            } label: {
                Text("Continue to tutorial")
                    .frame(maxWidth: .infinity)
            }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("dictionary-setup-continue")
        } else {
            if dictionaries.isImporting || dictionaries.isUpdating {
                ProgressView(dictionaries.currentImport)
                    .accessibilityIdentifier("dictionary-setup-progress")
            } else {
                if let downloadFailure {
                    Text(downloadFailure).font(.footnote).foregroundStyle(.red)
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
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("dictionary-setup-download")
            }
            Button(dictionaries.isImporting || dictionaries.isUpdating ? "Continue to tutorial" : "Continue without downloading") {
                showingTutorial = true
            }
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("dictionary-setup-continue")
            Text("The sample manga has its own offline glossary. You can also download dictionaries later in Settings.")
                .font(.footnote).foregroundStyle(.secondary)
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
        Button {
            Task {
                if let book = await setup.openSample() { onOpen(book) }
            }
        } label: {
            HStack {
                if setup.isOpening { ProgressView() }
                Text(setup.isOpening ? "Opening sample…" : "Read sample manga")
            }.frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(setup.isOpening)
        .accessibilityIdentifier("read-tutorial-manga")
        Button("Go to my library") { setup.finish() }
            .frame(maxWidth: .infinity)
            .disabled(setup.isOpening)
    }
}

struct PrivacyPolicyView: View {
    var body: some View {
        List {
            Section("Your library") {
                Text("Seiun stores your imported books, dictionaries and reading history on this device. The tutorial and its glossary work offline.")
                Text("Seiun stores and transcribes imported recordings on this device. For the first transcription, iOS downloads Apple’s Japanese speech model. Optional backups go to your connected library or, if you have no library account connected, your iCloud. You can also export a line of text and its audio to Anki without making a backup.")
                Text("When you import a link, Seiun contacts the site in that link to download the archive and, for supported reader links, its catalogue information and matching text file. Optional text recognition for manga images runs on this device.")
                Text("Videos and subtitle files stay on your device or drive unless you choose Upload in Video → Book Sync. This sends the video, title, Japanese subtitles and translated SRT to your private library at dragos.games. Anyone using that library can download the three files. Removing a local video leaves the library copy intact. When connected, Seiun automatically syncs playback positions for matching videos, including local and linked files. These small records include a movie fingerprint, a device identifier, position, duration and save time. Imported SRT translations work offline without a provider key. Seiun does not send the video, subtitle files or their translations to a translation provider. Optional Japanese speech recognition runs on device.")
                Text("Video and podcast histories include titles, times, playback positions, pauses, taps and study actions. They stay on this device unless you share an export. To stop recording, export or clear either history, open the chart in Video or Podcasts, then Episodes → History Options.")
            }
            Section("iCloud reading statistics") {
                Text("If you turn on iCloud in Statistics, reading totals are stored in your private iCloud account and merged across your devices. Records use a hashed book identifier and include dates, time zones, per-installation identifiers, reading time and reading counts. Your book pages, titles, looked-up words and credentials stay out of these records. You can turn off syncing in Statistics.")
            }
            Section("Optional services") {
                Text("When you download dictionaries or play online word audio, the source receives the request. A word audio request includes the word and its reading.")
                Text("When you add a card, Seiun sends the fields you choose to AnkiMobile or your configured AnkiConnect server. These can include a word, a definition, a sentence, an image, a pronunciation and a short audio clip. With AnkiConnect enabled, Seiun can send words from dictionary popups to that server to check for duplicates before you add a card. Turn off AnkiConnect in Anki settings to stop these requests.")
                Text("If you connect a private library, its books, progress, preferences, reading activity and translation history can sync to the library server at dragos.games. History can include selected text and cropped images. Disconnect in private library settings to remove the token from this device and stop future transfers. Downloaded books remain in your library.")
                Text("If you enable a translation provider, it receives the selected text or cropped image and your prompt when you request a translation. Provider keys are kept in the device Keychain. You can remove a key in provider settings.")
            }
            Section("Book Sync accounts") {
                Text("An optional account at dragos.games stores your email, username, password hash and sign-up date. The administrator can see your email, username, storage use, last sync and library token. The token gives access to your library.")
                Text("To remove an account you created, sign in and choose Delete my account. Your online library is deleted with it. Backups may retain data until replaced. Local files stay on your device.")
                SeiunWebsite.account.link("Delete my account on dragos.games")
            }
            Section("Usage reporting and diagnostics") {
                Text("Optional usage reporting sends a random installation identifier, app and device details and aggregate settings and counts to dragos.games. Reports exclude titles and reading text. The server expires inactive installation records and old activity after 400 days. Turn reporting off in Advanced to stop sending and clear the local identifier.")
                Text("Diagnostics stay on your device unless you share them. Seiun does not use advertising or cross-app tracking.")
            }
            Section {
                SeiunWebsite.privacy.link("Full privacy policy")
            }
            Section("Privacy contact") {
                Text("Bug reports include your description, the selected area, app version, build, device type and system version. Seiun only includes a screenshot if you capture or choose one in the report. Review it before sharing.")
                Text("If you confirm Send to Book Sync, your connected account sends the report to dragos.games. Only the administrator can read it. Reports expire after 30 days. Save the report ID for follow-up. Email works without an account.")
                Text("Email ristachedragos@gmail.com for privacy questions or to request deletion of hosted data. Leave tokens and API keys out of the message.")
                    .textSelection(.enabled)
            }
        }
        .navigationTitle("Privacy")
    }
}
