# Seiun – Japanese Immersion

## App Store submission

Release candidate 1.2.0 (16) · iOS 18 or later · iPhone and iPad · `com.ristache.seiun`

## Readiness review of December 23, 2026

A reviewer went through the unsigned Release build and the app on fresh iPhone and iPad simulators. The plain faults found are fixed (see the [changelog](CHANGELOG.md)). These points need the owner.

**Likely to be rejected as it stands**

- [ ] **Accounts for everyone.** The cloud button on the Video tab and **Settings → About → Private access** ask for a library token that nobody outside can get (guidelines 2.1(a) and 3.1.1). The owner plans accounts that anyone can create, with tighter limits than the owner's. Until they work, leave both out of the store build. Accounts also need deletion of the account and its library inside the app (5.1.1(v)), a storage limit for each account, a way to report and remove uploaded files that infringe a copyright, a test account for App Review, and a new policy text on accounts. A new account must not see the owner's podcast catalogue, which an ordinary token shows today.
- [x] **Links to manga files.** Books → + → From URL downloads a ZIP or CBZ from any https site the reader names; no site is built in or suggested (December 23). Name the feature in the review notes as it is, and use a file you own for the example (guidelines 2.3.1, 5.2.2 and 5.2.3).
- [ ] **Public pages.** The support page and the policy are rewritten for Seiun and pushed to the website's `main` (December 23). Deploy the website, then check both addresses.
- [x] **Permission for the GPL code.** The owner says the author of Hoshi Reader agrees (December 23). Keep that agreement in writing, and name the fork and what is new in the review notes.

**Before submitting**

- [ ] Deploy the CloudKit schema to Production, then back up and restore once in a TestFlight build. On an iPhone 17 Pro the development build transcribed the welcome recording and took a recording to iCloud and back on December 23 (`DeviceAcceptanceTests`).
- [ ] Page two of the sample manga says to tap しおり, but only し opens the entry. Change the artwork's text, or let the whole word work.
- [ ] Replace the sample video: it says "This is a short test video."
- [ ] Decide whether the VLCKit alpha may ship. A simulator test run on December 20 ended in one of its assertions (`timer.c`, line 371).
- [ ] Confirm the export answer. VLCKit contains its own standard encryption, for which Apple asks for a French declaration if the app is offered in France.
- [ ] Add to the policy that translation providers protect data equally (guideline 5.1.1(i)), if that holds for each of them. How long the library is kept is in it since December 23.
- [ ] Put a limited translation key in the review notes.

## Three remaining tasks

- [ ] **Clear the public release.** Confirm permission to distribute the fork, its bundled libraries and the supplied Seiun artwork under the applicable licences and Apple’s terms. Arrange access to the exact corresponding source and build instructions for the binary you ship. The public reader supplies the original tutorial and its glossary. Readers import their own books. The maintainer’s personal podcast collection is outside the public offering. Check rights for the material actually distributed, including the sample and store artwork. [Project licence](../LICENSE) · [Source and attributions](../README.md) · [Apple’s intellectual property rules](https://developer.apple.com/app-store/review/guidelines/#intellectual-property)
- [ ] **Verify the release build and iCloud in Production.** Seiun uses `com.ristache.seiun` and `iCloud.com.ristache.seiun`. Apple validated the [Development schema](Seiun.ckdb). A development-signed test on iPhone 17 Pro uploaded, restored and removed synthetic reading statistics, MP3 audio and a timed transcript in isolated private zones. Check that both record types are deployed to Production for TestFlight. Seiun creates its private zones on demand.
  - Zone `ReadingStatistics` → record type `ReadingStatisticsDay` with Bytes field `payload`.
  - Zone `PodcastRecordings` → record type `PodcastRecording` with fields `title` (String), `addedAt` (Date/Time), `durationSeconds` (Double), `fileExtension` (String), `audioBytes` (Int64), `transcriptHash` (String), `audio` (Asset), and `transcript` (Asset).
  Upload to TestFlight and install the same build on an iPhone and iPad sharing an Apple Account. Enable statistics sync on both, read on both, reconnect after an offline session, and confirm the totals converge without double counting. Test Japanese Podcasts on-device transcription (iOS 26+) and iCloud recording backup/restore across both devices, plus real video playback (MKV/MP4 + SRT/ASS/WebVTT + drive link), sign-out/account switching, private token revocation, and a fresh offline tutorial. [Shipping instructions](TESTFLIGHT.md) · [CloudKit schema deployment](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema)
- [ ] **Complete the listing and submit.** Verify the [Seiun listing](https://appstoreconnect.apple.com/apps/6849882125) and republish the updated [PRIVACY.md](../PRIVACY.md) to `https://dragos.games/sui-manga/privacy`. Choose pricing and territories, complete the age-rating, rights, export and privacy questionnaires, and provide the required trader details if applicable. Update the screenshots and listing copy below to cover Manga, Japanese Podcasts, and Video. Enter a reachable reviewer contact. Resolve the private-feature review plan below, then select the tested build and submit it. [App information](https://developer.apple.com/help/app-store-connect/reference/app-information/app-information/) · [App Review](https://developer.apple.com/app-store/review/guidelines/) · [Submission](https://developer.apple.com/help/app-store-connect/manage-submissions-to-app-review/submit-an-app/)

## Listing copy

| Field | English listing |
| --- | --- |
| Name | Seiun – Japanese Immersion |
| Subtitle | Manga, Books, Podcasts & Video |
| Primary category | Books |
| Keywords | Japanese,manga,podcast,video,subtitles,dictionary,reader,Mokuro,furigana,offline,EPUB,kanji |
| Support URL | https://dragos.games/sui-manga |
| Privacy policy URL | https://dragos.games/sui-manga/privacy |
| Support and privacy contact | ristachedragos@gmail.com |
| Screenshots | English-language portraits per device covering Manga, Japanese Podcasts, and Video. Use 1320 × 2868 PNGs for iPhone and 2064 × 2752 PNGs for 13-inch iPad. |

Start with *The Bookmark Cat*, a three-page manga that teaches you to tap a speech bubble, reveal its Japanese text and look up a word. The sample includes its own offline glossary.

Bring your own manga as a folder, ZIP or CBZ, or read Japanese EPUBs. Include a Mokuro text layer or choose Fast or Accurate recognition for Japanese scans on your device. Download JMdict for English definitions and Jiten to see how common a word is. Once downloaded, both work offline.

Add your own Japanese podcast episodes or recordings from Files to listen in the background, transcribe them on device (iOS 26 or later), read along with highlighted lines, tap any word to look it up, and optionally back recordings up to your own iCloud.

Watch your own videos (MKV, MP4 and more) with Japanese subtitle files (SRT, ASS, SSA or WebVTT), copied into the app or played directly from a drive. Choose a matching translated SRT to reveal offline explanations. Tap a word in a subtitle to pause and look it up. For videos without subtitles, generate a Japanese track on supported devices with iOS 26 or later.

Your bookshelf remembers where you stopped. Track reading time, pages and characters, and turn on iCloud in Statistics to keep reading totals across your Apple devices.

## Privacy questionnaire worksheet

The [privacy manifest](../PrivacyInfo.xcprivacy) and [public policy source](../PRIVACY.md) describe the candidate. The private library associates retained records with its library account and devices. Optional analytics group reports by a persistent random installation ID. Review the published services and terms for any enabled translation providers before attesting to the answers in App Store Connect. [Apple’s data definitions](https://developer.apple.com/app-store/app-privacy-details/)

| Purpose | Declared data categories | Linked | Tracking |
| --- | --- | --- | --- |
| App functionality | User ID, device ID, other user content, audio data, photos or videos, search history, product interaction, other usage data | Yes | No |
| Optional analytics | Device ID, product interaction, other usage data, other diagnostic data | Yes | No |

## Private-feature review plan

The personal admin token and its library are exclusively the maintainer’s. The shared mobile podcast API accepts an ordinary library token, and its catalogue is shared. Giving App Review a second token on that server would still expose the personal catalogue. Resolve this before providing any review access.

If the submitted build includes Podcasts or private sync, disclose those features and give App Review an isolated, functioning demo with sample data. For a built-in demo in place of a demo account, obtain Apple’s prior approval under guideline 2.1(a). Another option is to omit owner-only features from the submitted binary and keep them in the maintainer’s personal build. Choose the applicable path before finalizing the review notes. [App Review guidelines 2.1 and 2.3.1](https://developer.apple.com/app-store/review/guidelines/#app-completeness)

## Import and sharing

- [ ] Verify the live support and privacy pages show Seiun, the optional link download, local recognition and manual Book Sync media transfers.
- [ ] In the review notes, describe **From URL** as a download of a ZIP or CBZ from an address the reader enters. Keep store screenshots and review materials limited to files you own.
- [ ] On the review library, upload a cleared sample through Video → Book Sync, download it on a second device, and check both text tracks. Confirm the review library cannot list personal content.

## Video

The Video tab ([how it works](IOS_VIDEO.md)) is included in 1.2.0 (16). Complete these checks before submission.

- [ ] **VLCKit licence.** VLCKit is LGPL-2.1 and is linked as a separate dynamic framework. About and the README name it. Confirm that the notice, the pinned version (`4.0.0-a22`) and VideoLAN's published source meet the licence for a store binary, together with the release clearance above.
- [ ] **A pre-release player.** VideoLAN has not published a stable VLCKit 4.0. Decide whether an alpha is acceptable in a store release, and play real files on a device before deciding.
- [ ] **Download size.** VLCKit is 47 MiB of a 110 MiB unsigned Release build for a device. Read the compressed download size App Store Connect reports for an uploaded build.
- [ ] **Privacy manifest.** VLCKit ships no privacy manifest. Binary inspection (`nm`/`otool` on `Release-iphoneos/VLCKit.framework/VLCKit`) shows only public Apple frameworks and Required Reason API symbols (`NSUserDefaults`, `stat`/`fstat`/`lstat`, `fstatfs`, `mach_absolute_time`), all four categories of which are declared in the app's `PrivacyInfo.xcprivacy` (including `3B52.1` for user-picked external files). Still confirm App Store Connect's ITMS reply on the first signed upload.
- [ ] **Review sample.** Bundle the [owned samples](SAMPLE_MEDIA.md) with both subtitle tracks. Complete steps 5 and 6 below.
- [ ] **Listing.** Finalize app name, subtitle, and screenshots showcasing Manga, Japanese Podcasts, and Video.
- [ ] **Mac.** An iPad app is offered to Apple-silicon Macs in the Mac App Store unless that is turned off in App Store Connect, under **Pricing and Availability → iPhone and iPad Apps on Apple Silicon Macs**. Turn it off to keep the Mac out of the store.

## Review notes

1. On first launch, choose **Download dictionaries → Continue to tutorial**, or **Continue without downloading** for the offline sample. Choose **Read sample manga**, tap the first speech bubble and try Copy. Swipe right to page two and tap **し**, the first character of **しおり**, in the revealed text to see its definition. Replay the tutorial in Settings.
2. If the submitted build includes private library features, insert the verified demo access steps here before submission. Use the isolated demo described above. If these features are omitted from the submitted build, remove this step.
3. **Settings → About → Private access → Translation provider** accepts the separate provider key. With the review key and sharing permission enabled, open the sample and select a bubble to test the provider. Supply a dedicated, limited reviewer credential for submitted provider functionality. Keep live credentials outside this document.
4. From **Books**, tap **Statistics** and enable iCloud to sync reading totals with another device on the same Apple Account. This works independently of private-library access.
5. In **Podcasts**, tap **Play** under **Welcome to Seiun**. On iOS 26 or later, choose **Not now** to listen without a transcript, then **Transcribe** to generate one on device. When it finishes, open **Read along**, tap a line to play from it and tap a word to look it up. Lock the screen to check background playback.
6. In **Video**, tap **Welcome to Seiun**. Confirm playback starts, open **Show translation** to see the vocabulary table, tap a word in the subtitle to pause and look it up, and rotate an iPhone sideways. See the [welcome media checklist](SAMPLE_MEDIA.md) for the required files and removal tests.

The app appears as **Seiun** on the Home Screen. Its name comes from 星雲, Japanese for “nebula”. The iOS app handles its own dictionary search. Online pronunciation uses sources supplied by the reader. This release ships a single app bundle.
