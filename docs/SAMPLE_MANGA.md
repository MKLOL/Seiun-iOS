# Seiun Welcome

Choose **Read sample manga** in the tutorial. The three pages use horizontal Japanese on plain white panels. Read the middle row of page 2 from left to right, starting with Narwhy. The small glossary installs locally. To try the glossary alone, choose **Continue without downloading** on the dictionary screen.

1. Tap Pandica’s speech bubble on page 1 and tap either character of 単語. The printed example is an iOS dictionary card. To use the real + button, first choose an Anki deck and note type.
2. Swipe right. On page 2, reveal Narwhy’s settings bubble, then try the bottom bubble and tap **EN** for Manatoto’s English translation.
3. On the last page, all three characters say goodbye. Open the book from the shelf to resume reading, or replay the tutorial to start on the first page.

## Text and lesson controls

The pictures include printed ruby. Revealed text normally follows the reader’s settings. Two blocks have special behavior in [FirstLaunchSetup.swift](../Features/Setup/FirstLaunchSetup.swift). Block IDs count from zero in the original Mokuro file, even in a spread.

| Block | Behavior |
| --- | --- |
| `p1b1` | Show readings even when manga furigana is off. |
| `p1b3` | Show **EN** and open the bundled translation and grammar note locally. No provider or account is needed. |

Only the tutorial installer registers a book. The reader verifies the local ID, text layer and all three page images. An ordinary copy imported first stays untouched. Replaying the tutorial reuses the verified copy. No lesson changes the reader’s saved preferences.

## Updating the book

Keep the SeiunWelcome archive, SeiunWelcomeGlossary dictionary and SeiunWelcomePreview crop in Assets.xcassets together. The welcome art uses Narwhy, Pandica and Manatoto from the artist’s Procreate drawings. Python and Pillow compose the pages and write the tappable text layer directly. The screenshot in the first two pages comes from the iOS popup with a test deck.

Check the printed examples against the glossary and the lesson text against the final block of page 2. Run FirstLaunchSetupTests, the two testWelcomeManga cases in MangaReadabilityParityTests, the interior tap test in DictionaryRankingParityTests and the first-launch tutorial in BookshelfNavigationUITests.
