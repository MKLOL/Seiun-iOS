<div align="center">

# Seiun – Japanese Immersion

![Platform](https://img.shields.io/badge/platform-iPhone%20%7C%20iPad-lightgrey)
![iOS](https://img.shields.io/badge/iOS-18%2B-lightgrey)
![License](https://img.shields.io/badge/license-GPLv3-blue)

</div>

Seiun (星雲, Japanese for “nebula”) is a Japanese immersion app for iPhone and iPad. Read manga and
books, watch videos with Japanese subtitles, and listen to podcasts and recordings while you follow
the text. When you meet a word you don't know, tap it to see what it means and save it to Anki.

It is free and open source. Once your dictionaries are downloaded, looking up words works offline.
[Seiun](https://seiun.moe/) · [Support](https://seiun.moe/support) · [Privacy policy](https://seiun.moe/privacy)

<p align="center">
  <img src="Pictures/readme/library.jpg" alt="The library with manga and books" width="165">
  <img src="Pictures/readme/manga-lookup.jpg" alt="A word looked up in a manga speech bubble" width="165">
  <img src="Pictures/readme/book-vertical.jpg" alt="A book with vertical text and a dictionary card" width="165">
  <img src="Pictures/readme/podcast-read-along.jpg" alt="A transcript that follows a recording" width="165">
</p>

[Get the app](#get-the-app) · [First steps](#first-steps) · [What's new](docs/CHANGELOG.md)

## What you can do

### Read manga

- Tap a speech bubble to show its text in clear type, then tap a word to look it up. Seiun can add
  furigana to the text.
- Import a folder, ZIP or CBZ. If the pages were prepared with
  [mokuro](https://github.com/kha-white/mokuro), the text is ready to use. For plain scans, Seiun can
  recognize the Japanese on your device.
- Pages turn from right to left. Zoom in, enlarge small text, or see two pages side by side in
  landscape.
- Ask for a translation of a bubble or any part of the page, if you add a
  [translation provider](#first-steps).

Meet Narwhy, Pandica and Manatoto in *Seiun Welcome*, a [three-page comic](docs/SAMPLE_MANGA.md)
with a small offline glossary and an English translation to try on page 2.

### Watch videos

- Open your own videos (MP4, MKV and most other formats) with a Japanese subtitle file (SRT, ASS, SSA
  or WebVTT). Copy them into the app or play them from a drive. Furigana is shown above the subtitles.
- Tap a word in the subtitles. The video pauses while you read the dictionary card.
- Add a translated SRT and keep it out of sight until you need it. **Show translation** opens the
  translation and notes for the current line.
- No subtitles? On iOS 26 or later, Seiun can make Japanese subtitles on your device.
- Jump to any line, fix the timing, change the speed, or crop and zoom the picture.
- Keep episodes together by show and continue where you stopped.

[More about video](docs/IOS_VIDEO.md)

<p align="center">
  <img src="Pictures/readme/video-lookup.jpg" alt="A word looked up in the subtitles of a paused video on an iPad" width="560">
</p>

### Listen to podcasts and recordings

- Add a podcast episode or any Japanese recording from Files. It keeps playing in the background.
- Select a timed SRT, VTT or Book Sync JSON transcript with the audio, or tap **Import transcript**
  on a recording you already have. On supported devices with iOS 26 or later you can also generate one.
- **Read along** highlights the current line. Tap a timestamp to play from there, or tap a word to look it up.
- Back up a recording to your iCloud if you want to. Nothing is sent until you choose to.

[More about podcasts](docs/IOS_PODCASTS.md)

### Read books

- Read EPUB books with vertical or horizontal text, page by page or in one long scroll.
- Choose the font, size, spacing and theme. Highlight passages in five colors.
- Use sentence mode to read one sentence at a time.
- [Read along with an audiobook](SASAYAKI.md). Match a book with its SRT file and your MP3 or M4B, and
  Seiun highlights each sentence as it is spoken.

### Look up words and save them to Anki

- Seiun understands conjugated words, so tapping 食べなかった finds 食べる. Tap a word inside a
  definition to look that one up too, or search in the **Dictionary** tab.
- Import any Yomitan term, frequency or pitch accent dictionary. On first start, Seiun offers to
  download JMdict (Japanese to English) and Jiten (how common a word is).
- Play a recorded pronunciation from your enabled sources. If none is available, Seiun uses
  the Japanese system voice with the dictionary reading or an offline reading of the word.
- Add a word with its reading, meaning and sentence to
  [AnkiMobile](https://apps.apple.com/app/ankimobile-flashcards/id373493387) or through AnkiConnect.
  Cards can also hold pronunciation audio, pitch accent, word frequency and the cover of the book.
  The fields used by [Lapis](https://github.com/donkuri/lapis) are supported.

### See your progress

- Keep a reading streak with a daily goal you choose.
- See today's reading time, the words you looked up more than once, and how your reading changes over
  weeks and months.
- Turn on iCloud to add up your reading on all your Apple devices.

<p align="center">
  <img src="Pictures/readme/statistics.jpg" alt="Today's reading, repeated words and the reading streak on an iPad" width="400">
</p>

## Get the app

Seiun requires iOS or iPadOS 18 or later. The iPad app also targets Macs with Apple silicon.
You can [build it yourself](#development) with Xcode.

## First steps

1. When Seiun opens for the first time, let it download the two dictionaries. Then choose **Read sample
   manga** for a short tour.
2. In **Books**, tap **+** to add manga. EPUB import is in the **⋯** menu. **Podcasts** and **Video**
   have their own **+**.
3. Tap a word.
4. On iPhone or iPad, open **Settings → Anki** and connect AnkiMobile. On an Apple silicon Mac,
   follow the [desktop Anki setup](#desktop-anki-on-mac). Check the [audio fields](#card-audio)
   before saving a card.

Two more features are optional in Settings.

- Under **About → Private access → Translation provider**, enter your own API key for OpenAI, Anthropic, DeepSeek, Qwen or Kimi
  to translate manga text and images. Seiun asks for your permission before it sends anything.
- **Book Sync** links to [account creation and deletion](https://seiun.moe/book-sync?tab=sync).
  Accounts you create include 500 MB. Enter your username and password in **Settings → Book Sync**.
  A library token also works in the password field. Existing connections stay signed in.
  Keep the token private. Generating a replacement invalidates the old token on every device.
  Choose **Disconnect this device** to stop syncing here. To delete the account and library,
  sign in on the site, check your username and choose **Delete my account**.
  With an access token for a Book Sync library, your books, reading positions,
  statistics and settings stay the same on all your devices, including Android. You can also upload
  videos, back up recordings and, if the library offers them, listen to podcast lessons.

## Video screenshots on Anki cards

When you add a word from a video, Seiun captures the paused frame with your video crop.
Player controls, the dictionary and Seiun subtitles stay out of the image. Lapis uses
**Picture** by default. The existing `{book-cover}` mapping uses a frame for videos
and a cover for books. Use `{video-screenshot}` for a video-only field.

AnkiMobile needs a separate field for the image. In **Settings → Anki**, choose a note
type with an image field on the back. AnkiConnect can also place a screenshot alongside
text, and does this automatically for the standard Basic and Seiun Audio mappings.
If Seiun cannot attach a requested frame, tap **+** to retry while the video is paused.

## Card audio

Tap **♪** to hear a word. Seiun uses recordings from **Settings → Advanced → Audio** first.
If the recording is missing or unreadable, Seiun makes a sound file with a Japanese voice
on the device. The voice needs to be installed. An automatic reading can be wrong for
names and words with multiple readings.

The pronunciation field uses `{audio}`. The spoken line uses `{sasayaki-audio}`. This second
field contains the original audio for the tapped video subtitle, podcast line or aligned
audiobook passage. Video and podcast clips are limited to 30 seconds. A book or manga
without a recording gets word audio alone. Seiun does not use the microphone.

With AnkiConnect, the default Basic card puts both sounds on the back. Custom templates
can place the two markers in any displayed fields. With AnkiMobile, give each sound
its own field on the card back. A two-field Basic note has no room for both recordings
alongside the word and definition. If you imported the **Seiun Audio** note type, fetch
your note types again and choose **Use Seiun Audio fields** in **Settings → Anki**.
This applies to new cards. Anki controls automatic playback during review.

## Desktop Anki on Mac

1. In desktop Anki, open **Tools → Add-ons → Get Add-ons** and install
   [AnkiConnect](https://ankiweb.net/shared/info/2055492159) with code `2055492159`.
2. Restart Anki. Keep the profile that should receive your cards open.
3. In Seiun, choose **Settings → Anki → Connect to Anki on this Mac**. Check the deck,
   note type and field mappings. A fresh Basic setup uses the expression on the front
   and the reading, definition and available audio on the back.
4. Look up a word, tap **+**, then check the new note in Anki’s **Browse** window.

The shortcut uses [AnkiConnect’s local endpoint](https://github.com/FooSoft/anki-connect#make-your-first-request)
at `http://127.0.0.1:8765/`. If you already use a different address, check it in **AnkiConnect settings**.

## Problems and ideas

To report a bug privately, shake your iPhone or iPad or take a screenshot, then tap **Report a Bug**
at the top of the screen. You can also use **Settings → Report a Bug** or the options menu in a book
or video. Describe the problem and optionally capture the app screen, choose a saved screenshot,
or select a video from Photos or Files. You can attach one item at a time. Preview the picture
and any recorded sound before sending. Seiun prepares a compressed MP4 on your device and
leaves the original alone. The limit is 10 MiB per video, or 40 MiB for Book Sync admins.
With a connected library, confirm **Send to Book Sync** and keep the private report ID for follow-up.
If you use the share sheet instead, check the app and recipient you choose.
You can also open the email draft or share the report through your email app and
send it to ristachedragos@gmail.com. You can also [open a public issue](https://github.com/MKLOL/Seiun-iOS/issues).
Leave out library tokens, API keys, passwords and private reading material.

## Privacy

Your books, recordings, videos, dictionaries and reading history are stored **on your device**. There
are no ads and no tracking across apps.

- Recognizing text in manga and speech in recordings or videos happens on the device.
- iCloud statistics, recording backups, the private library and translation are all off until you set
  them up.
- **Usage reporting** starts **off** on each installation. If you turn it on in **Settings →
  Advanced**, it sends a random ID, the app and system version, device type, screen size, language,
  library counts and a few settings to `seiun.moe`. It never includes titles, text, words or names.
  Turning it off clears the local ID. The service keeps 90 days of activity and expires the
  installation record after 90 days without a report. Restoring a backup cannot turn this on.

The [privacy policy](PRIVACY.md) has the details and the contact for questions.

## Development

You need Xcode and Rust 1.85 or newer. The rules shared with the Android app live in
[Seiun Core](https://github.com/MKLOL/Seiun-Core), which is included as a submodule.

1. Clone with `--recurse-submodules`, or run `git submodule update --init` after cloning.
2. Run `rustup target add aarch64-apple-ios aarch64-apple-ios-sim` on Apple Silicon. For Intel
   simulators, add `x86_64-apple-ios`.
3. Run `bash tools/prepare-hoshi-core.sh` to fetch the locked Rust dependencies.
4. Open `Hoshi Reader.xcodeproj` in Xcode, or run `./install.sh` to build the app and install it on
   your connected devices.

Xcode builds the shared study library for the selected destination. To adopt a tested change to it,
update the submodule revision and run step 3 again.

The iPhone and iPad target compiles Book Sync directly from
`Dependencies/SuiStudyCore/apple/BookSync/`. Core handles authenticated requests, rate limits,
resumable transfers, split archives and statistics exchange. The app connects Core to the Keychain
and background session lifecycle, and installs the verified files. Run `swift test` inside the
submodule for the shared Swift checks. The app's `tools/test_ios_parity.py` exercises the real HTTP
client with a local test server and a disposable simulator. It uses the versions in
`Package.resolved` and the latest installed compatible iOS runtime by default. To reproduce
a result on a specific runtime, set `HOSHI_IOS_RUNTIME` to its exact version, such as `27.0`.

The welcome recording and video are [not part of the repository](docs/SAMPLE_MEDIA.md). The app builds
and runs without them.

### Run checks on an iPhone

Use a paired development phone with an installed Japanese speech model and a local development
signing profile. Keep it unlocked during the run. Use disposable footage with audio, at least
15 seconds per clip, starting with an MP4. To exercise track switching include a dual-audio file.

```sh
python3 tools/test_iphone.py --device <UDID> --clips movie.mp4 two-audio-tracks.mkv
```

The runner creates a separate Seiun QA app without iCloud entitlements. It refuses to replace
an existing QA installation, copies only the named files and removes its app after testing.
Video tests check displayed frames and decoded audio buffers with sound output disabled.
Card tests exercise draft creation and simulate returning from Anki without changing a deck.
The run fails if any required test is missing or skipped. See `build/DD-phone-checks/device-checks.log`
for the XCTest results.

## Credits

Seiun is a fork of Hoshi Reader by **Manhhao**. The book
reader, popup dictionary, audiobooks and much of the app's design come from there. Thank you. Some
features follow Hoshi Reader Android by
**HuangAntimony**.

The screenshots show works by other people that may be shared. See
[their authors and licenses](Pictures/readme/CREDITS.md).

### Libraries

| Name | License |
| :--- | :--- |
| hoshidicts by Manhhao | GPLv3 |
| [EPUBKit](https://github.com/witekbobrowski/EPUBKit) | MIT |
| [SwiftUI Introspect](https://github.com/siteline/swiftui-introspect) | MIT |
| [Textual](https://github.com/gonzalezreal/textual) ([swiftui-math](https://github.com/gonzalezreal/swiftui-math), [swift-concurrency-extras](https://github.com/pointfreeco/swift-concurrency-extras)) | MIT |
| [zstd](https://github.com/facebook/zstd) | BSD-3 |
| [VLCKit](https://code.videolan.org/videolan/VLCKit) | LGPLv2.1 |

### Attribution

| Name | Used for | License |
| :--- | :--- | :--- |
| [Ankiconnect Android](https://github.com/KamWithK/AnkiconnectAndroid) | Local audio | GPLv3 |
| [Yomitan](https://github.com/yomidevs/yomitan) | Parts of the popup dictionary | GPLv3 |
| [ッツ Ebook Reader](https://github.com/ttu-ttu/ebook-reader) | Statistics | BSD-3 |
| [mokuro](https://github.com/kha-white/mokuro) | The manga text format | GPLv3 |
| [JMdict](https://www.edrdg.org/wiki/index.php/JMdict-EDICT_Dictionary_Project) © Electronic Dictionary Research and Development Group | English definitions in [Yomitan format](https://github.com/yomidevs/jmdict-yomitan) | [CC BY-SA 4.0 and EDRDG attribution](https://www.edrdg.org/edrdg/licence.html) |
| [Jiten frequency lists](https://jiten.moe/frequency-dictionaries) | Recommended frequency dictionary | CC BY-SA 4.0 |

## License

Distributed under the **GNU General Public License v3.0**. See [LICENSE](LICENSE).
