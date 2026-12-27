# Seiun Welcome

**Seiun Welcome** appears automatically in Books, just as **Welcome to Seiun** appears in Podcasts and Video. Each sample stays deleted if you remove it. Tap the Seiun logo marked **Tutorial** to resume, or choose **Books → + → Seiun Welcome · 3 pages** to restore it or start again at page 1. You can also choose **Read sample manga** during setup.

The automatic installation leaves your current book first in Recent. The bundled manga stays on this device and has its own local bookmark. Importing the same archive through Files creates a separate book that can sync normally.

The three 2880 × 4160 pages use vertical Japanese on white panels, with columns ordered from right to left inside each bubble. Read the middle row of page 2 from left to right, starting with Narwhy. The arrow beside the page count shows which way to swipe. It disappears on the last page and while you’re zoomed in. The small glossary supplements lookups in this comic only. A complete match from an enabled general dictionary takes precedence. To try the glossary alone, choose **Continue without downloading** on the dictionary screen.

1. Tap Pandica’s speech bubble on page 1 and tap either character of 単語. The printed example is an iOS dictionary card. To use the real + button, first choose an Anki deck and note type.
2. Swipe right. On page 2, reveal Narwhy’s settings bubble, then try the bottom bubble and tap **EN** for Manatoto’s English translation.
3. On the last page, all three characters say goodbye. Open the book from the shelf to resume reading, or replay the tutorial to start on the first page.

## Text and lesson controls

When you tap a bubble, its text switches to your usual manga reader font. Only Narwhy’s settings bubble has furigana, both in the artwork and when revealed. The other seven bubbles stay plain even if the reader normally shows furigana. Ordinary imports still follow the reader’s settings. Two blocks have special behavior in [FirstLaunchSetup.swift](../Features/Setup/FirstLaunchSetup.swift). Block IDs count from zero in the original Mokuro file, even in a spread.

| Block | Behavior |
| --- | --- |
| `p1b1` | Show readings even when manga furigana is off. |
| `p1b3` | Show **EN** and open the bundled translation and grammar note locally. No provider or account is needed. |

Only the tutorial installer registers a book. The reader verifies the local ID, text layer and all three page images. An existing, verified sample upgrades in place and keeps its ID and bookmark. Edited, deleted and separately imported copies stay untouched. Replaying the tutorial reuses the verified copy. When you restore a Books backup, a flagged copy with the original images and text can regain the lessons without losing its bookmark. No lesson changes the reader’s saved preferences. If you enable activity sync, the usual reading and lookup events may sync separately as described in the [privacy policy](../PRIVACY.md).

## Updating the book

Keep the SeiunWelcome archive, SeiunWelcomeGlossary dictionary and SeiunWelcomePreview crop in Assets.xcassets together. The welcome art uses Narwhy, Pandica and Manatoto from the artist’s Procreate drawings. Python and Pillow compose the pages and write the tappable text layer directly. The first two pages each use an original iOS screenshot of 単語 cropped and resampled once to match the page scale. Page 1 shows the normal lookup. Page 2 shows the same entry with a local test deck and note type configured. The screenshots include the JMdict entry and Jiten frequency, credited in [Dictionaries](../Pictures/readme/CREDITS.md#dictionaries).

Check the printed examples against the glossary and the lesson text against the final block of page 2. Run FirstLaunchSetupTests, the testWelcomeManga cases in MangaReadabilityParityTests, the interior tap test in DictionaryRankingParityTests and the first-launch tutorial in BookshelfNavigationUITests.
