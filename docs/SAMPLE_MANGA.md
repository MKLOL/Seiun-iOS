# The Bookmark Cat

Choose **Read sample manga** in the tutorial to install the three pages and offline glossary. The sample uses the same page reader, word lookup and reading settings as other books.

## Edit a bubble

Edit `BookmarkCatDemo.bubbles` in [FirstLaunchSetup.swift](../Features/Setup/FirstLaunchSetup.swift) and rebuild. A key like `p1b0` means page 2, first block. Both indices start at zero and refer to the source Mokuro JSON, even in a two-page spread.

| Key | Try it | Setting |
| --- | --- | --- |
| `p0b0` | Reveal 猫 on page 1 | `furigana: true` shows its reading |
| `p1b0` | Look up しおり on page 2 | `furigana: nil, largeDictionary: true` keeps the reader’s furigana choice and enlarges this dictionary card |
| `p2b0` | Read 読もう on page 3 | `furigana: false` hides the reading |

Remove an entry to inherit all reader preferences. The larger card still fits the available space. These overrides never change saved preferences.

The tutorial registers a newly installed copy on this device. The reader checks its book ID, text layer and all three images. A matching title, an imported copy, a changed page or a pre-existing unregistered volume does not enable these settings. To test a fresh install, use an empty simulator library. Run the two `testBookmarkCatDemo` tests in `MangaReadabilityParityTests` after changes.

To revise the Seiun header or the import tip on page 3, edit `tutorialCaptions(page:)` in [MangaPageHtml.swift](../Features/MangaReader/MangaPageHtml.swift). The labels scale with each page in the reader and text-size preview. The shelf uses the center panel of the welcome artwork. Neither change rewrites the bundled pages.
