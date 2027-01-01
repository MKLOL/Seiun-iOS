# Seiun – Japanese Immersion

## Privacy release gate

- [ ] Deploy the matching Book Sync server, public notice and daily expiry timer before distributing the build with 90-day reporting disclosures. Verify that the published policy and App Privacy answers match the candidate.
- [ ] Confirm the actual hosting, mail, edge and backup providers, retention and transfer terms. Complete the Book Sync privacy runbook. Before offering the service in the EEA, resolve the Article 27 representative assessment and publish the contact if applicable.
- [ ] Test an access request and deletion using a disposable account and document the restore check. Do not use the App Review login for this.

## App Store release checklist

Version 1.2.0 · iOS 18 or later · iPhone and iPad · `com.ristache.seiun`

### Review on December 26, 2026

- The app works offline with a built-in tutorial and glossary. **Settings → About → Credits** names the original reader’s author and the sample creators.
- **Settings → Book Sync** links to [account management](https://seiun.moe/book-sync?tab=sync) with or without a token. The reader can create an account, generate a token or delete their account and online library. Disconnecting only removes access on the current device. [Apple’s account deletion guidance](https://developer.apple.com/help/app-review/guideline-reference/5-1-1-account-deletion)
- Self-registered accounts have 500 MB and no access to the personal podcast catalogue. Use this kind of account for review. An administrator or invited account can have broader access.
- The sample recording and video are intentional language practice material. The video’s description of itself as a test video is part of the spoken exercise. Keep both subtitle tracks aligned with it. The release script checks the four [media files](SAMPLE_MEDIA.md) against the archived copies and verifies the compiled Seiun Welcome comic, glossary and preview.

Verify the [support](https://seiun.moe/support), [privacy](https://seiun.moe/privacy), signup and recovery pages on the live site before submission. Account creation and deletion were exercised locally with intercepted email.

## Before submission

1. **Check the bundled [Seiun Welcome](SAMPLE_MANGA.md) on the TestFlight build.** The three-page manga is complete. Try the offline lesson below on a fresh installation. Check both characters of 単語, Copy, and the English note on page 2. Exit on page 2 and reopen the cover to resume. Delete the sample, relaunch and confirm that it stays gone until you restore it from **Books → +**.
2. **Verify the production cloud.** In the [CloudKit Console](https://icloud.developer.apple.com/), compare Production for `iCloud.com.ristache.seiun` with [Seiun.ckdb](Seiun.ckdb). Deploy missing types or fields using [Apple’s schema instructions](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema). The development tests on iPhone and iPad used a separate environment.
   - Private zone `ReadingStatistics` uses `ReadingStatisticsDay` with Bytes field `payload`.
   - Video and podcast totals and video resume use the same private default-zone `ReadingStatisticsDay.payload` field. Test with the same Apple Account on two devices. Verify a rewind and a later resume, including with Book Sync disconnected on both.
   - For each medium, enable iCloud and Book Sync separately and then together. Refresh twice. The totals and streak should count each installation once, including after offline playback. Turn off both to restore the local view.
   - Use a regular library to confirm that staff sharing is absent. On a QA administrator library, opt in and verify only new events arrive. Check that disabling recording or switching libraries stops sharing and that a second device never downloads the event log.
   - Private zone `PodcastRecordings` uses `PodcastRecording` with `title`, `addedAt`, `durationSeconds`, `fileExtension`, `audioBytes`, `transcriptHash`, `audio` and `transcript`. The last two fields are assets. Seiun creates both private zones on demand.
3. **Test the final signed build.** Follow [TestFlight instructions](TESTFLIGHT.md). Use a new available build number. Check Apple’s processing messages, signing, privacy manifests and download size. On an iPhone and an iPad with the same Apple Account, verify reading totals after offline work and reconnection. Transcribe a recording on a supported iOS 26+ device, back it up without Book Sync and restore it on the other device. Test playback, lock screen audio, rotation, seeking and backgrounding on hardware. Include MKV, MP4, external files and subtitles. The pinned VLCKit 4.0.0-a28 is a prerelease and had a prior simulator assertion. Recheck stability before shipping.
4. **Prepare review access.** Create a dedicated self-registered account through [Book Sync](https://seiun.moe/book-sync?tab=sync) using a mailbox you control. Check real mail delivery and account recovery. Verify that it has no personal books or lessons. Test a cleared video with both tracks between devices. Confirm that replacing a token revokes it and that a separate disposable account can be deleted. Put working demo credentials and instructions in App Store Connect. Arrange restricted reviewer access for optional provider features. Keep credentials out of this file. [App Review guidelines](https://developer.apple.com/app-store/review/guidelines/#app-completeness)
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
| Keywords | anime,subtitles,dictionary,reader,furigana,offline,EPUB,kanji,OCR,flashcards,transcript,study |
| Marketing URL | https://seiun.moe/ |
| Support URL | https://seiun.moe/support |
| TestFlight marketing URL | https://seiun.moe/ |
| TestFlight privacy policy URL | https://seiun.moe/privacy |
| Privacy policy URL | https://seiun.moe/privacy |
| Support and privacy contact | ristachedragos@gmail.com |
| Screenshots | Eight English-language portraits per set covering manga, podcasts, video and Statistics. Use 1320 × 2868 PNGs for iPhone, 2064 × 2752 for 13-inch iPad and native cover or inner display sizes for iPhone Duo. |

Seiun helps you learn Japanese by watching anime, reading manga or listening to podcasts. With built-in OCR or preprocessed text, you can tap words to see their English definitions.

Read your own manga

Import a folder of manga, a ZIP file or a CBZ file. As you read, tap words to see their definitions. Bring your own OCR results from Mokuro or use Seiun’s built-in Fast or Accurate recognition on your device.

Listen and read along

Add podcast episodes or audio recordings and listen to them in the background. On supported devices running iOS 26 or later, you can transcribe Japanese audio on your device so you can read along while you listen. And of course, you can tap words to see their definitions. When Book Sync is disconnected, you can back up your recordings to iCloud.

Watch videos with subtitles

Bring your own videos with Japanese subtitles and tap words to see their definitions. For videos without subtitles, you can generate a Japanese subtitle track to help you follow the show. This feature requires a supported device running iOS 26 or later.

Track your progress

Seiun remembers where you left off in your manga, podcasts and videos. You can see how much time you’ve spent reading, how many pages you’ve turned and which words you’ve looked up more than once. All of this, together with Anki integration, helps you study in a fun, productive way!

Privacy Policy
https://seiun.moe/privacy

Terms of Use
https://www.apple.com/legal/internet-services/itunes/dev/stdeula/

## Privacy questionnaire worksheet

The [privacy manifest](../PrivacyInfo.xcprivacy) and [public policy source](../PRIVACY.md) describe the candidate. The private library associates retained records with its library account and devices. Optional analytics group reports by a persistent random installation ID. Review the published services and terms for any enabled translation providers before attesting to the answers in App Store Connect. [Apple’s data definitions](https://developer.apple.com/app-store/app-privacy-details/)

| Purpose | Declared data categories | Linked | Tracking |
| --- | --- | --- | --- |
| App functionality | Email address for Book Sync registration, user ID, device ID, customer support (optional Book Sync bug reports), other diagnostic data (optional report logs), other user content, audio data, photos or videos, search history, product interaction, other usage data | Yes | No |
| Optional analytics | Device ID, product interaction, other usage data, other diagnostic data | Yes | No |

Before releasing with **Attach logs**, verify that Other Diagnostic Data in App Store Connect includes App Functionality as well as Analytics.

## Review access checks

- Test the demo login before submission and during review. Use an empty library or cleared examples. Use a disposable signup for the deletion check. Generating a replacement token disconnects clients using the previous one.
- Check each optional feature with the permissions Apple will receive. Arrange restricted access to the translation provider and a cleared example for library-dependent lessons. Keep personal accounts, credentials and personal libraries out of screenshots and public notes.
- Test the exact signed archive with Production iCloud and the current server. Record its source revision, build number and checksum. Check that the selected screenshots show the current interface and confirm the release option before submitting.

## Suggested review notes

Seiun helps people study Japanese with their own files. No account is required. The sample manga, glossary, recording and subtitled video work offline. The supplied login is for optional Book Sync only. On compact screens, look under More for toolbar items such as Add and Book Sync.

1. Choose Continue without downloading, then Read sample manga. Tap the first bubble with 単語, then either character of 単語 for the definition. Swipe right to page 2. Tap the bottom bubble and EN for the English translation and grammar note. To reopen the sample, choose Books > + > Seiun Welcome · 3 pages.

2. For lookups outside the sample manga, open Settings > Dictionaries > Download Recommended Dictionaries. In Books, use + > From Files for manga, or the … menu > Import EPUB. From URL accepts a user-supplied HTTPS archive or supported reader link.

3. In Podcasts, play Welcome to Seiun. If prompted, choose Not now to listen immediately or Transcribe to create a transcript. Lock the screen to test background audio. Use + to import audio together with a matching SRT, VTT or Book Sync JSON transcript. Choose Read along and tap a line or word.

4. In Video, open Welcome to Seiun. While a subtitle is visible, tap the translation button to see the included explanation. Tap a Japanese subtitle word to pause and look it up. Japanese audio transcription and subtitle generation require a supported device running iOS 26 or later and may need an initial model download.

5. The chart button in Books opens Statistics, including optional iCloud sync. A recording’s Back up action uses iCloud when Book Sync is disconnected and the connected library otherwise.

6. For Book Sync, use a clean test library. Go to Settings > Book Sync > Create an account or get a token. Sign in on the website with the supplied login. On the Sync tab choose Generate token. If a previous token is masked, Regenerate token replaces it and disconnects devices using it. Copy the newly displayed token, return to Seiun, paste it into Library token and choose Connect. Video uploads are manual.

7. To test deletion, use a separate disposable account created on the linked website. Sign out of the shared demo first. Open Settings > Book Sync > Manage or delete account. Sign in to the disposable account, verify the username, enter its password under Delete my account and confirm. Deletion removes the online library. Disconnect this device only stops sync on that device.

8. Matching study notes in a connected library appear under Grammar lessons below the saved manga or video translation. Tap a lesson title to read it. The separate Podcasts > Lessons picker appears only for libraries with a private lesson catalogue. Standard accounts can import their own recordings and transcripts from Files.

9. Optional live manga translation is in Settings > About > Private access > Translation provider. Select a model, enter a provider key and enable sharing with that provider. In a manga, tap a bubble and the sparkles button. The included EN example and video translation work without a key.

10. For optional flashcards go to Settings > Anki. Fetch decks and models from AnkiMobile or set up AnkiConnect with desktop Anki. When running on an Apple silicon Mac, choose Connect to Anki on this Mac. Select Deck and Model, check the fields and tap + on a word card.
