# Changelog

## [Unreleased]

### Added

- Shake your iPhone or iPad or take a screenshot, then tap **Report a Bug** to describe the problem without leaving your place. You can preview and remove a screenshot or a video from Photos or Files before sending. Reporting is also available in Settings and the reader and player menus.
- **Settings → About → Credits** thanks the original Hoshi Reader author and the sample creators.
- **Settings → Book Sync** now accepts your username and password. Your existing library token also works in the password field. Connected devices stay signed in and fill in your username automatically. Account creation and deletion remain available on the linked website.

- **Video**: a new tab plays your own video files with Japanese subtitles you can tap. Tap **+** to add a video and its subtitle file from Files (SRT, ASS, SSA or WebVTT), copied into the app or left on a drive and played from there. Tap a word in a subtitle to pause and look it up; closing the card carries on. Subtitle timing, size and position, playback speed, crop, zoom and your place are remembered for each video. MKV, MP4 and most other formats play. On an iPhone, turn the phone sideways for a full-screen picture. A video opened from Files goes straight to the player. Videos and subtitles stay on the device.
- **Back up recordings**: a recording’s **More** menu can back it up with its transcript — to your library account when one is connected, otherwise to your own iCloud. Recordings backed up from another device are listed under the ones on this device and can be downloaded. Nothing is sent until you choose it for a recording.
- **Japanese Podcasts**: the Podcasts tab is now there for everyone. Tap **+** to add a podcast episode or any Japanese recording from Files (MP3, M4A, M4B, WAV and others). It is transcribed on the device, then **Read along** highlights the line being spoken, starts playback from any line you tap, and looks up any word you tap. Transcription needs iOS 26 or later; older systems can still play the recordings. Lessons from a library account appear as a second source in the same tab.
- **Settings → Diagnostics** shows what went wrong on this device: crash, hang and exit reports from iOS, times the app stopped while open, and reader pages that had to be loaded again. Nothing is sent anywhere; the report can be shared as a text file.
- **Settings → Advanced → Storage Cleanup** finds and removes files left behind by imports, backups, restores and syncs that did not finish. Books, dictionaries, history and settings are never touched.
- **Keep Screen On** in **Settings → App & reading** stops the screen dimming while a book or manga is open.
- EPUB appearance gains **Blur Images** (tap a picture to uncover it), **Paragraph Spacing** under Advanced, and **Always Show Progress**, which keeps the progress line visible in focus mode. These follow your Android settings over sync.
- Tap a picture in an EPUB to view it full screen, zoom in and share it.
- **Collapse Dictionaries** replaces Auto-collapse: expand all, collapse all, or choose per dictionary, with an option to keep the first one open. **Compact Pitch Accents** lists pitch accents on one line and is on by default.
- The EPUB importer accepts a folder and imports every EPUB inside it.
- First-launch setup can save a shared sync token and install the recommended JMdict and Jiten dictionaries. Missing setup is offered again after a restore.
- Manga available on your sync server appear under **Not downloaded**. Tap covers to download them one after another: each shows Waiting, a filling ring and Finishing, then moves onto its shelf as soon as its own download is done. Downloads can be cancelled individually and retried; interrupted downloads resume, and the reading position arrives before the manga opens. Chats, translations or statistics that cannot be read never block the download; they follow with a later sync.
- Manga OCR bubbles show offline furigana by default. Long text scrolls inside its bubble, and nearby pages prepare three ahead and two behind for faster turns.
- Sentence reading offers stacked and side-by-side Japanese/English panes. Sentence turns update the regular bookmark and reading statistics, and **Finish book** records completion.
- Manga, EPUB, shared appearance, Popup Cards and Sasayaki reading preferences sync across devices, including resets to defaults. Custom font files still need importing on each device.
- Optional usage reporting starts off on each installation, including after a restore. Turn it on in **Settings → Advanced**. The first report waits 20 hours. Reports exclude reading content, titles, credentials and sync addresses. Turning it off removes the local identifier.

- Today, repeated words, manga bubble and translation counts, reading timelines and trends include activity from every device using HTTP sync. Logs upload as compressed daily files and compact older months automatically.

- HTTP sync keeps reading history for every book, including books never downloaded here and books deleted from any device. Statistics shows when other devices were checked and marks books that are no longer installed.
- Changing your daily goal applies from the current reading day forward. Earlier days keep their original targets when your devices sync. Reading through October 31, 2026 keeps the previous statistics time zone (US Eastern by default) and earlier streak credit. From November 1, sessions count on the local reading day where they were recorded and Today follows your device’s clock. Statistics reuses earlier reading days when recent activity changes and updates them when older reading arrives through sync. Reading time is sent while you read, with independent bookmark transfers and a final flush when leaving the reader.

- Listen to a podcast's original recording with a following Japanese transcript and offline furigana. Tap a timestamp to play from that line, tap a word to pause and look it up, and optionally reveal English. The transcript uses the EPUB reader's text layout and font settings. Furigana sits above its kanji without repeating kana endings, and Appearance provides the shared font and furigana controls. Lessons and original recordings remember separate positions.
- Set the daily reading goal from 1 to 120 minutes and choose when the reading day resets, defaulting to 3am. Statistics use the same boundary throughout, with older history counted once on its recorded day.
- See pretranslation badges on books, manga and collapsed shelves.
- See transfer speed and estimated remaining time during HTTP sync, cancel a sync, and remove inactive interrupted downloads from HTTP settings.
- **Settings → Manga → Small text** offers visual Subtle, Balanced and Strong presets, adjustable enlargement amount and cutoff, and a live original-versus-enlarged preview. Preview an actual manga page from Settings or **Preview text size** in the reader menu, starting at the current page. The preview uses the full reader viewport with transparent overlay controls that can be hidden, keeping the actual reading scale, zoom and landscape spreads. Compare Original size and Adjusted, browse pages or spreads, and save or cancel without moving your reading position. The preview uses the same furigana layout as the reader. Smaller text may match but never overtake larger text. Choices sync between iOS devices separately from Android. The Translate button is slightly larger when displayed alone.
- On iPad the tabs have their own bar at the bottom, so all five stay reachable beside the bookshelf's actions in both orientations. **Add manga** is a plus button that opens Files directly; sorting, selection, shelves and EPUB import are under Bookshelf options.
- Manga imports run in the background, one volume after another with progress, and a volume appears on the shelf only when it is complete. **Mark Read** works for manga.
- Podcasts remember the playback speed. Headsets and remotes that send a single play/pause command control podcast playback.
- Restoring a backup asks for confirmation, naming the file, before it replaces anything.

### Removed

- **ッツ / Google Drive sync.** The app no longer signs in to Google Drive or exchanges progress, statistics and audiobook positions with ッツ Reader. Its setup screen had already been taken out of Settings. On the first launch after updating, any Google tokens and client ID it had stored are deleted from the device. Reading history that was imported from ッツ earlier is kept. Your library account and iCloud are now the two ways to move data between devices.
- **News.** The article reader, its saved-article pre-translation and the publishing tool are gone. Articles you had saved stay in the library as ordinary books.

### Changed

- **Books → + → From URL** downloads a manga ZIP or CBZ from any https site, also when the site hands the file over from another server. The text layer a reader link names is still checked before it is used.
- Statistics is redesigned. Today leads with your reading time and shows activity as tiles (manga counts only when you read manga), an hour-by-hour chart of the reading day coloured by book, the day's sessions and wrapping chips of words you looked up more than once. The streak shows a flame, today's progress toward the goal and what is left to keep it, and notes a new record. The goal is saved when you let go of the slider; reading day settings show this device’s time zone. The heatmap has month labels and a Less/More legend, weekdays and devices read as labelled rows, and each book shows when it was last read. Trend charts show units, a legend and the selected day's values, tap to select without stealing scrolls, and activity keeps the local date where it was recorded. Reading time includes seconds, such as "2h 14m 39s" or "45s", empty statistics show a clear message instead of zero charts, and large text sizes stack instead of truncating.
- Manga lookups open beside the bubble on the roomier side, with Translate and Copy staying on the other side. When a wide or zoomed bubble leaves little room, the lookup opens beside the tapped character. The Full width setting still opens the dictionary across the bottom.
- Manga Statistics shows saved All Time totals first. Estimated Pace and Time to Finish use the average after excluding the fastest and slowest 10% of timed pages when there is enough reliable timing. Otherwise they use the volume’s total tracked reading time and pages read.
- Reading options are grouped under **App & reading**, **Manga**, **EPUB** and **Popup Cards**.
- Closing a translation popup or leaving its reader keeps the request running and saves its reply to history. The history button shows running or unseen replies, and failed requests offer Retry. iOS background execution remains subject to the system's time allowance.
- Reading positions retain recent navigation and causal heads from each device. Reopening a book preserves its timestamp; backward moves, offline navigation and explicit ッツ imports survive synchronization.
- Normal EPUB pages keep Japanese words and ruby together and prefer sentence boundaries while preserving publisher line breaks and illustrations.
- Chapters with that layout open quickly: a 50-page vertical chapter is ready in about a third of a second instead of over four seconds, and a 100-page one in under a second instead of thirteen. With the default line height, text and furigana are laid out as before. With a custom line height, a line with furigana after a paragraph's first is 1–3 px tighter, now the same as the first, and lines that hold enlarged inline text or superscripts can be a pixel or two taller. If a very long chapter cannot be finished within its time budget, the rest of it keeps ordinary page breaks, and a whole book in a single file keeps the publisher's layout.
- Manga opens on its saved page at once instead of waiting for sync; a newer position from another device still arrives a moment later.
- The first-launch dictionary download retries, falls back to GitHub's release service when the direct download fails, and reports the step that failed. A dictionary import that was interrupted is no longer listed as installed.
- Podcast playback: dragging the position slider seeks once when released, timestamps keep their seconds past the first hour and are easier to tap, and original recordings are timed precisely so the highlighted line stays with the sound.
- A translation shown from the stored pre-translation offers **Get a fresh translation**. An on-device translation waiting for an earlier one says so instead of showing the other bubble's reply.
- `install.sh` installs the optimised Release build by default; `CONFIG=Debug` selects the unoptimised one.

### Fixed

- Fixed a crash when tapping manga words in quick succession while a dictionary card was closing.
- Tapping inside a Japanese word in a manga bubble can now find and highlight the whole word when the dictionary confirms it.
- A previous lookup can no longer change the audio for the current Anki card. Audio setup problems are shown before saving.
- Recording restores refresh changed transcripts. Reconnecting keeps late results from a previous library out of the new one.
- Sync retains older reading totals and reports interrupted transfers more accurately.

- **Sync now** is available again as soon as your library is up to date, while the reading activity of your other devices continues in the background with its progress in Settings. Cancelling that part no longer reports the whole sync as cancelled or delays the next automatic sync.
- A sync that loses its connection stops at once instead of trying every activity log, and a manga you tapped shows its error right away.
- Reading activity is no longer counted twice when another device had saved an event under a neighbouring day, or when one day could not be downloaded during a restore.
- Statistics no longer says that other devices were checked before their activity has arrived, and shows a problem with an activity log right after the sync. Your first recorded day is found even when older activity logs are empty.
- Cards saved to Anki keep the word's pronunciation when `{audio}` shares a field with other text (AnkiConnect), and when the audio source's link does not end in a file name (AnkiMobile). If a card is saved without its sound or its audiobook sentence, the ♪ button shows ✕ for a moment, and **Settings → Anki** says when no audio source is set up.
- Sentences, titles and selected dictionary text that contain `<` or `&` reach Anki as they are written. Anki hid the text after a `<`.
- A dictionary card stays open while closing it would lose the Anki card being made: until the word’s recording is found, and in Video until the card is saved. It can always be closed after ten seconds.
- Words added while an Anki backup is being imported stay marked as added.
- An audiobook sentence longer than 30 seconds adds the sound of the line you looked up instead of none.
- Playing the audiobook from a dictionary card also silences a pronunciation that is still loading.
- On a new device, books and reading positions arrive before the activity history of your other devices, which needs a request per device and day. If the app is closed during that first download, the next sync continues where it stopped.
- Reading activity synced from another device or an older month is no longer copied again on each sync in rare cases, and a deleted or empty activity log no longer leaves an error or is asked for on every sync.
- A reading history too large to upload no longer stops the clean-up of expired downloads.
- A podcast's text opens at its top. It often opened a few points further down.
- A long reply from Claude is no longer cut off after 2,048 tokens. The limit is 8,192 now, and Claude has five minutes to write that much. Newer Claude models think before they answer, which could use up the old limit before the answer began.
- Long replies from OpenAI and compatible services also have five minutes to arrive instead of 90 seconds.
- The note below the word table of a translated subtitle, such as "Grammar: …", stands below the table instead of being its last row. The same goes for AI replies.
- Book Sync suggests a show's first episode before its specials (season 0), which come after the seasons.
- Covers for books that came without one are made in the background. The shelf used to stand still for them, for example after a big sync.
- Statistics shows today's activity sooner on a busy device.
- The Dictionary tab says when nothing was found, and offers to download a dictionary while none is installed. Once one is there, it repeats the search. It was a blank page before.
- After "Continue without downloading", tapping an unknown word in Podcasts or Video says that a dictionary is missing, also when the sample manga's glossary is there.
- The + on dictionary cards appears once Anki is set up; before, it did nothing. Fetching from Anki says so when AnkiMobile is not installed.
- A renamed recording also gets its new title under Now playing and on the lock screen. Files that could not be added are named, and the message can be dismissed.
- The switch for usage statistics no longer calls them anonymous, since a report carries a random ID for the installation. The privacy page in the app also describes the syncing of video positions.
- About shows Seiun's own license, the full GPL and LGPL texts, and the libraries of Seiun Core.
- Folding or rotating a book whose own style sheet lays its lines out differently on a wide page, as some poems do, opens the chapter again at your place, so that words, lines and pages are as if the book had been opened at that size. Other books still change their size without loading.
- EPUBs keep your place inside a long paragraph when the device is folded, unfolded or rotated, or the book is opened again. Both layouts could go back to the paragraph's first line or skip the rest of it.
- Turning the page as a chapter changes, by hand or by the audiobook, no longer saves the old chapter's progress in the new one, and several fast swipes at a chapter's end turn one chapter instead of several.
- Folding, unfolding or rotating the device, or moving a Split View divider, lays the open page of a book out again at once. It used to load the whole chapter anew, which took a second or more.
- Following a link while folding or unfolding opens the link's target, not only its chapter. This now also works for links within the open chapter.
- Text skipped by following a link no longer counts as read, and a character that a book writes as a code counts as one character.
- The first swipe after going back from a link turns the page when the book's title is hidden. The page changed its size in that moment and stayed where it was.
- iPhone Duo: a book fills the inner display after unfolding, Popup Cards settings and the reading heatmap follow the window, and the keyboard stays in Go to page.
- A manga that ends on a two-page spread counts as finished there. If you got there by unfolding or rotating, one more swipe forward finishes it. Tapping a manga bubble opens the one under your finger, not a smaller one beside it.
- An AI reply that the service's safety filter refused or stopped partway is reported as declined, and one that the service broke off says so. Before, an unfinished reply looked complete.
- On an iPad with a keyboard attached, the shelf no longer drops frames while scrolling. iPadOS kept searching every book for a place to put the keyboard focus.
- The shelf no longer stands still for a moment while the app compares every book's reading history with the server, as it does after a big sync.
- AI replies that were cut off at the model's length limit say so, and a fresh translation that fails says that instead of showing the old one again.
- A file opened from another app no longer waits until the app is restarted if a reader could not be shown over a closing sheet.
- Importing an EPUB or manga that sync had already put on the shelf no longer adds a second copy; for an EPUB the app says it is already in your library. Deleting one of two copies used to delete the book on every device.
- Books deleted while signed out, or under another sync account, are no longer deleted from the account you connect next. A book another device imported after you deleted it here comes back instead of being deleted again.
- One damaged bookmark list on the server no longer stops syncing on all of your devices.
- A device whose own bookmark list on the server was damaged syncs its places again after the app is restarted, and the sign-in page of a network is no longer taken for such a list.
- A book imported while a device’s clock was ahead can be deleted from your other devices.
- A novel uploaded by an early Android version syncs again and can be downloaded on a new device. It was reported as sharing its ID with a manga, and both were skipped.
- A backup can be restored when it holds a book that was still syncing, or a damaged one. The rest is restored, damaged books are named, and an intact copy on this device is kept in their place. Backups also leave out partial downloads, which could be gigabytes.
- Restoring a backup keeps novels whose file lacks a chapter that they list, and manga that lack a page. An intact copy on this device still takes precedence.
- No sync starts while a backup is being restored. Leaving the app and coming back could start one in the middle of it.
- A book you bring back by restoring a backup stays: sync no longer deletes it again, and your other devices get it back too.
- Dictionaries are no longer deleted when iOS starts the app before the device is first unlocked after a restart.
- Moving a book to a shelf, or creating, reordering or deleting a shelf during a sync, no longer undoes shelf changes that had just arrived from another device.
- Deleting several books deletes exactly the ones you ticked, also when a sync changes them in the meantime.
- Books over 900 MB continue an interrupted download where it stopped instead of starting over, and hashing a large book no longer uses as much memory as the book's size.
- Replacing a synced book checks for free space before downloading it. A replacement the server cannot take is refused once instead of being packed again on every sync.
- Importing a word-audio database keeps the old one until the new one is fully copied, shows progress, and reports a failure.
- One damaged book no longer stops the reading time of your other books from being uploaded.
- Reader settings keep saving and syncing after the device's clock was set ahead and then corrected.
- A manga imported from Files after its download failed appears on the shelf at once.
- Storage Cleanup also finds what interrupted EPUB, link and Anki imports and interrupted book syncs leave behind.
- Video pauses when headphones are removed and for a call, and continues after the call if iOS says so. It used to play on through the speaker.
- Uploading a large video to the library account no longer uses as much memory as the video's size, which closed the app.
- A finished video or audiobook plays again from the start on the first press. A finished audiobook also lets other audio resume, and its button no longer stays on "playing" after headphones are removed.
- Translated subtitles made from a file whose numbering starts at 0 or skips empty lines are accepted. A partial translation that could belong to either of two lines spoken at once is refused with an explanation instead of being guessed.
- Episodes whose ASS or WebVTT lines contain a blank line can be uploaded, and positioning tags no longer appear in SRT and WebVTT lines.
- A video or subtitle opened from another app stays available until it has really been imported.
- Generating subtitles for an MKV or WebM covers the whole file, or says that its audio could not be read, instead of stopping early.
- Playing a word's audio while a podcast, audiobook or video is starting no longer leaves it stuck.
- Video and podcast study days keep their dates, and streaks their length, after you travel to another time zone.
- A video download that loses its connection keeps what it has and goes on later. It used to be dropped together with everything waiting behind it.
- Pausing right after replaying a finished video pauses it. It could play on unseen.
- Two video cards saved in quick succession both get their sentence audio.
- Play works again after a video could not be opened, the subtitle returns when iOS discarded its page, and the audiobook highlight returns after the page is redrawn.
- **Foldable / iPhone Duo layout and orientation**: unfolded wide screens now allow landscape rotation, keep the tab bar unobstructed, adapt dictionary and AI popups to the live window size (capping full-width popups at 600 pt), preserve search text, manga scroll/zoom, and podcast transcript scroll anchors across live fold/unfold and rotation, and dismiss stale lookups or overlays cleanly on resize.
- **Whole-app stability and reliability hardening**: serialized `AVAudioSession` work off the main thread across video, podcasts, audiobooks, and dictionary audio; hardened EPUB/manga WebView recreation, highlights, font downloads, and corrupt-book skipping; hardened Dictionary/Anki backup imports, local media server locking, popup crash reload, and AI offline fallback; hardened backup/restore symlink rejection, interrupted-restore recovery, background download reattachment and 4xx resume cleanup, CloudKit statistics batching/retry/QoS, and atomic local podcast saves.
- Video playback now shares audio ownership (`LongFormAudioCoordinator`) and screen-awake ownership (`ScreenAwake`) with Japanese Podcasts, audiobooks, and on-device transcription; paused foreground recovery leaves other playing audio undisturbed; background suspension stops the playback tick timer; prepared subtitle furigana is reused lazily on cue changes.
- Video and subtitle files opened from Files, AirDrop, or share sheets remove transient `Documents/Inbox` copies safely after import, wait cleanly for first-launch onboarding dismissal instead of being dropped, and open a matched video or show a clear message when standalone subtitles are opened.
- Local Japanese Podcasts transcription keeps a re-queued recording intact if cancelled and restarted immediately and cancels Apple speech model downloads cleanly. Recording backups to iCloud now fetch only metadata on title/transcript updates (never re-downloading the audio asset), run at user-initiated QoS with live progress and cancellation, unwrap CloudKit partial failures, and report the 250 MB asset limit clearly. Library-account recording backup listings cache unchanged `meta.json` by ETag, and damaged local podcast indexes are moved aside once and rescued from disk without overwriting unreadable files.
- App Store metadata, `PrivacyInfo.xcprivacy` (`3B52.1` for user-picked external files), `HoshiReader-Info.plist` (`Alternate` rank for generic ZIP archives), write-only `NSPhotoLibraryAddUsageDescription`, `About` MIT notices (`Textual`, `swiftui-math`, `swift-concurrency-extras`), and translation-provider error paths are aligned with the Manga, Podcasts, and Video release.
- The yellow highlight in a manga bubble stays visible while its dictionary card is open, including when the bubble scrolls to reveal the word.
- Reading-history conflicts, bookmark conflicts, and reader preference edits use Android's rules. Manga pace estimates, small-text sizing, and dictionary frequency ranking also match Android.

- Scrolling no longer stutters while HTTP sync is set up. When nothing changed, the five-second sync check and the reading-history sync (once a minute, and every 30 seconds while reading) now do almost no work on the main thread and write no files. Books whose position Android last saved were rewritten and announced as moved every five seconds; they are left alone. A sync that changes nothing no longer reloads the whole bookshelf.
- Covers whose image is not book-shaped, such as a two-page spread, fill their place on the shelf instead of being stretched.
- Manga reading time no longer counts while the app is in the background after a slow book load. Reading days whose midnight is skipped or repeated by daylight saving time keep their reading and streak, and the goal bar matches the streak.
- The first tap outside a dictionary popup closes it before another word or reader control acts.
- Audiobooks keep playing through chapter restoration, and a playing audiobook keeps its page when another device's position arrives or the app returns to the foreground; Anki audio preparation runs off the main thread.
- Importing the same ッツ statistics on multiple devices counts the shared history once. Imports preserve current reading, cleared imported history stays cleared after sync, and finished books retain 100% progress.

- Statistics stays responsive while browsing per-device reading history.
- Downloaded font collections use the selected reading face in native sentence text, including regular Klee and the horizontal Kyokasho variant.
- Book downloads continue through background suspension and retain resumable progress after interruptions.
- Recover missing reading history even when the library otherwise appears unchanged, and preserve updates made while statistics are syncing.
- AnkiConnect no longer reports a card as added when media storage or the returned note result failed.
- Cancelling a backup restore before it commits preserves the current collection.
- Scrolling no longer stalls for longer each day of the month once several devices publish reading activity. Every reading-history sync re-read the dates of all activity files inside nested loops on the main thread, which reached half a second and more with three devices late in a month; it now takes about two milliseconds.
- A page that iOS discarded while the app was in the background is loaded again at the saved place when you come back, in EPUB, manga and podcast transcripts. Before, the page stayed blank, and a swipe on a blank EPUB page moved to the next chapter and saved that as the reading position.
- A part of an EPUB that is not an HTML page, such as a standalone SVG image, is shown and can be swiped past instead of leaving an empty page.
- Continuous reading goes on after a jump inside such a page. It stopped turning chapters.
- A dictionary card closes when translations that just arrived reload the page under it.
- A book whose title starts with a dot, such as ".hack//SIGN", appears on the shelf after import instead of landing in a hidden folder.
- The local server that hands a card's cover and audio to AnkiMobile accepts connections from this device only.
- A vertical EPUB whose markup starts a paragraph on a new line no longer reopens at the chapter's first page.
- The reader can always be closed. It could not when the shelf section it was opened from disappeared meanwhile, for example after finishing the only book under Reading.
- A book that cannot be opened shows a message with a Close button instead of an endless spinner.
- The first search in the Dictionary tab shows its results instead of an empty page.
- A backup of dictionaries can no longer be restored over the books, or the reverse; both are `.hoshi` files, and the mistake replaced the whole collection.
- Opening an EPUB or Anki file from another app no longer deletes manga archives that are still waiting to be imported.
- Manga and dictionary imports that were interrupted by the app closing no longer leave their unpacked files behind.
- A book with a damaged statistics file can be deleted, here and from another device; the file is kept for recovery.
- A translation that arrives after its book was deleted no longer recreates the book's folder, which blocked importing the book again. A damaged translation history is kept beside the new one instead of being overwritten.
- Opening a translation popup no longer reads the book's whole translation history unless the history is shown.
- Sentence mode: tapping a reading looks up its own word rather than one in the line above, and a book without chapter sizes opens at its saved sentence instead of the chapter's last one.
- Podcast transcripts no longer go blank after long background listening; resuming after playing a word's audio keeps the lock-screen controls; an imported audiobook position is applied to an audiobook that is already loaded.
- The Podcasts tab checks its listing off the main thread, rewrites its saved listing only when it changed, and stops checking while a transcript covers it.
- A custom AI model name can be typed even when it starts with the name of a listed model.
- Anonymous usage statistics keep their twenty-hour interval after the device clock is set back, and report the app language without the region.
- Dictionary entries can only create the elements dictionaries are defined to use.
- Cancelling a sync no longer makes the reading-position history of a book wait before it is tried again.
- A sync server cannot name a book in a way that unpacks it outside the library.
- Selected books, and the icon-only buttons for moving and deleting them, importing dictionaries and deleting fonts, are announced by VoiceOver.
- A dictionary whose archive gives it an empty, hidden or path-like name is refused with a message instead of being installed where it cannot be listed.
- Leaving the Backup screen while an archive is being made no longer leaves "Archiving…" on it.
- Turning a page in a long EPUB chapter does less work to record the reading position.
