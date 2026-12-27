# Seiun welcome media

**Welcome to Seiun** appears automatically in **Podcasts → My audio** and **Video** the first
time each local library opens, including on existing installations. Both entries start paused.
The podcast comes as audio only. On iOS 26 or later, tap **Play** to choose **Transcribe**
or **Not now**. Either choice starts playback. Only **Transcribe** starts on-device recognition.
After transcription, open **Read along** to tap words in the timed Japanese text.
The video includes tappable Japanese subtitles and an offline translation with vocabulary tables.
Word lookup uses the dictionaries the reader installed during setup or in Settings.

Put these files in `Features/Setup/Samples/` before building. Xcode copies them into the app.
The folder is ignored by Git. Check distribution permissions and verify that the built app
contains all four files before release.

| File | Purpose |
| --- | --- |
| `Seiun Sample.mp3` | Japanese podcast introduction |
| `Seiun Sample.mp4` | Video introduction |
| `Seiun Sample.ja.srt` | Japanese subtitles |
| `Seiun Sample.translated.srt` | UTF-8 English translation with the same 1-based cue numbers and millisecond timings |

Use standard ruby tags in the Japanese SRT to match the narrator's pronunciation.
The two entries install independently. The video requires both matching tracks.

When a local recording has no transcript, opening it for playback offers transcription
unless an import just offered it or transcription is already running. Resuming the current
recording skips the prompt. **Transcribe** remains available in the list after **Not now**.
Installing the sample preserves existing transcripts and never starts speech recognition.

Use **More → Delete** for the podcast or swipe to remove the video. Each library keeps its own
installation receipt so removing either item leaves the other alone and the deleted one stays
gone after relaunches and updates. For replacement artwork, rebuild the MP4 under the same
filename and use a fresh simulator to check what new readers receive.

For both automatic installation and removal tests, use a fresh disposable simulator and set
`TEST_RUNNER_HOSHI_TEST_BUNDLED_MEDIA=1` in the `HoshiReaderUITests` scheme’s xcodebuild environment.
Run `BookshelfNavigationUITests/testPodcastsTabOffersTheReadersOwnRecordingsWithoutALibraryAccount`
and `VideoPlayerUITests/testVideoTabOffersToAddAVideo`. The tests remove the local welcome copies.
Before release, check on-device transcription, word taps in both players and video translation.

## Manga

The **Seiun Welcome** manga appears in Books even when the reader skips the tutorial.
On a fresh simulator, run `BookshelfNavigationUITests/testAutomaticWelcomeLibrariesAndMangaDeletion`
with `TEST_RUNNER_HOSHI_TEST_FRESH_LIBRARY=1` to check all three entries without playback.
The test opens the manga, verifies resume, deletes it and checks again after relaunch.

The current example uses the bundled Seiun Welcome archive and glossary. See
[the bubble settings](SAMPLE_MANGA.md). Replacing the manga requires updating the dataset,
preview, glossary, per-bubble entries and tutorial copy together.
A plain CBZ imported through Files cannot opt into special behavior.
