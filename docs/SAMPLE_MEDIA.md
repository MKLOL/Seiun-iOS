# Seiun sample media

Put the finished, cleared examples in `Features/Setup/Samples/` before building. Xcode copies the
resources into the app. Only include content you have permission to distribute. Check the built app for all four resources before release.

| File | What it enables |
| --- | --- |
| `Seiun Sample.mp3` | **Try sample audio** in an empty Japanese Podcasts library. A supported device asks whether to transcribe it. |
| `Seiun Sample.mp4` | The movie for **Try sample video** in an empty Video library. |
| `Seiun Sample.ja.srt` | Japanese text for the video. |
| `Seiun Sample.translated.srt` | UTF-8 translation with the same 1-based cue numbers and millisecond timings. |

The video button requires all three nonempty files. A tap uses the normal import and playback
path. The audio and video are independent. The app never copies either at launch.

Use an empty simulator with `TEST_RUNNER_HOSHI_TEST_BUNDLED_MEDIA=1` for the two UI cases
`BookshelfNavigationUITests/testPodcastsTabOffersTheReadersOwnRecordingsWithoutALibraryAccount`
and `VideoPlayerUITests/testVideoTabOffersToAddAVideo`. Review sample import, Japanese taps and
translation on a device before uploading. No personal test media belongs in the repository.

## Manga

The current example uses the bundled Bookmark Cat archive and glossary. See
[the bubble settings](SAMPLE_MANGA.md). Replacing the manga requires updating the dataset,
preview, verified page fingerprints, glossary, per-bubble entries and tutorial copy together.
A plain CBZ imported through Files cannot opt into special behavior.
