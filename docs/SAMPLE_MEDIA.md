# Seiun welcome media

**Welcome to Seiun** appears automatically in **Podcasts → My audio** and **Video** the first
time each local library opens, including on existing installations. Both entries start paused.
The podcast has a timed Japanese transcript and an English toggle in **Read along**. The
video has tappable Japanese subtitles and an offline translation with vocabulary tables.
Word lookup uses the dictionaries the reader installed during setup or in Settings.

Put these files in `Features/Setup/Samples/` before building. Xcode copies them into the app.
The folder is ignored by Git. Check distribution permissions and verify that the built app
contains all five files before release.

| File | Purpose |
| --- | --- |
| `Seiun Sample.mp3` | Japanese podcast introduction |
| `Seiun Sample.transcript.json` | Timed Japanese and plain English in the app’s `PodcastTranscript` format. On import, Seiun sets the episode ID and duration from the local recording. |
| `Seiun Sample.mp4` | Video introduction |
| `Seiun Sample.ja.srt` | Japanese subtitles |
| `Seiun Sample.translated.srt` | UTF-8 English translation with the same 1-based cue numbers and millisecond timings |

Use standard ruby tags in the Japanese SRT to match the narrator's pronunciation.
Podcast lines may include a `readings` array of objects with `offset` (zero-based UTF-16),
`surface` (the exact text), and `reading` (kana). For example, the opening line uses
`[{"offset":0,"surface":"日本語","reading":"にほんご"}]`. Other words keep automatic readings.

The two entries install independently. The video requires both matching tracks. If the podcast
transcript is absent, the recording still plays and iOS 26 or later offers **Transcribe**.
Importing other recordings keeps the usual on-device transcription prompt.

Use **More → Delete** for the podcast or swipe to remove the video. Each library keeps its own
installation receipt so removing either item leaves the other alone and the deleted one stays
gone after relaunches and updates. For replacement artwork, rebuild the MP4 under the same
filename and use a fresh simulator to check what new readers receive.

For both automatic installation and removal tests, use a fresh disposable simulator and set
`TEST_RUNNER_HOSHI_TEST_BUNDLED_MEDIA=1` in the `HoshiReaderUITests` scheme’s xcodebuild environment.
Run `BookshelfNavigationUITests/testPodcastsTabOffersTheReadersOwnRecordingsWithoutALibraryAccount`
and `VideoPlayerUITests/testVideoTabOffersToAddAVideo`. The tests remove the local welcome copies.
Before release, check word taps and translation in both players with a dictionary installed.

## Manga

The current example uses the bundled Bookmark Cat archive and glossary. See
[the bubble settings](SAMPLE_MANGA.md). Replacing the manga requires updating the dataset,
preview, verified page fingerprints, glossary, per-bubble entries and tutorial copy together.
A plain CBZ imported through Files cannot opt into special behavior.
