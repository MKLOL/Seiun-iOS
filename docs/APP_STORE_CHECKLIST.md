# Seiun – Japanese Immersion

## App Store submission

Release candidate 1.2.0 (13) · iOS 18 or later · iPhone and iPad · `com.ristache.seiun`

## Three remaining tasks

- [ ] **Clear the public release.** Confirm permission to distribute the fork, its bundled libraries and the supplied Seiun artwork under the applicable licences and Apple’s terms. Arrange access to the exact corresponding source and build instructions for the binary you ship. The public reader supplies the original tutorial and its glossary. Readers import their own books. The maintainer’s personal podcast collection is outside the public offering. Check rights for the material actually distributed, including the sample and store artwork. [Project licence](../LICENSE) · [Source and attributions](../README.md) · [Apple’s intellectual property rules](https://developer.apple.com/app-store/review/guidelines/#intellectual-property)
- [ ] **Sign and test one build.** Xcode provisioned `com.ristache.seiun` and `iCloud.com.ristache.seiun`. Local archive and App Store export for 1.2.0 (13) passed signature and entitlement checks. Compare the [two private record types](Seiun.ckdb) with the existing development schema and keep any unrelated definitions. Validate the merged schema in CloudKit Console, deploy the two types to Production and validate the final build with Apple. Two private zones and record types must be deployed to Production before TestFlight or App Store builds can save them:
  - Zone `ReadingStatistics` → record type `ReadingStatisticsDay` with Bytes field `payload`.
  - Zone `PodcastRecordings` → record type `PodcastRecording` with fields `title` (String), `addedAt` (Date/Time), `durationSeconds` (Double), `fileExtension` (String), `audioBytes` (Int64), `transcriptHash` (String), `audio` (Asset), and `transcript` (Asset).
  Upload to TestFlight and install the same build on an iPhone and iPad sharing an Apple Account. Enable statistics sync on both, read on both, reconnect after an offline session, and confirm the totals converge without double counting. Test Japanese Podcasts on-device transcription (iOS 26+) and iCloud recording backup/restore across both devices, plus real video playback (MKV/MP4 + SRT/ASS/WebVTT + drive link), sign-out/account switching, private token revocation, and a fresh offline tutorial. [Shipping instructions](TESTFLIGHT.md) · [CloudKit schema deployment](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema)
- [ ] **Complete the listing and submit.** Confirm the name is available in your App Store Connect account and republish the updated [PRIVACY.md](../PRIVACY.md) to `https://dragos.games/sui-manga/privacy`. Choose pricing and territories, complete the age-rating, rights, export and privacy questionnaires, and provide the required trader details if applicable. Update the screenshots and listing copy below to cover Manga, Japanese Podcasts, and Video. Enter a reachable reviewer contact. Resolve the private-feature review plan below, then select the tested build and submit it. [App information](https://developer.apple.com/help/app-store-connect/reference/app-information/app-information/) · [App Review](https://developer.apple.com/app-store/review/guidelines/) · [Submission](https://developer.apple.com/help/app-store-connect/manage-submissions-to-app-review/submit-an-app/)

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

The personal admin token and its library are exclusively the maintainer’s. The current shared mobile podcast API accepts an ordinary library token, and its catalogue is shared. Giving App Review a second token on that server would still expose the personal catalogue. Resolve this before providing any review access.

If the submitted build includes Podcasts or private sync, disclose those features and give App Review an isolated, functioning demo with sample data. For a built-in demo in place of a demo account, obtain Apple’s prior approval under guideline 2.1(a). Another option is to omit owner-only features from the submitted binary and keep them in the maintainer’s personal build. Choose the applicable path before finalizing the review notes. [App Review guidelines 2.1 and 2.3.1](https://developer.apple.com/app-store/review/guidelines/#app-completeness)

## Import and sharing

- [ ] Verify the live support and privacy pages show Seiun, the optional link download, local recognition and manual Book Sync media transfers.
- [ ] Confirm authorization for the mokuro.moe download integration and document it for review under [guidelines 5.2.2 and 5.2.3](https://developer.apple.com/app-store/review/guidelines/#intellectual-property). Keep store screenshots and review materials limited to authorized examples.
- [ ] On the review library, upload a cleared sample through Video → Book Sync, download it on a second device, and check both text tracks. Confirm the review library cannot list personal content.

## Video

The Video tab ([how it works](IOS_VIDEO.md)) is included in the signed 1.2.0 (13) export. Complete these checks before submission.

- [ ] **VLCKit licence.** VLCKit is LGPL-2.1 and is linked as a separate dynamic framework. About and the README name it. Confirm that the notice, the pinned version (`4.0.0-a22`) and VideoLAN's published source meet the licence for a store binary, together with the release clearance above.
- [ ] **A pre-release player.** VideoLAN has not published a stable VLCKit 4.0. Decide whether an alpha is acceptable in a store release, and play real files on a device before deciding.
- [ ] **Download size.** VLCKit is 47 MiB of a 110 MiB unsigned Release build for a device. Read the compressed download size App Store Connect reports for an uploaded build.
- [ ] **Privacy manifest.** VLCKit ships no privacy manifest. Binary inspection (`nm`/`otool` on `Release-iphoneos/VLCKit.framework/VLCKit`) shows only public Apple frameworks and Required Reason API symbols (`NSUserDefaults`, `stat`/`fstat`/`lstat`, `fstatfs`, `mach_absolute_time`), all four categories of which are declared in the app's `PrivacyInfo.xcprivacy` (including `3B52.1` for user-picked external files). Still confirm App Store Connect's ITMS reply on the first signed upload.
- [ ] **Review sample.** Bundle the [owned samples](SAMPLE_MEDIA.md) with both subtitle tracks. Complete steps 5 and 6 below.
- [ ] **Listing.** Finalize app name, subtitle, and screenshots showcasing Manga, Japanese Podcasts, and Video.
- [ ] **Mac.** An iPad app is offered to Apple-silicon Macs in the Mac App Store unless that is turned off in App Store Connect, under **Pricing and Availability → iPhone and iPad Apps on Apple Silicon Macs**. Turn it off to keep the Mac out of the store.

## Review notes

1. On first launch, choose **Download dictionaries → Continue to tutorial**, or **Continue without downloading** for the offline sample. Choose **Read sample manga**, tap the first speech bubble and try Copy. Swipe right to page two and tap **しおり** in the revealed text to see its definition. Replay the tutorial in Settings.
2. If the submitted build includes private library features, insert the verified demo access steps here before submission. Use the isolated demo described above. If these features are omitted from the submitted build, remove this step.
3. **Settings → About → Private access → Translation provider** accepts the separate provider key. With the review key and sharing permission enabled, open the sample and select a bubble to test the provider. Supply a dedicated, limited reviewer credential for submitted provider functionality. Keep live credentials outside this document.
4. From **Books**, tap **Statistics** and enable iCloud to sync reading totals with another device on the same Apple Account. This works independently of private-library access.
5. From **Podcasts**, tap **+** and choose the supplied Japanese sample recording, then **Transcribe** and **Read along**. Tap a line to play from it and tap a word to look it up. Lock the screen to confirm playback continues: this is the public feature that uses the background audio mode. Supply a short recording you own for this step; it is not in the repository yet.
6. From **Video**, tap **+** → **Add video & subtitles…** and select the sample video, Japanese SRT and translated SRT together. Tap **Show translation** on a translated line. Alternatively, choose **Try sample video** when the [samples](SAMPLE_MEDIA.md) are bundled. Confirm playback starts, tap a word in the subtitle to pause and open its dictionary card, close the card to resume, and rotate an iPhone sideways for full-screen playback. Use only cleared sample media.

The app appears as **Seiun** on the Home Screen. Its name comes from 星雲, Japanese for “nebula”. The iOS app handles its own dictionary search. Online pronunciation uses sources supplied by the reader. This release ships a single app bundle.
