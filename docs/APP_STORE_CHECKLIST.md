# Seiun – Japanese Immersion

## Privacy release gate

- [ ] Deploy the matching Book Sync server, public notice and daily expiry timer before distributing the build with 90-day reporting disclosures. Verify that the published policy and App Privacy answers match the candidate.
- [ ] Confirm the actual hosting, mail, edge and backup providers, retention and transfer terms. Complete the Book Sync privacy runbook. Before offering the service in the EEA, resolve the Article 27 representative assessment and publish the contact if applicable.
- [ ] Test an access request and deletion using a disposable account and document the restore check. Do not use the App Review login for this.

## App Store release checklist

Version 1.2.0 · iOS 18 or later · iPhone and iPad · `com.ristache.seiun`

### Review on December 26, 2026

- The app works offline with a built-in tutorial and glossary. **Settings → About → Credits** names the original reader’s author and the sample creators.
- **Settings → Book Sync** links to [account management](https://dragos.games/book-sync?tab=sync) with or without a token. The reader can create an account, generate a token or delete their account and online library. Disconnecting only removes access on the current device. [Apple’s account deletion guidance](https://developer.apple.com/help/app-review/guideline-reference/5-1-1-account-deletion)
- Self-registered accounts have 500 MB and no access to the personal podcast catalogue. Use this kind of account for review. An administrator or invited account can have broader access.
- The sample recording and video are intentional language practice material. The video’s description of itself as a test video is part of the spoken exercise. Keep both subtitle tracks aligned with it. The release script checks the four [media files](SAMPLE_MEDIA.md) against the archived copies and verifies the compiled Seiun Welcome comic, glossary and preview.

Verify the [support](https://dragos.games/seiun), [privacy](https://dragos.games/seiun/privacy), signup and recovery pages on the live site before submission. Account creation and deletion were exercised locally with intercepted email.

## Before submission

1. **Check the bundled [Seiun Welcome](SAMPLE_MANGA.md) on the TestFlight build.** The three-page manga is complete. Try the offline lesson below on a fresh installation. Check both characters of 単語, Copy, and the English note on page 2. Exit on page 2 and reopen the cover to resume. Delete the sample, relaunch and confirm that it stays gone until you restore it from **Books → +**.
2. **Verify the production cloud.** In the [CloudKit Console](https://icloud.developer.apple.com/), compare Production for `iCloud.com.ristache.seiun` with [Seiun.ckdb](Seiun.ckdb). Deploy missing types or fields using [Apple’s schema instructions](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema). The development tests on iPhone and iPad used a separate environment.
   - Private zone `ReadingStatistics` uses `ReadingStatisticsDay` with Bytes field `payload`.
   - Private zone `PodcastRecordings` uses `PodcastRecording` with `title`, `addedAt`, `durationSeconds`, `fileExtension`, `audioBytes`, `transcriptHash`, `audio` and `transcript`. The last two fields are assets. Seiun creates both private zones on demand.
3. **Test the final signed build.** Follow [TestFlight instructions](TESTFLIGHT.md). Use a new available build number. Check Apple’s processing messages, signing, privacy manifests and download size. On an iPhone and an iPad with the same Apple Account, verify reading totals after offline work and reconnection. Transcribe a recording on a supported iOS 26+ device, back it up without Book Sync and restore it on the other device. Test playback, lock screen audio, rotation, seeking and backgrounding on hardware. Include MKV, MP4, external files and subtitles. The pinned VLCKit 4.0.0-a22 is a prerelease and had a prior simulator assertion. Recheck stability before shipping.
4. **Prepare review access.** Create a dedicated self-registered account through [Book Sync](https://dragos.games/book-sync?tab=sync) using a mailbox you control. Check real mail delivery and account recovery. Verify that it has no personal books or lessons. Test a cleared video with both tracks between devices. Confirm that replacing a token revokes it and that a separate disposable account can be deleted. Put working demo credentials and instructions in App Store Connect. Arrange restricted reviewer access for optional provider features. Keep credentials out of this file. [App Review guidelines](https://developer.apple.com/app-store/review/guidelines/#app-completeness)
5. **Confirm distribution rights and disclosures.** Keep written permission for the supplied artwork, recording, video, manga and original fork. The maintainer previously reported the Hoshi author’s permission. Verify the [source and notices](../README.md), matching source and build instructions for the shipped revision, and GPL and VLCKit LGPL distribution obligations. Check provider data handling and retention before making privacy assurances. Verify the current encryption answer against the embedded libraries and selected markets, especially France. [Apple’s encryption guidance](https://developer.apple.com/help/app-store-connect/reference/app-information/export-compliance-documentation-for-encryption/) · [App Review guidelines](https://developer.apple.com/app-store/review/guidelines/)
6. **Finish the [listing](https://appstoreconnect.apple.com/apps/6849882125).** Check the fields below and confirm privacy, age rating, rights, pricing, territories, applicable trader details, Mac availability and review contact. Confirm both URLs on a signed-out phone. Attach screenshots and the build that passed testing, provide demo access, then [submit for review](https://developer.apple.com/help/app-store-connect/manage-submissions-to-app-review/submit-an-app/).

## Immediately after App Store approval

- [ ] **Start the next version’s external TestFlight beta as soon as Apple approves Seiun 1.2.0.**
  Set the next marketing version in [Version.xcconfig](../Version.xcconfig) and [upload the first tested build](TESTFLIGHT.md).
  Once Apple processes it, add it to the external tester group and submit it for TestFlight App Review.
  [Apple reviews the first external build of a version](https://developer.apple.com/help/app-store-connect/test-a-beta-version/invite-external-testers/).
  Later builds of that version may clear faster, so start this review before an urgent fix is needed.

## Statistics screenshots

Use a fresh simulator in dark mode with English (US) selected. Set
`xcrun simctl ui "$UDID" content_size` to `large` on the 13-inch iPad and
`extra-small` on the iPhone Pro Max and Duo so both charts clear the tab bar. Run
`HoshiReaderUITests/StatisticsSyncUITests/testStoreStatisticsOverviewAndStreak` with
`TEST_RUNNER_SEIUN_STORE_STATISTICS=1`. The simulator seeds three fictional titles, repeated
lookups and a 108-day reading streak. The capture uses the Books tab and the real Statistics list.
Export the two numbered PNG attachments after checking that the tab bar clears both charts.
On the unfolded Duo, capture the native inner panel with
`xcrun simctl io "$UDID" screenshot --display=primary-1 --mask=ignored "$OUTPUT"`
during each corresponding “Native display” test activity. XCTest rounds down the panel dimensions.
Keep the full resolution when exporting opaque RGB PNGs.

## Listing copy

| Field | English listing |
| --- | --- |
| Name | Seiun – Japanese Immersion |
| Subtitle | Manga, Books, Podcasts & Video |
| Primary category | Books |
| Keywords | Japanese,manga,podcast,video,subtitles,dictionary,reader,Mokuro,furigana,offline,EPUB,kanji |
| Support URL | https://dragos.games/seiun |
| Privacy policy URL | https://dragos.games/seiun/privacy |
| Support and privacy contact | ristachedragos@gmail.com |
| Screenshots | Eight English-language portraits per set covering manga, podcasts, video and Statistics. Use 1320 × 2868 PNGs for iPhone, 2064 × 2752 for 13-inch iPad and native cover or inner display sizes for iPhone Duo. |

Meet Narwhy, Pandica and Manatoto in Seiun Welcome, a three-page manga. Tap a speech bubble to reveal Japanese text, look up a word and try the English translation on page two. The sample glossary and translation work offline.

Bring your own manga as a folder, ZIP or CBZ, or read Japanese EPUBs. Include a Mokuro text layer or choose Fast or Accurate recognition for Japanese scans on your device. Download JMdict for English definitions and Jiten to see how common a word is. Once downloaded, both work offline.

Add your own Japanese podcast episodes or recordings from Files to listen in the background, transcribe them on device (iOS 26 or later), read along with highlighted lines, tap any word to look it up, and optionally back recordings up to your own iCloud.

Watch your own videos (MKV, MP4 and more) with Japanese subtitle files (SRT, ASS, SSA or WebVTT), copied into the app or played directly from a drive. Choose a matching translated SRT to reveal offline explanations. Tap a word in a subtitle to pause and look it up. For videos without subtitles, generate a Japanese track on supported devices with iOS 26 or later.

Your bookshelf remembers where you stopped. Track reading time, pages and characters, and turn on iCloud in Statistics to keep reading totals across your Apple devices. Optional Book Sync accounts include 500 MB for syncing your library.

## Privacy questionnaire worksheet

The [privacy manifest](../PrivacyInfo.xcprivacy) and [public policy source](../PRIVACY.md) describe the candidate. The private library associates retained records with its library account and devices. Optional analytics group reports by a persistent random installation ID. Review the published services and terms for any enabled translation providers before attesting to the answers in App Store Connect. [Apple’s data definitions](https://developer.apple.com/app-store/app-privacy-details/)

| Purpose | Declared data categories | Linked | Tracking |
| --- | --- | --- | --- |
| App functionality | Email address for Book Sync registration, user ID, device ID, customer support (optional Book Sync bug reports), other user content, audio data, photos or videos, search history, product interaction, other usage data | Yes | No |
| Optional analytics | Device ID, product interaction, other usage data, other diagnostic data | Yes | No |

## Suggested review notes

No account is required to read local files, use the sample glossary or play the included audio and video. The demo account is only for the optional Book Sync service in step 6.

1. Choose **Continue without downloading**, then **Read sample manga**. On page 1, tap the bubble starting with 単語 and then tap either character of 単語 to look up the word. Swipe right to page 2. Tap the middle left bubble to see furigana, then the bottom bubble and **EN** for the included English translation and grammar note. Close it and swipe right to the last page. **Books → + → Seiun Welcome · 3 pages** replays or restores the comic. For other books, recordings and video subtitles, download JMdict in Settings.
2. In **Books**, tap **+** to import your own manga. **From URL** accepts an HTTPS address you enter for a ZIP or CBZ, including a reader link containing one. No manga source is suggested. The bookshelf menu also imports EPUBs.
3. In **Podcasts**, play **Welcome to Seiun**. On supported iOS 26+ devices choose **Not now** for audio only, or **Transcribe** to generate a transcript on device. Alternatively, choose **+** to import audio and an SRT, VTT or Book Sync JSON transcript together from Files. Open **Read along** and tap a line or word. Lock the screen to test background playback.
4. In **Video**, open **Welcome to Seiun**, choose **Show translation** to see vocabulary and tap a Japanese subtitle word to pause and look it up. The practice video includes its own Japanese and translated subtitles.
5. **Books → Statistics** can optionally sync totals via iCloud. With Book Sync disconnected, recording backups also use the reader’s own iCloud.
6. For optional Book Sync, open **Settings → Book Sync**. Use the supplied demo account on the linked site, copy the library token from the Sync tab and paste it into Seiun. Choose **Connect**. Video transfers are manual. The account management link opens the website where the account holder can enter their password under **Delete my account** and confirm deletion. Self-registered accounts sync their own files and have no access to the maintainer’s private podcast lessons.
7. Optional translation uses a separate provider key under **Settings → About → Private access → Translation provider**. Grant sharing permission for the chosen provider and select a speech bubble to translate. The sample manga and video translations work without a provider key.
