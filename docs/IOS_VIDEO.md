# iOS video with tappable subtitles

The **Video** tab plays the reader's own video files with a Japanese subtitle file shown as text
that can be tapped. A tapped word pauses the video and opens the same dictionary card the books,
manga and podcasts use. Closing the card carries on, but only if the video was playing.

The player came from Hoshi Video, a separate app by the same maintainer, also GPL-3.0. Its
playback engine and library were brought over; its own dictionary popup was not, because the
reader already has one.

## What a reader can do

- Add a video with its subtitle file from Files. **Copy into the app** keeps a copy; **Leave on
  the drive** plays the file where it is and never deletes or moves it.
- Add a folder: every video in it is added, and a subtitle file with the same name as a video is
  attached to it.
- Open a video or subtitle file from Files, a share sheet or, on a Mac, Finder: it is added to
  Video and starts playing. The app offers itself for these files without claiming them.
- Subtitle files: SRT, ASS, SSA and WebVTT. Video: whatever VLC plays, including MKV and MP4.
- Tap a word in the current subtitle to look it up. Tap the picture to pause or resume. Double tap
  the left or right half to jump back or forward.
- Open the subtitle list to read every line and jump to one.
- Per video, remembered between launches: position, subtitle delay (positive is later), playback
  speed, subtitle size, furigana, height and background, picture crop and zoom, audio track.
- With a keyboard: space plays and pauses, the arrow keys seek, **B** replays the previous line.
- Turn an iPhone sideways and the picture takes the whole screen; the button in the corner brings
  the controls back. The rest of the app stays upright on an iPhone, as before.

## Pieces

| Piece | File | What it does |
| --- | --- | --- |
| Core | `Libraries/ViewerCore` | Subtitle files into timed lines, inline readings, tap offsets, seek and picture geometry, the saved state of a video. A local Swift package with no dependencies and its own tests (`swift test`). |
| Library | `Features/Video/Library/VideoLibraryStore.swift` | The list of videos and their saved state in `Application Support/HoshiVideo/library.json`, copies in `Media/`, subtitle files in `Subtitles/`. Copies are named by content hash, so a lost index is rebuilt from the files. |
| Importer | `Features/Video/Library/VideoMediaImporter.swift` | Copies or bookmarks a chosen file. A video left on a drive is reached through a security-scoped bookmark and watched for removal. |
| Playback | `Features/Video/Playback/VideoPlaybackController.swift` | One VLC player: open, play, pause, seek, subtitle timing, crop and zoom, audio tracks, progress saving, pausing when the app leaves the foreground, `LongFormAudioCoordinator` handoff with podcasts/audiobooks, and `ScreenAwake` integration. |
| Bar detection | `Features/Video/Playback/PictureSampler.swift`, `PictureBounds.swift` | On the first play of a video, samples a few frames to find black bars encoded into the picture and crops them. |
| Player | `Features/Video/Player/VideoPlayerView.swift` | The screen: picture, subtitles, transport, settings sheets, and the dictionary card. |
| Subtitle text | `Features/Video/Player/VideoSubtitleView.swift`, `VideoSubtitleTap.swift` | Draws a line with readings in a web view and turns a tap into the text to look up. |
| Tab | `Features/Video/Library/VideoLibraryView.swift` | The list, the file pickers, search and removal. |
| Opened files | `Features/Video/Library/VideoOpenedFile.swift`, `HoshiReader-Info.plist` | Decides whether a file handed to the app is for Video or for the bookshelf. The document types and the declarations for MKV, WebM, SRT, ASS and WebVTT are Hoshi Video's. |
| Turning | `VideoOrientation` in `Features/Video/Player/VideoPlayerChrome.swift` | The app delegate asks it which way the device may turn: upright only on an iPhone unless a player is on screen, every way on an iPad. Leaving the player sideways turns the app upright again. |

The file layout and `library.json` format are the ones Hoshi Video uses, so a library can be moved
across later without conversion.

## Not brought over yet

Hoshi Video has these and the reader's Video tab does not:

- Study statistics and the streak. Watching and lookups in Video are not counted anywhere.
- Translation of a line, pretranslated subtitle files, and image translation.
- Anki cards with a screenshot and the sentence's audio. The card's **+** adds a card the way it
  does elsewhere in the reader, without picture or audio.
- Sync. Nothing about a video leaves the device. When this is added it goes through the library
  account or iCloud, like everything else.
- The diagnostics recorder. `Diagnostics.record` calls remain in the code and do nothing until
  `Diagnostics.start` is called, which nothing does yet.
- A native Mac app. The iPad app runs on Apple-silicon Macs as it is.

## Dependencies

- **VLCKit** `4.0.0-a22` (LGPL-2.1), from VideoLAN's Swift package. VideoLAN has not published a
  stable 4.0; this is the version Hoshi Video ships, pinned exactly. It is a dynamic framework:
  47 MB of the 107 MB unsigned Release build for a device, before the App Store compresses it. It
  carries no privacy manifest of its own.
- **Subtitle readers.** `ViewerCore/Subtitles.swift` reads SRT, ASS, SSA and WebVTT itself. It
  came over with the core, with its tests. The player depends on details of what it returns:
  WebVTT `<ruby>` boundaries and inline readings such as `学校(がっこう)` are kept as offsets so a
  tap lands on the right character, and SRT files with missing blank lines are tolerated.
  [SwiftSubtitles](https://github.com/dagronf/SwiftSubtitles) (MIT) reads the same formats and is
  the library to try in its place. Its README does not say whether inline markup survives
  decoding, so replacing the readers needs a trial against the `ViewerCore` subtitle tests. That
  trial has not been done.

## Tests

No real video is needed. `VideoTestClip` (Debug only) writes a short grey H.264 clip.

- `Libraries/ViewerCore`: `swift test`, 78 cases.
- `Tests/Integration/VideoPlaybackTests.swift`: adds a generated clip and subtitle file to a
  throwaway library and plays it through VLC inside the app: duration, subtitle lines, pause, seek,
  saved delay and speed, reopening, and removal that deletes the copy and leaves the source.
- `UITests/VideoPlayerUITests.swift` with `HOSHI_UI_TESTING_VIDEO=1`: opens the player, checks in
  a screenshot that the lit picture fills exactly the place the layout gives it, taps a subtitle
  word, and checks that the video pauses, the card opens, and closing it resumes. A second case
  turns the device and checks the picture again each way, then leaves the player sideways and
  checks that an iPhone's list is upright. A third opens the Video tab in the ordinary app and
  checks the empty library. A fourth hands the app a video file the way Files does, checks that
  it plays in the Video tab, and removes it again. `HOSHI_UI_TESTING_VIDEO_SIZE=1920x1080` and
  `HOSHI_UI_TESTING_VIDEO_SECONDS` change the clip.
- `tools/test_ios_parity.py` runs these with the rest of the UI gate.

Test playback is silent: VLC is given its dummy audio output.

## Known limits

- In the simulator, VLC draws the padding rows an H.264 encoder adds when the height is not a
  multiple of 16. A 1920x1080 clip is shown as its coded 1920x1088: about 0.8% narrower than its
  place, with a 1.7 pt black edge on each side of an iPhone screen. A 256x144 clip, which has no
  padding, fills its place exactly. Whether a device's hardware decoder does the same has not
  been checked.
- A generated clip at 5 frames a second with reordered frames showed no picture for about four
  seconds: VLC dropped the frames as late. Ordinary video did not show this.
- The video pauses when the app goes to the background and comes back at the same place.
- With the controls shown on a sideways iPhone the picture is small: title, picture and transport
  are stacked, as on an iPad. The controls do not hide by themselves.
- Not run on a device or on a Mac. The Release build for a device compiles and links.
