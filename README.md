<div align="center">

# Seiun – Japanese Immersion

![Language](https://img.shields.io/github/languages/top/Manhhao/Hoshi-Reader)
![Platform](https://img.shields.io/badge/platform-iOS-lightgrey)
![License](https://img.shields.io/github/license/Manhhao/Hoshi-Reader)

Seiun (星雲, Japanese for “nebula”) lets you read manga and EPUBs, listen to podcasts, and watch videos in Japanese. Its welcome screen offers JMdict English definitions and Jiten word frequencies for offline lookup. The included three-page comic, *The Bookmark Cat*, teaches bubble selection, copying, word lookup and importing Mokuro manga. Add a folder, ZIP, CBZ or supported mokuro.moe link. Paste the complete reader link to include its matching text file when the catalogue supplies one. With scans alone you can opt into Japanese recognition on device. The sample and its glossary work offline.

Select a video, Japanese subtitle file and matching `.translated.srt` together to play and look up words offline. Video → Book Sync transfers the episode and both subtitle tracks together. On iOS 26 or later, recordings and videos can use Apple’s Japanese speech recognizer with your permission. See the [video guide](docs/IOS_VIDEO.md), [sample manga controls](docs/SAMPLE_MANGA.md) and [audio and video samples](docs/SAMPLE_MEDIA.md).

The iOS app is based on [Hoshi Reader](https://github.com/Manhhao/Hoshi-Reader). See the [App Store checklist](docs/APP_STORE_CHECKLIST.md) for the release scope and remaining signing and submission work.

## Features

<div align="left">

- **Vertical** (縦書き) and horizontal (横書き) text
- Yomitan-like pop-up dictionary with **deinflection support**
- Support for **all** Yomitan term, frequency and pitch dictionaries
- **Audio support** for Yomitan online and **local audio** sources made for Ankiconnect Android
- **AnkiMobile integration** with one-click mining
- Support for all core handlebars used by [Lapis](https://github.com/donkuri/lapis)
- **Japanese Podcasts** with on-device transcription (iOS 26+), clickable furigana transcripts, background playback, and optional iCloud or library backup ([how it works](docs/IOS_PODCASTS.md))
- **Video** with tappable Japanese subtitles, for your own files ([how it works](docs/IOS_VIDEO.md))
- **Optional iCloud reading statistics**
- **Reading statistics**
- Dictionary search
- Bookshelves
- Custom themes, fonts and css

</div>
</div>

## Development

1. Clone with `--recurse-submodules`, or run `git submodule update --init` after cloning.
2. Install Rust 1.85 or newer. Run `rustup target add aarch64-apple-ios aarch64-apple-ios-sim` on Apple Silicon. For Intel simulators, add `x86_64-apple-ios`.
3. Run `bash tools/prepare-hoshi-core.sh` to fetch the locked Rust dependencies.
4. Open `Hoshi Reader.xcodeproj` in Xcode.

The SuiStudyCore submodule pins the shared study library, which Xcode builds for the
selected destination. To adopt a tested shared-core change, update the submodule
revision and run step 3 again.

## Contributing

If you're planning on contributing a feature or significant change, please open an issue or message me on Discord first. I can't guarantee I'll accept every PR or feature, as I try to keep the project aligned with my own ideas.

## Libraries

| Name | License |
| :--- | :--- |
| [hoshidicts](https://github.com/Manhhao/hoshidicts) | GPLv3 |
| [EPUBKit](https://github.com/witekbobrowski/EPUBKit) | MIT |
| [SwiftUI Introspect](https://github.com/siteline/swiftui-introspect) | MIT |
| [Textual](https://github.com/gonzalezreal/textual) ([swiftui-math](https://github.com/gonzalezreal/swiftui-math), [swift-concurrency-extras](https://github.com/pointfreeco/swift-concurrency-extras)) | MIT |
| [VLCKit](https://code.videolan.org/videolan/VLCKit) | LGPLv2.1 |

## Attribution

| Name | Description | License |
| :--- | :--- | :--- |
| [Ankiconnect Android](https://github.com/KamWithK/AnkiconnectAndroid) | Local Audio implementation | GPLv3 |
| [Yomitan](https://github.com/yomidevs/yomitan) | Various code from pop-up dictionary | GPLv3 |
| [ッツ Ebook Reader](https://github.com/ttu-ttu/ebook-reader) | Statistics | BSD-3 |
| [JMdict](https://www.edrdg.org/wiki/index.php/JMdict-EDICT_Dictionary_Project) © Electronic Dictionary Research and Development Group | English definitions in [Yomitan format](https://github.com/yomidevs/jmdict-yomitan) | [CC BY-SA 4.0 and EDRDG attribution](https://www.edrdg.org/edrdg/licence.html) |
| [Jiten frequency lists](https://jiten.moe/frequency-dictionaries) | Recommended frequency dictionary | CC BY-SA 4.0 |

## Issues

Report fork-specific issues to the Seiun maintainer.

## Special Thanks

* **[TheMoeWay](https://learnjapanese.moe/)** - Enabling me to start learning real Japanese through immersion.
* **[Yomitan](https://github.com/yomidevs/yomitan)** - For serving as an invaluable tool and the primary inspiration for the pop-up dictionary.
* **[Ankiconnect Android](https://github.com/KamWithK/AnkiconnectAndroid)** - For providing a great mining experience on Android, which this project aims to replicate.
* **[ッツ Ebook Reader](https://github.com/ttu-ttu/ebook-reader)** - Inspiring the core reading experience.
* **[星街すいせい (Hoshimachi Suisei)](https://www.youtube.com/@HoshimachiSuisei)** - For being my motivation behind learning Japanese and giving the project a name (星読み).

## License

Distributed under the GNU General Public License v3.0. See [LICENSE](LICENSE) for more information.
