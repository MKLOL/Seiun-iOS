# Translated subtitles

Seiun for Android and iOS reads translations from a separate UTF-8 SRT. Japanese stays in its own subtitle file, and **Show translation** beside a line opens the matching text. This folder holds the tools to prepare such a file on a Mac.

## Workflow

1. Check the Japanese file: `python3 tools/subtitles/check-subtitles.py scan episode.ja.srt`.
2. Write the template the translation starts from: `tools/subtitles/seiun-srt.sh export episode.ja.srt work/episode`. This also turns an ASS or WebVTT file into a correctly numbered SRT. It needs Xcode and Rust.
3. Translate `work/episode.srt`, by hand or with the prompt below, and save the result as `<video name>.translated.srt`.
4. Check the result with the app's own import code: `tools/subtitles/seiun-srt.sh validate episode.ja.srt "Episode 07.translated.srt"`. It asks for every line, each with one word table. The apps also take partial files and plain translations.
5. In the app, add the video, the Japanese file and the translation together. For a video that is already there, use **Import translated SRT…** on iPhone and iPad or **Add translated SRT** on Android.

The complete video name must come before `.translated`. `Movie - 2.translated.srt` belongs only to `Movie - 2`, even if `Movie` is in the library too. Never add a translation as the Japanese file.

## Exact format

```srt
1
00:00:01,100 --> 00:00:04,200
Hello.
Note: a casual greeting.

2
00:00:08,000 --> 00:00:09,001
The weather is lovely today.
```

- Keep every included **cue number and timing line exactly as exported**. Cue numbers are 1-based indices in that Japanese track. Timings use `HH:MM:SS,mmm --> HH:MM:SS,mmm`, including spaces and all three millisecond digits.
- Replace only the text under each timing line. The first line should be a natural translation. Optional vocabulary/grammar notes go on subsequent nonempty lines in the same block. A Markdown pipe table is rendered as a real grid — the recommended word-by-word layout is
  ```
  | Word | Reading | Romaji | Meaning |
  |---|---|---|---|
  | 名探偵 | めいたんてい | meitantei | great detective |
  ```
  (one row per word, no blank line before or after the table); any other layout such as `Words:` / `Grammar:` lines or `•` bullets is shown as text. Every block needs some text, so give sound-effect and music cues a short caption such as `(Door chime)` or `♪ (opening theme)` rather than leaving them empty.
- Separate blocks with a blank line. Do not put blank lines inside a block. Do not wrap the file in Markdown fences or add introductory/concluding text.
- A partial file is allowed: omit whole blocks you have not translated, and retain the original numbers of the remaining blocks. Do not renumber chunks. Different cues may share timestamps; their numbers disambiguate them.
- Keep the original timestamps even if you adjust subtitle delay in the player. Do not bake the delay into the translated SRT.
- Use UTF-8. Windows CRLF line endings and a UTF-8 BOM are accepted.
- Duplicate/unknown cue numbers, changed timings, empty translations, and malformed blocks reject the file before any imported line is saved. Fix the file and retry. Reimporting a valid file replaces the previously imported translation for each included cue; omitted cues keep their prior saved translations.
- The import belongs to the exact Japanese subtitle track, identified by its content hash. After changing the Japanese track, export a fresh template and translate against that version.

## Prompt to give an LLM

Copy this prompt and attach the exported template:

> Translate the attached Japanese SRT into natural English for a Japanese learner. Output only a valid UTF-8 SRT file. Preserve each cue number and its entire timestamp line exactly, including spaces and millisecond digits. Preserve all cue blocks and their order. Replace only the Japanese text with an English translation on the first line. Below it, add a word-by-word Markdown table with the columns Word, Reading (furigana), Romaji, and Meaning, then a line starting “Grammar:” with a short note on any tricky grammar, without inserting a blank line inside the block. Use surrounding dialogue for context, but do not add spoilers or invented information. Keep one blank line between blocks. Do not merge or split cues, renumber them, change timings, add Markdown fences, or add any text outside the SRT. If output must be split into chunks, stop at a complete cue boundary and preserve the original numbering in every chunk.

You can import each chunk separately.

## Quality workflow for authoring study translations

For offline study files, use this authoring and review procedure before delivery:

1. **Preflight the Japanese source before translating.** Run `python3 tools/subtitles/check-subtitles.py scan episode.ja.srt`. Review continuous identical-text fragments and cues under 100 ms. Converting overlapping subtitle tracks can split one utterance into several adjacent cues, sometimes only 83–84 ms long. Repair confirmed fragments before exporting the translation template. Keep different speakers' overlapping dialogue and repetitions separated by a gap. Then work on one episode at a time in small batches, reading neighboring cues for context. Preserve speaker labels, sound descriptions, and all source words.
2. Write each table row for its actual use in that sentence: contextual meaning, reading, and inflected form. Do not assemble study tables from generic dictionary definitions and automatic suffix labels. Keep genuine compounds together and explain multiword grammar constructions in the grammar note. Preserve authoritative source ruby; do not guess uncertain name readings.
3. Have an independent reviewer check the first 20–30 entries before extending the draft. Correct recurring problems in the method immediately.
4. Have an independent reviewer read every completed entry against the Japanese, including the full English translation, every table cell, and the grammar note. A pilot or sample does not replace this full review. Check the entire episode for each confirmed recurring error.
5. Fix substantive findings and obtain a fresh full review until no substantive issues remain. Count repeated causes and affected entries separately. Distinguish misleading meanings, readings, word boundaries, and grammar from harmless wording preferences or accepted variants.
6. Validate complete source-word coverage, unchanged cue numbers and timestamps against the **prepared** source, four-column tables, and import through `seiun-srt.sh validate`. Run the preflight again on the completed pair before import or copying to Dropbox/USB. Save the approved translation beside the source only after the language review and file checks pass. Keep review records and source hashes with the working artifacts.

These are authoring requirements, not automatic linguistic guarantees supplied by the importer. The importer validates the SRT contract; language accuracy requires the separate contextual review.

## Pre-import checks and repairing existing pairs

Check a Japanese SRT, a translated sidecar, or every translated pair under a folder:

```sh
python3 tools/subtitles/check-subtitles.py scan /path/to/anime --report build/subtitle-check.json
```

The checker exits nonzero for continuous exact-text repetitions, cues shorter than 100 ms, malformed blocks, missing/ambiguous Japanese sidecars, and translation number/timing mismatches. The JSON report lists original cue numbers and whether their translation bodies differ. Different dialogue sharing a timestamp is allowed. A repetition after any positive gap is preserved. Findings require review: the checker never assumes a short interjection or an intentional repetition should be removed. Directory scans cover delivered `.translated.srt` pairs; pass an untranslated Japanese SRT directly to prepare it for authoring. Partial translation files remain valid.

For a confirmed fragment group, explicitly choose its original cue numbers and the complete translation to retain. For example:

```sh
python3 tools/subtitles/check-subtitles.py repair episode.ja.srt \
  --translations episode.translated.srt \
  --merge 61,62,63:61 --merge 64,65,66:64 \
  --output-dir build/repaired-episode
```

This writes a new Japanese/translation pair and an original-to-new cue map with input hashes. It never overwrites inputs or an existing output directory. Each selected group must be complete, identical in Japanese, and continuous. Review the retained English, table and grammar first, especially notes that refer to a previous duplicate cue. For untranslated sources, omit `--translations`.

The repair retains the entire display interval, preserves other overlapping dialogue, reorders/reindexes both tracks together using Seiun's ordering, and verifies the visible Japanese text at every timing boundary is unchanged. Run the checker and production import validation on the result; keep backups before replacing delivery copies. **Replace and reimport both Japanese and translated SRTs together.** Existing app-owned subtitles do not update merely because the files on Dropbox or USB changed. In an existing movie, replace its Japanese track and then import the matching translations. Old translation hashes/review receipts still describe the old files; retain them as history and record a new repair receipt.

The app's existing import parser checks file structure and cue matching; this preflight is a separate authoring/import preparation tool. It does not silently merge cues inside the player or migrate already imported libraries.
