# iOS video with tappable subtitles

The **Video** tab plays the reader's own video files with a Japanese subtitle file shown as text
that can be tapped. A tapped word pauses the video and opens the same dictionary card the books,
manga and podcasts use. Closing the card carries on, but only if the video was playing.

The player came from Hoshi Video, a separate app by the same maintainer, also GPL-3.0. Its
playback engine and library were brought over; its own dictionary popup was not, because the
reader already has one.

## What a reader can do

- In **Video → + → Add video & subtitles**, select the video, Japanese file and translated SRT
  together. The episode starts automatically. Choose **Play from a drive** to keep the video on
  an external disk. Both text tracks remain on the device.
- Swipe an episode in your library and tap **Mark as watched** to move the saved position
  to the end. **Mark as unwatched** resets it to the start. Neither action adds viewing time.
  Swipe left for removal. Confirming removal deletes an imported copy or removes the link to
  an external file, leaving the original on its drive.
- Name the translation `Episode.translated.srt` to let the picker recognize it in any order.
  For two unlabelled SRTs, select the translated one when prompted. The Japanese file may have
  a different name. Translations use UTF-8 with the source cue numbers and exact timestamps.
  Partial translations merge by cue. Mistimed or duplicate entries are rejected.
- On iPhone and iPad, tap the speech bubble next to a caption to open its translation and recent subtitles.
  Recent subtitles show the saved English translation below each Japanese line when available.
  Browsing the list leaves playback paused at your original position until you choose to replay.
  A missing translation offers **Translate on device**. **Prepare translations** fills
  missing lines in batches using Apple Translate. A language download may be needed.
  A user action starts translation. Browsing never makes a request.
- **Skip Intro** slides up in the lower right when an early pair of music markers
  (such as ♪～ and ～♪) encloses 70–110 seconds without dialogue. Tap to jump to
  the closing marker's end, or let it disappear on its own. Paused videos stay paused.
  It follows the active subtitle track and its timing adjustment. It never skips automatically.
  Subtitles without these markers, including many dialogue-only tracks, won't show a button.
  A long music-only scene near the start of an episode can look like an opening.
- Use **Subtitle Settings → Import translated SRT** to bring in existing study notes.
  Imports take priority over saved translations. **Prepare translations** also exports a
  Japanese SRT template. **Translation history** searches Japanese and English and offers JSON export.
- **Translate video frame** pauses the video and reads Japanese text locally.
  Drag to select a smaller region. **Translate text** opens the system translator.
- A video without Japanese subtitles offers optional on-device recognition on iOS 26 or later.
  Declining leaves playback available. Choose **Generate Japanese subtitles** in Subtitle Settings
  to try later. First use can require a language model download. Native audio extraction falls
  back to VLC for containers such as MKV and WebM. Recognition makes a timed Japanese track.
  New video captions break at pauses, punctuation and Japanese word boundaries when
  timing allows. Seiun checks some gaps for missed speech before saving the track.
  It leaves existing subtitles, the video's saved delay and podcast transcripts alone.
  Use **Prepare translations** for English or import a translated SRT separately.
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
- Space plays and pauses. Left and Right follow the double-tap seek interval in **Subtitle Settings**.
  Up and Down move to the previous or next subtitle without changing the playback state.
  **B** replays the previous line. **X** opens the translation panel even with a dictionary
  card open. Inside the panel, Up and Down browse its last 36 lines without seeking.
  **X**, Space or Escape dismisses the panel and restores the earlier playback state.
  **Play from here** or Return plays the selected subtitle, including its timing adjustment.
- The panel shows the recent list on the left or in a menu on narrow screens. The opening
  snapshot preserves simultaneous speakers. Browsing never changes playback position.
  **Subtitle Settings → Popup Cards** opens the shared size and text controls, even without
  a translation provider key.
- Long captions use the whole player width beside the speech bubble, including side margins
  around portrait footage. The background rests four points above the player bottom by default.
  An existing manual adjustment wins. The picture is sized independently of text.
- Turn an iPhone sideways and the picture takes the whole screen; the button in the corner brings
  the controls back. The rest of the app stays upright on an iPhone, as before.

## Saved study on iPhone and iPad

1. Open the translation panel beside a subtitle. Tap a word in the Japanese line or the
   first column of its vocabulary table. Check the reading, meaning and sentence, then tap
   **Queue for Anki**. The bookmark saves a whole lesson separately. Neither sends a card.
2. Open **Saved study** using the books icon in Translation or the video library, or
   **Saved study & Anki** in the player menu. The list stays on this device. Under **Anki**,
   check individual words or select all matches. Only visible checked matches are sent.
3. Keep the original video and dictionary available. Pause or close the player. Open
   desktop Anki with AnkiConnect, then choose the connection, deck and note type under
   **Settings → Anki**. Map word pronunciation (`{audio}`), sentence audio
   (`{sasayaki-audio}`) and a video frame (`{video-screenshot}` or compatible cover field).
   The single-card dictionary flow still supports AnkiMobile.
4. Choose **Add selected to Anki** and check the destination before confirming.
   Enabled pronunciation providers may receive a word and reading. Failed cards stay
   queued. If the reply was lost, check the deck before choosing to retry that word.
   Stopping the batch lets a request already in flight finish.

## Live Translation on Mac

Click **Live Translation** at the top of the player or choose **Player options → Live
Translation Window**. Move the window to another display and put the movie in full screen.
Keep the movie visible. If you open the window after entering full screen,
macOS can hide the movie in a background tab. Seiun pauses hidden movies.
You can still browse lessons. Show the movie window again to enable playback
controls, then press Play when ready.

- The window follows the movie and keeps the last study line available between subtitles.
  It uses the same translation panel, including Japanese readings, saved notes, vocabulary,
  matching grammar lessons, and on-device translation for missing lines.
- Choose a line in **Recent subtitles** or use Up and Down to study it while the movie
  continues. **Back to live** follows the movie again without seeking. **Play from here**
  or Return replays the selected line with the current subtitle delay. Your selection
  survives restoring the same movie and subtitle track. Switching movies or tracks
  clears it. When the movie window is hidden, Up, Down and Escape still work while
  playback shortcuts stay disabled.
- Space, Left, Right and **B** control the movie from either window. The bubble beside
  the subtitles hides while the window is open. Otherwise the bubble opens the usual
  paused popup, as does **X** in the player.
- Open **Aa** beside **Done** to change the window's reading size from 100% to 300%
  or match the translation popup. **Translations in recent subtitles** puts saved
  translations under the Japanese lines. **Previous translations below lesson**
  shows up to six earlier translations, newest first, in a separately scrolling pane.
  Drag the horizontal divider up or down to resize the two panes. The window
  remembers the split between lessons and across launches. Double-click the
  divider to reset it. Select an earlier translation to open its lesson.
  Both options start off and can be used independently. Previews use saved
  translations. Opening a lesson can refresh its linked grammar notes.
- **Subtitle Settings → Text size** goes up to 96 pt for movie subtitles on Mac.

### Saved study on Mac

- Click the bookmark beside a lesson’s timestamp to keep that subtitle, translation
  and study notes. Click the filled bookmark and confirm to remove it. In **Recent subtitles**,
  select a past line first. Neither action pauses or seeks the movie.
- In Live Translation or a saved lesson, hover over a Japanese word in the subtitle
  or the vocabulary table’s first column. Blue shows the target. Click to open a small
  card with the reading, meaning, original sentence and time. The card keeps the
  selected subtitle even if the movie moves on. An unmatched table entry shows its
  lesson meaning without offering to queue a different word.
  **Cancel** leaves the queue unchanged. **Queue for Anki**
  saves it locally and highlights the word in yellow. To remove it, click the ×
  beside the word under **Saved study → Anki** and confirm.
- Open **Saved study** (books icon) from Live Translation or the Video library.
  Open **Lessons** to read saved subtitles and their grammar links after the movie.
  Search by movie title, Japanese text, translation, word or reading. If the same
  movie and subtitle track are open, choose **Play from** in the saved lesson
  to replay that line using the current subtitle delay. You can pause there too.
  Bookmarks and queued words are independent and stay local to this Mac.
- With the private library installed, choose **Saved study → Migaku** to search the
  full course, even without a movie open. Under **Grammar lessons**, choose a
  matching lesson and then **Open full Migaku lesson** for its Academy page.
  Offline links use the Japanese subtitle fingerprint or manga sync ID and the
  exact study translation. Edited lines can lose their links. Book Sync is optional.
- In **Saved study → Anki**, each word shows its dictionary meaning for the saved
  reading and the original subtitle. Check individual words or choose **Select all**.
  During a search, **Select matches** and **Deselect matches** act only on
  matching words. Checks outside the search stay checked but are excluded from
  the export until you clear the search or they match again.
  Each newly opened list starts with nothing checked. Pause or close the movie
  and open desktop Anki with the intended profile. Choose **Add selected to Anki**,
  check the card count, deck and note type, then confirm. Unchecked words stay
  queued. Set up AnkiConnect, the deck and the note type under
  **Settings → Anki**. Custom mappings need both `{sasayaki-audio}` and
  `{video-screenshot}` (or the video-compatible cover field).
- Keep the original video and dictionaries available. Each card uses the saved
  audio track and subtitle delay, the existing half-second audio margins, and
  the frame halfway through the subtitle. Extraction never moves the movie.
  Playback stops the batch. A request already sent can still finish.
- Confirmed cards leave the queue. Failed items remain for review. If a reply was
  lost, check your Anki deck before explicitly queueing that word again.

### Playback and seeking

Mac, iPhone and iPad use the same VLC framework and default video output.
The player keeps late frames because dropping the single paused preview can
leave the old picture in place. If rendering falls behind on a slow device,
this can delay the display. When updating VLC, test the default again.
A paused seek with audio can fill the VideoToolbox picture queue and leave the
picture stuck when playback continues. After a paused preview, pressing Play
starts a fresh playing queue at the last selected timestamp. VLC may have to
decode from the preceding keyframe again. On Mac, the Pause button inside a
saved lesson also holds the current position for the next explicit Play on a
seekable movie with audio and video. This keeps a long pause in Saved study
from leaving both outputs stuck on return. A new seek takes precedence.
Ordinary movie pauses, jumps while playing and opening a movie from saved
progress do not need this extra seek.

An unexpected stop in the middle of a local movie keeps your position. Press
Play to continue or seek to a different frame. A stalled decoder with no
output stops and waits for your input. Closing an old study popup cannot
restart it. After normal completion, Play still starts at the beginning.

To check playback, pause an H.264 MKV, jump forward
four times, play briefly, then pause and jump back repeatedly. On each play, check
for motion with audio, including with the Mac study window in focus. Repeat at
0.75× and 1.5×. Check the paused picture against the selected line before
pressing Play. The [upstream rate fix](https://github.com/videolan/vlc/commit/77a5cc11b4328329d2b9fd96172387cdd4d97b35)
corrects seek timing on files with widely spaced keyframes.

### Building the Mac version

On a fresh checkout, follow the README setup, including `bash tools/prepare-hoshi-core.sh`.
Run `bash tools/build-seiun-mac.sh` on a registered Apple silicon Mac with development
signing set up. The script builds the iPad target for this Mac and packages a
local app. It passes `SEIUN_MAC_BUILD` only to this invocation. Keep that condition out of
the normal iPhone and iPad configurations, simulator runs and App Store archives.

To include a trusted, locally prepared course in the private Mac copy, set
`SEIUN_MAC_GRAMMAR` to its absolute directory before running the script.
Keep the archive outside the checkout. Only the staged wrapper is re-signed.
The archive contains the offline reader under `Course/` (including `Start Here.html`
and an `academy.json` map of lesson numbers to relative paths), the original
`lessons.json` library, and binary property lists under `video/` and `manga/`.
Name each property list by the normalized subtitle fingerprint or the SHA-256
of the UTF-8 manga sync ID. Each stores an array of revisions, newest first.
A revision has the original notes JSON as `data` bytes and, for video, the
original `japanese` and `translated` file hashes. Include `manifest.json` mapping
every other relative file path to its SHA-256 hex digest so the build can reject
an incomplete copy. Never distribute the private copy.

## Episode statistics

Open the chart icon in **Video** or **Podcasts**, or open statistics in the video player or
podcast transcript. Both use the same dashboard components as reading statistics.

- **Overview** shows today's playback, activity by hour, taps, translations, streak, daily goal,
  all-time totals, a 16-week heatmap and weekday bars. The timeline uses recorded playing seconds.
  A session left paused through the afternoon earns no playback during that gap.
- **Trends** compares 7, 14, 30 or 90 days, including the three-day average. Media goals use the
  device's local midnight, independent of the reading reset hour. Each medium has its own goal.
- **Episodes** lets you search by title or show and inspect each session. A podcast lesson and
  the original recording have separate playheads and history. Listening continues to count while
  audio plays in the background. Paused time counts only with the playback controls visible.

- **Total time** adds actual playing time and the full time spent paused in the foreground across
  sessions. A 24-minute episode watched at 1× with 16 minutes of pauses takes 40 minutes.
  Playing at 2× for one minute earns one minute. Seeking never credits the intervening footage.
  Background video, time spent paused in statistics and decoder waits are excluded.
- **Time to first finish** stops at the first recorded playback end, even after a later rewatch.
  Skipping ahead can shorten this time. It does not certify that every scene was watched.
- **Focused study** includes playback plus up to 15 seconds after pausing or interacting during
  a pause. A translation finishing on its own does not restart that timer.
- **Word taps** include missed and cancelled lookups. Successful lookups count only matches.
  Translation views count lines opened, including repeat views. Requests and newly saved lines
  are separate, so preparing a batch never credits the whole episode as read. AnkiMobile
  handoffs include drafts sent for confirmation.

Earlier video goals, streaks, episode history and daily totals are preserved. Old daily totals
cannot be split into episodes, and old sessions without hourly records cannot supply a timeline.
Each dashboard retains 366 days for charts. Older days still count toward all-time totals
and streak records. Use **Set exact goal** to choose any value from 1 to 600 minutes.

### Sharing statistics across devices

Open **Video → Statistics → Overview** or **Podcasts → Statistics → Overview**.
Enable iCloud, Book Sync or both for that medium on each device. Book Sync appears
when a library is connected. Use the same Apple Account or the same library on both
devices. Sync the device with previous activity first, then use **Sync now** on the other.
Devices share totals, counts and goals. Their playback on the same day can earn a single
streak day. Timelines and individual episodes show this device’s journal only.

The two services use one installation identifier per medium. Each uploads only that
installation’s contribution. The display merges cumulative counters by writer using
per-field maxima before adding writers. Book Sync stores one compressed, conditionally
written document per medium at `sync/maps/media/v1/{video,podcast}.zlib`.
Independent updates use ETags and retry after a competing write. Turning off both
services restores the local view without deleting the remote copies.

Video resume works automatically with a connected Book Sync library. **Video → cloud
button → iCloud playback positions** also works without a library. Use the same Apple
Account and the same library on each device, or disconnect both libraries. Each
matching movie uses a private record keyed by an opaque ID. Newer edits win even
when they move the playhead backwards.

### Working with the event log

**Episodes → History Options** lets you disable recording, clear history or prepare a JSON Lines export.
Each action applies only to the current medium. Podcast and video histories remain separate.
Recording starts enabled. The full journal stays on the device, outside device backups.

**Staff and QA** appears in Overview for a verified administrator library. Sharing starts
off. Opt in separately for each medium and device. Only subsequent actions and timings
are sent to the Book Sync staff archive. Session and episode identifiers are scoped to
that enrollment. No words, titles, images, transcripts or media are sent. A failed
request keeps one frozen batch for retry. The server deduplicates it by its digest,
compresses accepted batches and removes them in daily cleanup after 365 days.
The archive has no client download path. Switching libraries or disabling recording
stops future uploads. Clearing local history does not delete previously sent batches.

History Options shows the size of the episode database. Clearing it preserves watch positions and
Overview totals. Copies you share are independent.

Seiun stores new events in lossless compressed batches, with at most 64 KiB of uncompressed
JSON Lines per block. It keeps older records in place. The journal grows with use and keeps
individual events until you clear it. The exported file is uncompressed and needs extra space.
Seiun removes the temporary copy when you leave History Options, or when the journal next
opens after an interrupted export.

Read the file one line at a time. The first record names format version 1 and the `medium` (`video` or `podcast`).
Earlier exports may omit this field. Dates use Unix
milliseconds. Durations, cue times and playback positions are in seconds. Other records have
a `type` and a `data` object.

| Record | Fields and interpretation |
| --- | --- |
| `session` | Group by `movieID`, even for two episodes with equal titles. Each `id` identifies one session. `metrics.watched + metrics.paused` is the elapsed time. Sessions are exported in creation order. Sum through the first session with `metrics.completions > 0` for time to first finish. |
| `event` | Join `sessionID` to the session's `id`. Each event records `at`, `kind`, playback `position`, `rate` and cumulative session seconds `watched`, `paused`, `focused`. Optional `source`, `value`, `cueID`, `cueStart` and `cueEnd` add context. |

For both media, the session field `movieID` is the stable episode identifier. For podcasts it is
a digest of the episode, source and account. A session's optional `hours` array stores actual
playback seconds per clock hour. Each `start` is the hour boundary.

Events follow capture order. To measure a pause, take the difference in cumulative `paused`
at its start and end. Subtracting wall timestamps would include time away from the app.
Use `input` for touch or key activity and `wordTap` for subtitle taps. These can describe the
same gesture. For `wordTap`, `value` is the zero-based UTF-16 offset in the original cue or the
transcript line's base text. Earlier podcast captures used the length of the short dictionary
context instead. A rapid tap may have no lookup result if another tap superseded it.
`lookupResult` has value 1 on a match.
Use `translationView` for lines consulted and sum `translationSaved.value` for lines written,
including partial batches. The separate `translationResult` event describes the whole request.
For seeks, `position` is the origin and `value` is the destination. A podcast `pauseRequest`
can distinguish `transport`, `transcript`, `remote`, `interruption`, `routeLoss` and `otherMedia`
in its `source`. The displayed pause count includes automatic pauses.

The journal contains titles, timestamps and cue identifiers. It omits subtitle text, words,
key contents, touch coordinates, file paths, account details and media.

## Book Sync

Open the cloud button on Video. Connect a private library and choose a video under
**Upload from this device**. Upload it as a standalone video, choose an existing show or
create a new one. Enter the season and episode if known, then tap **Upload**. Everyone
with access to this account can download the video and both subtitle files. Tap the ellipsis
on an episode and choose **Upload again** to update its files or move it to a different show.
Removing a local copy leaves the shared copy intact.

Book Sync and Video group episodes by show, including older titles such as *Frieren-e13*.
Book Sync suggests the next missing episode based on the show's playback history. Tap the
down arrow to queue it, or open the folder and choose another episode. The circle fills as
bytes arrive. Tap the square to cancel. You can close Book Sync and use the app while the
download continues. The Play button appears after the video and both tracks are verified.
Playback starts when you tap Play.

### Show artwork

A show can use a cover in both Video and Book Sync. Without artwork, the shelf shows
the title. VoiceOver always announces the name. Open the show and use **Show artwork**
→ **Choose artwork…** to pick an image in Files. Seiun accepts files up to 32 MB and
64 megapixels, applies the orientation, and saves a JPEG with a maximum edge of 768 pixels.
The saved copy omits the original metadata, including location.

A local choice takes priority on this device. To share it with the connected library,
choose **Upload artwork…** and confirm **Upload to Book Sync**. This replaces that
show’s shared image without changing the episodes or subtitles. **Remove local artwork**
clears the override on this device. Shared covers are cached separately for each account.

### Downloads

Book Sync looks for the furthest episode you’ve started, in season and episode order.
If you’re partway through it and need a copy on this device, Book Sync suggests it first.
Otherwise it suggests the next missing episode. With no history it starts at the first gap.
Specials (season 0) come after the seasons. It treats a video
as watched for this suggestion once you reach 95% or the last second. A download alone
doesn’t count as watching.

iOS manages the transfer of each part in the background. If iOS suspends or ends the app,
open Seiun to continue interrupted downloads. A download that loses its connection keeps its
finished parts and waits. It goes on when you return to Seiun, refresh Book Sync, start another
transfer or choose **Try again** on it. Pending downloads belong to the connected
account. Switching accounts or disconnecting cancels them. Uploads must be started again
after quitting the app.

With Book Sync connected, the latest playback position follows the same video across devices.
This also works for matching local copies and linked files. Only an explicit upload transfers media.
Pausing, leaving the player or backgrounding the app sends the latest position. Offline changes
stay queued for the same account. A rewind on one device also moves the resume point back on the others. The player checks for a newer save before starting, with a 1.5-second offline
fallback. A video within one second of its end starts over. **Sync playback positions now**
in the Book Sync sheet reports the result of a manual pass. A local series tile offers a
shortcut to its most recently watched unfinished episode.

Each installation writes one small JSON record per movie under
`sync/maps/video-progress/v1/<movieId>/<writer>.json`. Position and duration use milliseconds.
The UTC timestamp is the original save time in milliseconds since 1970. Ordinary sync uses
the existing metadata listing and downloads only changed records for local videos. Subtitle
timing, playback preferences and study notes stay on the device.

`BookSyncVideo.swift` streams independent 32 MiB parts through the existing HTTP key-value API.
The app sets no cap on total movie bytes. Available disk, provider quotas, network timeouts and
the safety limit of 50 MB per subtitle still apply. Retried uploads reuse matching segments.
If the file changes during upload, the existing segments stay intact. The catalogue entry
under `videos/v1/index/` is published after the movie and both subtitle objects are verified.
Abandoned uploads may leave unlisted parts on the service. A resumed download keeps complete
parts. Seiun checks both subtitle tracks and the digest of the entire movie before installation.
Clients without this feature ignore the video namespace.

Android and iOS share three optional catalogue fields. `show` is a display name up to
256 UTF-8 bytes. `season` and `episode` are numbers from 0 to 9999. An absent show name
lets the app infer the show from titles like *Frieren S01E13*. An empty name explicitly
keeps the video standalone. Moving an episode changes the catalogue entry while keeping
its media, subtitle and playback keys. Refreshing Book Sync also updates show assignments
for installed copies.

A bulk upload may also publish `videos/v1/index/catalogue.json` (up to 2 MiB). It maps
each movie ID to a JSON string containing the exact UTF-8 contents of its `entry.json`.
The listing remains authoritative. Seiun checks the account's cached metadata first and
only reads the snapshot for uncached entries. Each row must match the listed byte count
and SHA-256 ETag. Missing or stale rows fall back to individual requests, as does a broken
snapshot. Browsing the catalogue never fetches movie or subtitle files.

The movie bytes stay unchanged. Japanese SRTs keep their original encoding. ASS, SSA and WebVTT
are exported to a timed Japanese SRT with text and readings, without the source typography.
The translated SRT includes all imported cues, including multiline study notes.

If the shelf entry survives a device restore without its local video, use **Restore missing
video** in the Book Sync list. A local subtitle track keeps its study data and position.
The app leaves linked drives and existing video copies alone.

## Pieces

| Piece | File | What it does |
| --- | --- | --- |
| Core | `Libraries/ViewerCore` | Subtitle files into timed lines, inline readings, tap offsets, seek and picture geometry, the saved state of a video. A local Swift package with its own tests (`tools/test-viewer-core.sh`). The rules for subtitle files and file names come from the shared core. |
| Library | `Features/Video/Library/VideoLibraryStore.swift` | The list of videos and their saved state in `Application Support/HoshiVideo/library.json`, copies in `Media/`, subtitle files in `Subtitles/`. Copies are named by content hash, so a lost index is rebuilt from the files. |
| Importer | `Features/Video/Library/VideoMediaImporter.swift` | Copies or bookmarks a chosen file. A video left on a drive is reached through a security-scoped bookmark and watched for removal. |
| Playback | `Features/Video/Playback/VideoPlaybackController.swift` | One VLC player: open, play, pause, seek, subtitle timing, crop and zoom, audio tracks, progress saving, pausing when the app leaves the foreground, `LongFormAudioCoordinator` handoff with podcasts/audiobooks, and `ScreenAwake` integration. |
| Bar detection | `Features/Video/Playback/PictureSampler.swift`, `PictureBounds.swift` | On the first play of eligible videos, samples a few frames to find black bars encoded into the picture and crops them. |
| Player | `Features/Video/Player/VideoPlayerView.swift` | The screen: picture, subtitles, transport, settings sheets, and the dictionary card. |
| Subtitle text | `Features/Video/Player/VideoSubtitleView.swift`, `VideoSubtitleTap.swift` | Draws a line with readings in a web view and turns a tap into the text to look up. |
| Tab | `Features/Video/Library/VideoLibraryView.swift` | The list, the file pickers, search and removal. |
| Opened files | `Features/Video/Library/VideoOpenedFile.swift`, `HoshiReader-Info.plist` | Decides whether a file handed to the app is for Video or for the bookshelf. The document types and the declarations for MKV, WebM, SRT, ASS and WebVTT are Hoshi Video's. |
| Turning | `VideoOrientation` in `Features/Video/Player/VideoPlayerChrome.swift` | The app delegate asks it which way the device may turn: upright only on an iPhone unless a player is on screen, every way on an iPad. Leaving the player sideways turns the app upright again. |

The file layout and `library.json` format are the ones Hoshi Video used.

## JP Video Viewer port audit

The last source tree on the merged viewer line is `af73d9c8`, before the removal in
`e1940258`. The tag `jp-video-viewer-final` points to `28aefec1` on a different line.
Use both trees when checking for missing changes.

| Original work | Seiun implementation |
| --- | --- |
| Lower letterbox (`d9e1bcce`) | Picture geometry, caption viewport, and the per-video inset |
| Recent subtitles (`b20be6f7`, `be33f62c`) | Bounded history in `VideoTranslationPanel`, including untranslated lines |
| Wider card and live sizing (`e91e7fce`, `7ca32dab`) | Responsive panel and shared translation-card preferences |
| Arrow keys, X and Return (`528b07b6`, `eefbe014`, `c9fc70a0`, `fdc2f291`) | Player shortcut bindings and modal key commands |
| Configurable seek (`842118a0`) | One interval for double taps and keyboard seeks |
| Drive provider changes (`1121d66c`, `ccc7a30a`, `98866e7a`) | Recheck external content and allocation before continuing playback |
| Study and streaks | Listening goals, episode and session timing, tap and translation counts, local event log and JSON Lines export |
| Video mining | Paused frame, cropped to the picture, and padded subtitle audio for mapped fields. Lapis defaults include sentence readings and a saved translation when available. User mappings remain intact. |

### Differences from the standalone viewer

- Video translation uses Apple Translate and Vision. It does not forward media to a cloud chat
  model or recreate a provider's custom explanatory notes. Imported Markdown notes remain available.
- Book Sync and iCloud can share playback positions and streaks. Video settings stay local. Older viewing sessions without records cannot be reconstructed.
- The reader supplies the dictionary and its settings. Rotating during a lookup clears the
  selection and keeps playback paused. The translation panel adapts in place.
- UHD auto-crop samples the playing decoder to avoid competing for video memory. The player
  still offers manual detection. The standalone native Mac UI and diagnostic recorder differ
  from Seiun's iPad app on Apple silicon and its issue reporter.

## Dependencies

- **VLCKit** `4.0.0-a28` (LGPL-2.1) is a prerelease pinned to VideoLAN’s
  Swift package. The iPhone, iPad and Mac builds use the same dynamic framework.
- **Seiun Core** (`Dependencies/SuiStudyCore`) reads and writes subtitle files, matches translated files to
  them, reads the show and episode from a file name, and decides which subtitles belong to which video.
  Android runs the same code, and `Tests` in both apps run the case files in its `fixtures/subtitles` and
  `fixtures/videos`. Three things stay here on purpose: the fingerprint and the line IDs that name saved
  translations, the sorting of episodes, which needs the device's language rules, and the folding of readings
  such as `学校(がっこう)`, which runs while a subtitle is laid out.

## Tests

`VideoTestClip` (Debug only) writes a short grey H.264 clip. The hosted tests also use
the [bundled movie](SAMPLE_MEDIA.md) when available. For a release run with the samples
installed, run these commands from the repository root with the Simulator window closed.

```sh
bash tools/prepare-hoshi-core.sh
TEST_RUNNER_HOSHI_TEST_BUNDLED_MEDIA=1 \
  build/parity-python/bin/python tools/test_ios_parity.py
```

The UI checks start with a fresh library. They compare the displayed picture and clock
at alternating paused positions, confirm visible motion after resume, and exercise repeated
dictionary lookups while manually paused. The hosted playback checks also track decoded
frames, audio buffers and player identity, so a moving scrubber alone cannot pass.

Two optional environment variables add local fixtures to that command.

- `TEST_RUNNER_HOSHI_VIDEO_PLAYBACK_DIRECTORY` points to a directory of seekable videos
  with sound. Use clips at least six seconds long. No sidecars are needed.
  `LocalVideoInteractionTests` imports each file into a disposable library, seeks both
  ways while paused, resumes at 0.75× and 1.25×, and tries an alternate audio track
  when available.
- `TEST_RUNNER_HOSHI_VIDEO_ARTWORK_FILE` points to a JPEG up to 2 MB for the local
  Book Sync test server. The UI check verifies the cover before and after download.
  With no path set, the test uses a generated image.

### Menu and playback UI tests

Run the menu tests on both form factors after changing navigation, sheets,
gesture handling or player controls. Start with a local, moving video with an
audio track. Use at least 60 seconds for slower machines. The tests play the
video silently, using real frame and audio buffer counts to catch playback
stalls even when the time label advances.

```sh
python3 tools/test_ios_parity.py --ui-journeys /absolute/path/to/clip.mp4
HOSHI_IOS_DEVICE_FAMILY="iPad mini" python3 tools/test_ios_parity.py --ui-journeys /absolute/path/to/clip.mp4
```

Set `HOSHI_IOS_DEVICE_FAMILY="iPad Pro 11"` for the larger tablet.
Each command creates and deletes its own simulator. Run them sequentially when
sharing a build directory. The optional `HOSHI_DERIVED_DATA` variable selects
a different build directory. The command prints the path of its log in `build/`
and fails on an omitted, skipped or failed journey. Keep clips and logs local.

The standalone run requires all 16 journeys. It uses synthetic books and
transcripts, a disposable copy of the welcome recording and the supplied movie.
No account is required. Alongside shelf editing, settings persistence, imports,
cropping, recording management and playback menus, six sessions check that
readers can

- Clear a dictionary search and immediately type the next word.
- Switch a custom dictionary card to full width and restore its previous size.
- Use podcast playback controls with the full-width dictionary open.
- Keep a zoomed manga page in place through furigana changes and nested previews.
- Replay a video after a lookup, rotation and interruption.
- Leave a manga, open a local movie and return to the saved page in one launch.

The full release gate always requires 14 of these journeys. Set
`TEST_RUNNER_HOSHI_TEST_BUNDLED_MEDIA=1` to include recording management.
Set `TEST_RUNNER_SEIUN_REPORT_MOVIE` to an absolute path to a nonempty local
movie to include the read–watch–return session. Xcode passes that path to the
UI tests as `SEIUN_REPORT_MOVIE`. Without a movie, the gate excludes that
session from the Xcode run and the other player tests use a generated clip.
With both options enabled, all 16 journeys must pass.

The full UI suite also tests opening a file from a cold start. With a supplied
movie, it checks fresh frames and audio buffers before and after declining
transcription. On iPad it turns the player to landscape and back before
tapping the offer. This also covers the iPad rotation path where XCTest can
wait for a missing animation completion after a Files launch. The warm
library test uses the normal import code and opens the item from the Video
tab. It verifies the actual manga page image after returning to Books.

### Timing of video cards

The source title includes the paused movie time. The sentence starts half a second
before the tapped subtitle and ends half a second after it, with subtitle delay
applied once. The player stays paused. Changing the selected line, seeking,
switching audio or changing the delay invalidates an unfinished card.

AVFoundation clips supported tracks on the movie timeline. When it cannot see
the same number of tracks as the player, or cannot export the requested audio,
a silent VLC decoder captures stereo samples at their native rate. The decoder
discards preroll by timestamp and checks coverage before encoding M4A. Cutting
the last N seconds of a transcoded file was unreliable because packet boundaries
vary. The pinned VLC packetizers advance timestamps by one initial block for
FLAC and two for MPEG audio, even when the final block is shorter. Recheck
this when upgrading VLC. If a track starts late or ends early, only the
optional half-second margins can be padded with silence.

Run the callback tests without a simulator or VLC installation on the Mac.

```sh
bridge=Libraries/VideoSnapshot/Sources/VideoSnapshot
out=$(mktemp -d)
clang -std=c11 -DSEIUN_PCM_TEST -Wall -Wextra -Werror -fsanitize=address,undefined \
  -I"$bridge/include" "$bridge/MinedAudioBridge.c" tools/MinedAudioBridgeRegression.c -o "$out/pcm"
"$out/pcm"
```

For the end-to-end check, follow the commands in `tools/test_video_audio_timing.py`.
The script builds a manifest from five local video fixtures and additional
deterministic audio tracks. The hosted simulator test exports real cards' audio
with both signs of subtitle delay, exercises cancellation, and decodes the M4A
with AVAudioFile. The scorer compares those samples with an independent decode
of the selected track at the beginning, middle and end of each clip. It requires
at most 10 ms of shift, 30 ms of duration error and correlation of at least 0.85.
Use a new temporary directory for each run. Keep all video and audio outside Git.
To include the comparison in the full simulator suite, export
`TEST_RUNNER_SEIUN_AUDIO_RESULTS="$out/results"` after preparing the fixtures.
Run the scorer afterward. Without that variable the offline suite runs the
playback and sentence export tests without the external waveform comparison.

### Measuring Japanese speech on an iPhone

The first pass tracks which seconds contain sound. For gaps of 6–30 seconds
between recognized lines, Seiun can retry the same local audio with up to six
seconds of context on either side. It retries at most six gaps, processing at
most 20% of the running time or three minutes of audio, whichever is shorter.
Only non-overlapping lines inside the gap are eligible. A failed retry keeps
the first result, and cancellation still stops the job.

The generated SRT shifts lines up to 0.3 seconds later to compensate for early
starts. Short replies, adjacent captions and the end of the recording constrain
the shift. When evaluating a change, compare the same reference starts across
both versions, since splitting a line can introduce an extra match.

Use a paired iPhone with iOS 26 or later and local videos with one Japanese
audio track. Remove embedded subtitles from the test copies first. Keep the
reference captions on the Mac for comparison.

```sh
out=$(mktemp -d)
python3 tools/test_iphone.py --device "$UDID" --speech-results "$out/lines" \
  --clips /path/to/first.mkv /path/to/second.mp4
```

This runs only the speech test in a separate QA app. It imports the videos
without playing them, transcribes them through the normal video job, reloads
the saved subtitle tracks and copies their timed lines back as 001.json,
002.json and so on in argument order. The runner removes the QA app afterwards.
The destination must be a new directory outside the repository. Treat the
output as private. A passing test confirms track generation and valid timing
ranges. Measure text accuracy and sync separately against the reference captions.

### Playback and transfer coverage

- `Libraries/ViewerCore`: `tools/test-viewer-core.sh`, which builds the shared core for the Mac and runs `swift test`.
- `tools/subtitles`: `python3 tools/subtitles/test_check_subtitles.py`. `seiun-srt.sh` there checks a translated file with
  the import code of the app. Its README describes the format.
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

For a realistic test of the recent list, keyboard controls and frame capture, set
`TEST_RUNNER_SEIUN_REPORT_MOVIE` to a seekable clip at least 16 seconds long with
moving video and an audio track. The pause and Anki return tests check for fresh frames
and decoded audio buffers even when muted. A silent video with no audio stream will
fail both checks. The fixture supplies its own Japanese lines and translations. It checks that seeking
to 8 seconds and browsing backward leaves the player paused there until the selected
3-second cue is explicitly replayed. The keyboard test sends the hardware Enter event.
The hosted key command test dispatches Return and keypad Enter separately.

`testPausedFiveSecondJumpsKeepPictureAndSoundMoving` runs on the simulator and in
the iPhone QA suite with a generated 65-second H.264 movie and silent AAC.
It checks study and system pauses, rapid jumps, brief plays and seeks at 0.75×
and 1.5×. Each sustained play must reach the selected scene at the requested
rate and supply fresh frames and audio buffers. VLC can publish a second of
source frames at once, so each of two windows spans at least a full source
second with two polling ticks for jitter. On the physical iPhone the test
also samples the rendered gray ramp every 100 ms. At least half the samples
in each window must change, even when VLC reports healthy counters.
The same checks run on a simulator if it exposes the display layer. Only the
generated fixture permits pixel readback.

For the original long-keyframe
case, set `TEST_RUNNER_SEIUN_REPORT_MOVIE` to a seekable H.264 MKV with audio
at least a minute long on the simulator. This test opens that file in place.
Use a clip of that length for the full suite. Physical device checks ignore
host paths and always generate the silent fixture for this test.

For an isolated run on a paired iPhone, invoke
`python3 tools/test_iphone.py --device "$UDID" --video-regressions ios`.
The generated tests also issue 20 rapid seeks in three bursts on a silent AAC
and H.264 movie with a five-second maximum keyframe interval. Each burst checks
its last target, clock, two consecutive intervals of video and audio output,
and the identity of the decoder, session and surface. The device QA build
requires a changing rendered pixel. A simulator without display readback logs
the limitation and still checks both output streams. Separate cases cover
early stops, replay at the end, delayed callbacks, switching movies and
discarding a frame translation after a seek.

Repeat with `--video-regressions mac-study` to exercise the additional study window
logic in a disposable QA build. Only this explicit QA mode passes the Mac flag
to the test target and its host. Both modes generate their own fixtures, check
that every selected test ran, and leave the installed Seiun app alone.
The Mac study suite checks that short subtitle histories remain inside the visible
area when the panel grows. On a Mac, pause on the fourth subtitle and pin the third.
Replay the fourth from Saved study, pause, and dismiss the sheet. Without pressing
another key, check that all four rows are visible in a tall window, the third is
still highlighted and clicking the second changes the lesson. Then return to live
with a full history and confirm the latest row scrolls into view.
Window placement and native full screen still need a Mac.

The Mac-only simulator UI test
`VideoPlayerUITests/testSavedStudyBothEntrancesWordReviewAndFilteredSelection`
runs under the HoshiReaderUITests scheme with
`SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) DEBUG SEIUN_MAC_BUILD'`.
It uses a temporary library, the test dictionary, and the real library and
Live Translation views in one scene. It never sends a card to Anki. The hosted
export tests use a generated movie and a local stand-in for Anki. Only the
export fixture contains a measurable signal. Playback fixtures remain silent.

For Mac playback problems, open Settings → Diagnostics → Share Playback Log.
The log is separate from crash reports. It keeps up to 8 MB on the Mac,
including recent playback times, seeks, audio and video counters, timestamps
and temporary session IDs. It excludes movie IDs, titles, paths, subtitle
text and dictionary lookups. It leaves the Mac only when shared. The
renderer tests require the video layer to remain readable across a long
pause when it was readable before playback was interrupted. An advancing
clock and audio alone cannot satisfy the synthetic motion check.

Set `TEST_RUNNER_SEIUN_EXTERNAL_CLIPS_ONLY=1` together with
`TEST_RUNNER_HOSHI_VIDEO_PLAYBACK_DIRECTORY` for a playback run using only the specified
test files. The tests check rendered frames and played audio buffers after seeking and
changing speed. Apple translation tests inject responses to exercise cancellation,
out-of-order replies, imports during translation, and reopening saved batches. They
do not download languages or verify the system model's translations.

To exercise additional media, point `TEST_RUNNER_HOSHI_VIDEO_FIXTURES` at a local directory
containing one trio per video. Each trio should share a stem, for example `Episode.mkv`,
`Episode.ja.srt`, `Episode.translated.srt`. The playback test checks real decoded frames and
audio blocks, a seek and translated text. UI checks include a rendered translation for each
trio. The tests use silent audio output. Keep personal media and test screenshots out of Git.

`tools/test_ios_parity.py` runs a synthetic three-file upload and restore with a loopback server.
The video test creates a show, checks the recommendation, observes partial progress, closes
Book Sync during the download and verifies that explicit playback includes both subtitle tracks.
Set `TEST_RUNNER_HOSHI_LARGE_VIDEO_TEST=1` for a 1 GiB plus 37 byte transfer instead of the
normal two-part boundary test. Set `HOSHI_IOS_DEVICE_FAMILY="iPhone Duo"` to include the live
fold and rotation scenarios.

On an iPhone 17 Pro, the player matched 423 Japanese and translated lines from an MKV,
decoded a portrait VP9 WebM and played 3840 × 2160 HEVC Main 10 MP4s. Each of two
five-minute 4K files was sampled for about two minutes with six seeks. Device tests used
silent audio output. Duo checks use a simulator.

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
- The player uses the alternate demuxer bundled with VLCKit for MP4 and QuickTime movies
  with multiple picture segments. If playback requires frames before the first cut, it uses
  simple edit handling to avoid invalid player timestamps. Check subtitle timing around
  non-keyframe cuts in heavily edited exports.
