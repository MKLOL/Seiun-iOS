#!/usr/bin/env python3
"""Preflight Japanese SRTs and prepare reviewed, synchronized fragmentation repairs.

No input is overwritten. Review scan findings, then explicitly select each group
and the translation to retain with --merge 61,62,63:61. Output cue numbering follows
Seiun's start/end ordering, including when an extended cue moves past another one.
"""
import argparse
from dataclasses import dataclass, replace
import hashlib
import json
from pathlib import Path
import re
import sys


@dataclass(frozen=True)
class Cue:
    number: int
    start: int
    end: int
    body: str


def timestamp(ms):
    return f"{ms // 3600000:02}:{ms // 60000 % 60:02}:{ms // 1000 % 60:02},{ms % 1000:03}"


def parse(data):
    text = data.decode("utf-8-sig").replace("\r\n", "\n").replace("\r", "\n").strip()
    if not text:
        raise ValueError("Empty SRT")
    cues, seen = [], set()
    for block in re.split(r"\n(?:[ \t]*\n)+", text):
        lines = block.splitlines()
        if len(lines) < 3 or not re.fullmatch(r"[1-9]\d*", lines[0]):
            raise ValueError("Each block needs a positive cue number, timestamps and text")
        number = int(lines[0])
        if number in seen:
            raise ValueError(f"Duplicate cue number {number}")
        seen.add(number)
        match = re.fullmatch(r"(\d{2,}):([0-5]\d):([0-5]\d),(\d{3}) --> (\d{2,}):([0-5]\d):([0-5]\d),(\d{3})", lines[1])
        if not match:
            raise ValueError(f"Malformed timestamps at cue {number}")
        values = list(map(int, match.groups()))
        start, end = (sum(v * m for v, m in zip(values[i:i+4], (3600000, 60000, 1000, 1))) for i in (0, 4))
        body = "\n".join(lines[2:]).strip()
        if end <= start or end >= 36_000_000_000 or not body or "-->" in body or "```" in body:
            raise ValueError(f"Invalid duration or body at cue {number}")
        cues.append(Cue(number, start, end, body))
    return cues


def source_cues(data):
    cues = parse(data)
    if [c.number for c in cues] != list(range(1, len(cues) + 1)):
        raise ValueError("Japanese cue numbers must be consecutive starting at 1; export a template with seiun-srt.sh")
    if cues != sorted(cues, key=lambda c: (c.start, c.end)):
        raise ValueError("Japanese cues must follow Seiun's start/end order; export a template with seiun-srt.sh")
    return cues


def paired_translations(data, source):
    translations = parse(data)
    lookup = {c.number: c for c in source}
    for c in translations:
        original = lookup.get(c.number)
        if original is None or (c.start, c.end) != (original.start, original.end):
            raise ValueError(f"Translation cue {c.number} does not match the Japanese track")
    return {c.number: c for c in translations}


def fragments(cues):
    """Exact-text continuous runs, even with another speaker interleaved.

    Never bridge a positive gap or treat different dialogue as a duplicate.
    Findings require review: touching repetitions can also be intentional.
    """
    runs, latest = [], {}
    for c in cues:
        run = latest.get(c.body)
        if run is not None and c.start <= max(x.end for x in run):
            run.append(c)
        else:
            run = [c]
            runs.append(run)
            latest[c.body] = run
    return [run for run in runs if len(run) > 1]


def render(cues):
    return "\n\n".join(f"{c.number}\n{timestamp(c.start)} --> {timestamp(c.end)}\n{c.body}" for c in cues) + "\n"


def repair(source, translations, selections):
    candidates = {tuple(c.number for c in run): run for run in fragments(source)}
    removed, replacements, retained = set(), {}, {}
    for numbers, keep in selections:
        numbers = tuple(numbers)
        if numbers not in candidates or keep not in numbers or removed.intersection(numbers):
            raise ValueError(f"Not a unique complete fragmentation group: {numbers}:{keep}")
        if translations is not None and keep not in translations:
            raise ValueError(f"Selected translation {keep} is missing")
        run = candidates[numbers]
        first = run[0].number
        replacements[first] = replace(run[0], start=min(c.start for c in run), end=max(c.end for c in run))
        removed.update(numbers)
        retained[first] = keep
    output = sorted((replacements.get(c.number, c) for c in source if c.number not in removed or c.number in replacements), key=lambda c: (c.start, c.end, c.number))
    ja, en, mapping = [], [], []
    for number, cue in enumerate(output, 1):
        old = cue.number
        ja.append(replace(cue, number=number))
        keep = retained.get(old, old)
        if translations is not None and keep in translations:
            en.append(replace(translations[keep], number=number, start=cue.start, end=cue.end))
        originals = next((list(ns) for ns, _ in selections if ns[0] == old), [old])
        mapping.append({"new": number, "original": originals, "translation_from": keep})
    # Prove the visible Japanese text set at every original boundary is unchanged.
    boundaries = sorted({t for c in source + ja for t in (c.start, c.end)})
    for t in boundaries:
        before = {c.body for c in source if c.start <= t < c.end}
        after = {c.body for c in ja if c.start <= t < c.end}
        if before != after:
            raise ValueError(f"Repair changed displayed Japanese at {timestamp(t)}")
    source_cues(render(ja).encode())
    if translations is not None:
        paired_translations(render(en).encode(), ja)
    return ja, en, mapping


def matching_source(translation):
    stem = translation.name[:-len(".translated.srt")]
    # Release names often contain []: they are literal filenames, not glob patterns.
    candidates = [p for p in translation.parent.iterdir() if p.name.startswith(stem + ".") and p.suffix == ".srt" and p != translation]
    preferred = [p for p in candidates if re.search(r"\.(?:ja(?:-SYNCED)?|japanese)\.srt$", p.name, re.I)]
    if len(preferred) == 1:
        return preferred[0]
    if len(candidates) == 1:
        return candidates[0]
    matching = []
    for candidate in preferred:
        try:
            paired_translations(translation.read_bytes(), source_cues(candidate.read_bytes()))
            matching.append(candidate)
        except (ValueError, UnicodeError):
            pass
    if len(matching) == 1:
        return matching[0]
    raise ValueError(f"No unambiguous Japanese SRT beside {translation}")


def inspect(path, translation=None):
    cues = source_cues(path.read_bytes())
    imported = paired_translations(translation.read_bytes(), cues) if translation else None
    groups = [{"cues": [c.number for c in run], "text": run[0].body,
               "start": timestamp(min(c.start for c in run)), "end": timestamp(max(c.end for c in run)),
               "translations_differ": len({imported[c.number].body for c in run if c.number in imported}) > 1 if imported is not None else None}
              for run in fragments(cues)]
    return {"source": str(path), "translation": str(translation) if translation else None,
            "cue_count": len(cues), "translation_count": len(imported) if imported is not None else None,
            "fragments": groups, "very_short_cues": [c.number for c in cues if c.end-c.start < 100]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    scan = sub.add_parser("scan", help="Check delivered pairs recursively; nonzero exit requires review")
    scan.add_argument("paths", nargs="+", type=Path)
    scan.add_argument("--report", type=Path)
    prepare = sub.add_parser("repair", help="Write a reviewed pair to a NEW output directory; never overwrite inputs")
    prepare.add_argument("source", type=Path)
    prepare.add_argument("--translations", type=Path)
    prepare.add_argument("--merge", action="append", required=True, help="Original cue numbers and retained translation, e.g. 61,62,63:61")
    prepare.add_argument("--output-dir", type=Path, required=True)
    args = parser.parse_args()
    if args.command == "scan":
        reports, found = [], set()
        for path in args.paths:
            if not path.exists():
                reports.append({"path": str(path), "error": "Path does not exist"})
                continue
            files = sorted(path.rglob("*.translated.srt")) if path.is_dir() else [path]
            if not files:
                reports.append({"path": str(path), "error": "No translated SRT pairs found"})
            for file in files:
                if file.name.startswith("._") or file.resolve() in found:
                    continue
                found.add(file.resolve())
                try:
                    translation = file if file.name.endswith(".translated.srt") else None
                    source = matching_source(file) if translation else file
                    reports.append(inspect(source, translation))
                except (ValueError, OSError, UnicodeError) as error:
                    reports.append({"path": str(file), "error": str(error)})
        result = {"files": reports, "fragment_groups": sum(len(r.get("fragments", [])) for r in reports),
                  "short_cues": sum(len(r.get("very_short_cues", [])) for r in reports),
                  "errors": sum("error" in r for r in reports)}
        data = json.dumps(result, ensure_ascii=False, indent=2) + "\n"
        if args.report:
            args.report.write_text(data)
        else:
            print(data, end="")
        print(f"Checked {len(reports)} files: {result['fragment_groups']} fragment groups, {result['short_cues']} cues under 100 ms, {result['errors']} errors", file=sys.stderr)
        return int(bool(result["fragment_groups"] or result["short_cues"] or result["errors"]))
    if args.translations and args.translations.name == args.source.name:
        raise ValueError("Japanese and translated outputs must have different filenames")
    source_data = args.source.read_bytes()
    source = source_cues(source_data)
    translation_data = args.translations.read_bytes() if args.translations else None
    translations = paired_translations(translation_data, source) if translation_data is not None else None
    selections = []
    for specification in args.merge:
        numbers, keep = specification.split(":")
        selections.append((tuple(map(int, numbers.split(","))), int(keep)))
    ja, en, mapping = repair(source, translations, selections)
    receipt = {"source": str(args.source.resolve()), "source_sha256": hashlib.sha256(source_data).hexdigest(),
               "translation": str(args.translations.resolve()) if args.translations else None,
               "translation_sha256": hashlib.sha256(translation_data).hexdigest() if translation_data is not None else None,
               "original_cues": len(source), "repaired_cues": len(ja), "mapping": mapping}
    args.output_dir.mkdir(parents=True, exist_ok=False)
    (args.output_dir / args.source.name).write_text(render(ja), encoding="utf-8")
    if args.translations:
        (args.output_dir / args.translations.name).write_text(render(en), encoding="utf-8")
    (args.output_dir / "repair.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print(f"Prepared {len(source)} → {len(ja)} cues in {args.output_dir}; replace/reimport BOTH subtitle files together.")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, OSError, UnicodeError) as error:
        sys.exit(str(error))
