# iOS podcasts and clickable transcripts

## Your own recordings (Japanese Podcasts)

The Podcasts tab is shown to every reader and opens on **Japanese Podcasts**: recordings the reader adds from Files. Nothing in this part talks to a server. A library account that offers lessons adds a **My audio / Lessons** switch to the same tab; everything below this section describes those lessons.

| Piece | File | What it does |
| --- | --- | --- |
| Library | `Features/Podcasts/Local/LocalPodcastLibrary.swift` | Copies each chosen file to `Application Support/LocalPodcasts/<id>/audio.<ext>`, with `transcript.json` beside it, and keeps `library.json` and `positions.json` at the root. These are the reader's only copies, so they stay in device backups. |
| Transcriber | `Features/Podcasts/Local/JapaneseSpeechTranscriber.swift` | Runs Apple's `SpeechAnalyzer` on the file with `SpeechTranscriber` for `ja-JP`, or `DictationTranscriber` where the device cannot run it. Needs iOS 26: the older `SFSpeechRecognizer` stops after one minute of audio. |
| Lines | `Features/Podcasts/Local/SpeechLineSegmenter.swift` | The recogniser stamps each character with its time. This makes one line per sentence, starts a new line after 1.2 seconds of silence, and wraps long unpunctuated runs. |
| Queue | `Features/Podcasts/Local/LocalPodcastTranscriptions.swift` | One transcription at a time, with progress, cancel and retry. Holds the screen awake while it works. After an import it starts by itself only if the speech model is already installed; otherwise the reader taps **Transcribe**, which downloads the model from Apple. |
| Screen | `Features/Podcasts/Local/LocalPodcastsView.swift` | The list, the file picker, rename and delete. **Read along** opens the same transcript screen the lessons use. |

Playback and the transcript screen are shared with the lessons through `PodcastMediaLibrary` (`Features/Podcasts/PodcastMediaLibrary.swift`), which both the server store and the local library adopt. The local library has its own `PodcastPlayback.local`; the two players hand the audio session to each other.

Known limits:

- Transcription runs only while the app is running. If iOS closes the app in the background, the recording shows **Transcribe** again and starts over.
- Transcripts are Japanese only; there is no translation line.
- Recordings and transcripts are not part of library-account backup or the `.suimanga` backup.
- The iOS simulator has no usable Japanese speech model, so the hosted tests use a scripted transcriber. To run the real model, set `TEST_RUNNER_HOSHI_SPEECH_FIXTURE` to a Japanese recording and run `PodcastTranscriptPlaybackTests/testAppleTranscriberProducesTimedJapaneseLines` on a device.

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
