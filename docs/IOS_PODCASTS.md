# iOS podcasts and clickable transcripts

## Your own recordings (Japanese Podcasts)

In **Podcasts → +**, select an audio file and a timed SRT, WebVTT (.vtt) or Book Sync transcript (.json) together. For multiple episodes, match the filenames, such as `Morning.m4a` and `Morning.srt`. Seiun also pairs Book Sync’s `<id>-original.mp3` and `<id>-transcript.json`. Use the original recording because the generated lesson has different timing.

To add text later, tap **Import transcript** under the recording. If it already has text, choose **More → Replace transcript**. Seiun checks the new file before asking you to confirm. Invalid files leave the existing transcript and audio alone. Imported text works offline without speech recognition or a library account.

The Podcasts tab is shown to every reader and opens on **Japanese Podcasts**: recordings the reader adds from Files. Nothing in this part leaves the device until the reader backs a recording up (see *Backing recordings up* below). A library account that offers lessons adds a **My audio / Lessons** switch to the same tab; everything below this section describes those lessons.

| Piece | File | What it does |
| --- | --- | --- |
| Library | `Features/Podcasts/Local/LocalPodcastLibrary.swift` | Copies each chosen file to `Application Support/LocalPodcasts/<id>/audio.<ext>`, with `transcript.json` beside it, and keeps `library.json` and `positions.json` at the root. These are the reader's only copies, so they stay in device backups. |
| Transcriber | `Features/Podcasts/Local/JapaneseSpeechTranscriber.swift` | On iOS 26 or later, Core Audio decodes batches of up to 8,192 frames in the model’s preferred format. Apple’s `SpeechAnalyzer` consumes the buffers on demand with Japanese `SpeechTranscriber` or `DictationTranscriber`. Explicitly finishing the stream preserves the last lines of exact-duration AAC clips. |
| Lines | `Features/Podcasts/Local/SpeechLineSegmenter.swift` | The recogniser timestamps each character. Seiun checks for quiet spans in the decoded audio to keep new lines from starting in silence. It splits at punctuation, confirmed breaths and long gaps. It also corrects the spelling of 星雲 in app references and 浸かれる in its language immersion description. Imported subtitles keep their original spelling and timing. |
| Queue | `Features/Podcasts/Local/LocalPodcastTranscriptions.swift` | Recordings and videos share one queue with progress, cancellation and retry. The screen stays awake during analysis. When you import a recording or open one without a transcript, choose **Transcribe** or **Not now**. The welcome MP3 uses the same prompt. After recognition, only this recording gets the narrator’s readings for 日本語 and 私 if those words appear in the result. Resuming a recording and playing it immediately after import skip a repeat prompt. Transcription requires an explicit choice even when the speech model is already installed. |
| Screen | `Features/Podcasts/Local/LocalPodcastsView.swift` | The list, the file picker, rename and delete. **Read along** opens the same transcript screen the lessons use. |
| Video | `Features/Video/Playback/VideoSpeechJob.swift` | When a video has no Japanese subtitles, choose **Generate** in the player. An imported folder offers to generate subtitles for the videos missing them. Seiun extracts the audio on the device, runs the same Japanese recogniser, and saves a timed SRT. A subtitle file you add manually takes priority. |
| Backup | `Features/Podcasts/Local/LocalPodcastBackups.swift`, `RecordingBackup.swift` | Uploads, downloads and removes backups one recording at a time, through whichever `RecordingBackupStore` applies. |
| Library account store | `Features/Podcasts/Local/BookSyncRecordingBackup.swift` | The book sync key/value API. |
| iCloud store | `Features/Podcasts/Local/ICloudRecordingBackup.swift` | The reader's private CloudKit database. |

Playback and the transcript screen are shared with the lessons through `PodcastMediaLibrary` (`Features/Podcasts/PodcastMediaLibrary.swift`), which both the server store and the local library adopt. The local library has its own `PodcastPlayback.local`; the two players hand the audio session to each other.

Known limits:

- Transcription runs only while the app is running. If iOS closes the app in the background, the recording shows **Transcribe** again and starts over.
- Speech recognition generates Japanese text. Imported Book Sync JSON can also supply English translations and readings.
- Recordings and transcripts stay separate from `.seiun` backups and full library sync. Back up each recording on request.
- Listening positions are not backed up.
- The iOS simulator has no usable Japanese speech model, so the hosted tests use a scripted transcriber. To run the real model, set `TEST_RUNNER_HOSHI_SPEECH_FIXTURE` to a Japanese recording and run `PodcastTranscriptPlaybackTests/testAppleTranscriberProducesTimedJapaneseLines` on a device. With the welcome samples in the build, `TEST_RUNNER_HOSHI_DEVICE_ACCEPTANCE=1` runs `DeviceAcceptanceTests` and `DeviceAcceptanceUITests` on a device signed in to iCloud: transcription, playback in the background, the lock screen, and a backup that is restored and removed again. iOS asks for the passcode on the device before the first UI test.

### Checking imports in Files

Use a fresh disposable iPad simulator in English. Run `python3 tools/seed_podcast_fixture.py <simulator-UDID>` once to create a silent WAV and test transcripts in **On My iPad → Seiun Tests**. Set `TEST_RUNNER_SEIUN_PODCAST_FILES=1` when running `HoshiReaderUITests/PodcastFilesUITests` on that simulator. The tests use a separate library, attach a VTT, import an audio/SRT pair, reject an invalid file and check both canceling and confirming an English JSON replacement.

### Backing recordings up

A recording's **More** menu offers **Back up to your library** when a library token is connected and **Back up to iCloud** otherwise. Recordings that are in the backup and not on the device are listed in a section below the local ones, with **Download** and **Remove backup**. Opening the tab only lists the backup; nothing is uploaded until the reader asks for a particular recording.

A restored recording keeps its id, so the same recording is recognised on every device. When the title or transcript on the device is not the one in the backup, the row says **Differs from the backup** and the menu offers both directions — **Update backup from this device** and **Use the backup’s title and transcript** — because nothing records which copy is newer. Audio never changes after import, so it is sent once and matched by size afterwards. Deleting a recording from the device leaves its backup.

**Library account** (`BookSyncRecordingBackup`): three keys under `recordings/<id>/` on the same `/v1/kv` server the books use — `audio.<ext>`, `transcript.json` when there is one, and `meta.json` (`version`, `id`, `title`, `added_at`, `duration_seconds`, `file_extension`). `meta.json` is written last and deleted first, and a recording is listed only when both it and its audio are present, so an interrupted upload or removal is never offered to another device. Decoded `meta.json` entries are cached by ETag so reopening the tab avoids repeated GETs. Audio over 64 MiB goes up in parts and comes down through the background download session, like book archives. The other sync lanes filter by their own prefixes and ignore these keys. Android does not read them yet.

When a recording backup is updated from a device without a transcript, the app removes the remote transcript only if its version still matches the copy the reader reviewed. A newer transcript triggers a refresh prompt. If the server does not advertise conditional deletion, the app leaves the transcript in place.

**iCloud** (`ICloudRecordingBackup`): one `PodcastRecording` record per recording in the `PodcastRecordings` zone of the private database of the existing container, with `title`, `addedAt`, `durationSeconds`, `fileExtension`, `audioBytes`, `transcriptHash` and the `audio` and `transcript` assets. It counts against the reader's iCloud storage and is subject to CloudKit's 250 MB asset limit. Updating a title or transcript fetches only metadata keys so the audio asset is never re-downloaded, and transfers report progress and support cancellation via CloudKit operations. A reader who is not signed in to iCloud sees no backup section and is told to sign in only when they ask for a backup. **Before a TestFlight or App Store build can save these records, the `PodcastRecording` record type has to exist in the container's production schema** (save one record from a development build, then deploy the schema in the CloudKit console).

The two-device round trip, the listing rules, account switching and error wording are covered in `PodcastTranscriptPlaybackTests` against an in-memory account, and `HttpSyncTransferTests/testRecordingBackupTransfersThroughTheRealSyncServer` runs the production client against `tools/sync-test-server`. The iCloud store has no automated test: it needs a signed build on a device with an iCloud account.

## Lessons from a library account

The Podcasts tab uses the existing HTTP book-sync token and appears after `/v1/podcasts/access` validates it. A previously validated unchanged account can use saved lessons offline. Authentication rejection hides lessons and stops playback/downloads; files are retained until another account validates. Tokens remain in Keychain. Account markers, metadata, audio and positions live outside Books and are excluded from OS backup.

The app follows Android through `0d6524f4`: server-provided shows, original-duration filters including unknown and hour-long episodes, preparation/retry and administrator errors, worker health, and progress that expires after 90 seconds including elapsed time on the device. Cached catalogues contain no live telemetry. Download metadata is kept separately so archived shows retain saved lessons.

Downloads use a background URLSession; playback uses AVPlayer with seek, speed and lock-screen controls. API redirects are refused. Apple background URLSession always follows redirects and does not call the redirect delegate; completed audio is rejected if its final absolute URL differs from the requested endpoint. This platform limit preserves downloads while the app is suspended or relaunched. JSON is bounded at 2 MiB; accepted MP3 files at 512 MiB, with oversized transfers cancelled when progress is delivered. Successful downloads publish atomically. Transport failures and HTTP 429/503 receive at most two deferred retries.

Validated account state is restored before background callbacks, without depending on a visible SwiftUI scene. Leaving Podcasts cancels polling and prevents late responses from restoring live telemetry. Transfer identities and account generations isolate cancellation from a restarted download. Podcasts and Sasayaki hand audio ownership to each other, and dictionary audio cannot deactivate their active audio session.

A local macOS Foundation probe using a temporary app bundle and synthetic credentials confirmed that a background redirect from `127.0.0.1` to `localhost` did not forward the Authorization header; the redirect delegate was not called. This is a transport probe, not an iOS physical-device check.

Platform reference: [Apple background transfer limitations](https://developer.apple.com/documentation/foundation/downloading-files-in-the-background).

Validation covers podcast accounts and downloads, transcript validation and publication, playback and dictionary context, and the production transcript WKWebView. Rendering tests check kanji-only ruby attachment, plain okurigana, Unicode preservation, wrapping, EPUB font settings, Hide Furigana, timestamp isolation, following, and delayed font completion after scrolling. UI scenarios exercise the actual transcript and Appearance controls. See [Android parity](ANDROID_PARITY.md) for the release gate and verified results. Production podcast generation, physical-device background relaunch and lock-screen behavior remain unverified.

## Original audio and timed transcripts

When a ready episode advertises a transcript, **Get transcript** downloads `/v1/podcasts/<id>/transcript`, validates its episode ID and ordered finite timings, then downloads `/v1/podcasts/<id>/original`. A pending JSON checkpoint survives the background transfer; the final JSON becomes available only after the recording is saved. A corrupt final transcript enables another download. Either saved audio kind keeps an archived episode and its show discoverable offline.

**Transcript** opens quietly at the original recording's saved position. Its position is separate from the lesson. Tapping a timestamp starts the original from that line. The current Japanese line is highlighted at 200ms cadence and follows playback until the reader drags away; **Follow playback** returns to it. English starts hidden and is available only when the server provides it.

Tapping Japanese text pauses playback before looking up the word. The EPUB reader's WebKit selection engine and existing recursive dictionary cards are reused; dictionary dismissal does not automatically restart the recording. Lookups cancelled by another tap or leaving the screen cannot reopen stale cards. Playback controls, speed, audio handoff and lock-screen commands remain shared with lessons.

The transcript is one WKWebView using the same `ReaderTextStyle`, `ReaderFontHandler`, native HTML ruby layout and `selection.js` as EPUB chapters. It uses the exact EPUB font size and default line spacing; advanced line and character spacing apply only when enabled in reader settings. Appearance opens the shared font, size, import and Hide Furigana controls without book pagination options.

The server supplies plain Japanese text. Apple's offline Japanese tokenizer supplies predicted whole-token readings; the existing dictionary furigana segmenter is shared by both dictionary popups and transcripts. Strict transcript alignment annotates only kanji groups (`例[たと]えば`, `取[と]り戻[もど]す`), preserving the original text and omitting readings whose kana alignment is ambiguous. WebKit owns annotation spacing, alignment and wrapping; the transcript does not draw or position readings itself. Generation runs off the main actor and is cancelled when the document closes or changes. Native selection messages carry their original paragraph ID, and cancelled lookups cannot highlight another line. Font-load reflow preserves the reading position unless the reader has since scrolled or followed playback.

Platform references: [WebKit native ruby layout](https://webkit.org/blog/15063/webkit-features-in-safari-17-4/), [Japanese word tokenization](https://developer.apple.com/documentation/corefoundation/cfstringtokenizer), [Latin transcription attributes](https://developer.apple.com/documentation/corefoundation/kcfstringtokenizerattributelatintranscription), [kana transliteration](https://developer.apple.com/documentation/foundation/stringtransform).

Apple API references: [AVPlayer periodic time observation](https://developer.apple.com/documentation/avfoundation/avplayer/addperiodictimeobserver(forinterval:queue:using:)), [passing structured arguments to WebKit](https://developer.apple.com/documentation/webkit/wkwebview/callasyncjavascript%3Aarguments%3Ainframe%3Aincontentworld%3Acompletionhandler%3A).
