#!/usr/bin/env python3
r"""Check the actual audio attached to cards against the selected movie track.

Requires Python 3, NumPy and FFmpeg with libopus and libmp3lame. Stage five authorized, non-silent
16–18 second test videos named as in CLIPS, with two AAC tracks in 02-dual.mkv.
Use a fresh temporary directory outside the repository, e.g.

    out=$(mktemp -d)
    python3 tools/test_video_audio_timing.py prepare /path/to/clips "$out"
    TEST_RUNNER_SEIUN_AUDIO_RESULTS="$out/results" xcodebuild test <simulator options> \
        -only-testing:HoshiReaderTests/LocalVideoInteractionTests/testMeasureSentenceTiming
    python3 tools/test_video_audio_timing.py score "$out"

XCTest decodes each exported M4A through AVAudioFile. Measure those WAV samples,
so encoder priming and packet padding aren't mistaken for audible timing errors.
"""
import argparse
from functools import lru_cache
import math
from pathlib import Path
import subprocess

import numpy as np

CLIPS = ("01-h264.mp4", "02-dual.mkv", "03-camera.mov", "04-hevc.mp4", "05-vp9.mkv")
FFMPEG = ["ffmpeg", "-v", "error", "-nostdin", "-n"]
RATE = 8000
MAX_SHIFT_MS, MAX_DURATION_MS, MIN_CORRELATION = 10, 30, 0.85


def prepare(clips, out):
    sources = [clips / name for name in CLIPS]
    for path in sources:
        if not path.is_file():
            raise SystemExit(f"Missing video {path}")
    if any(c in str(clips) + str(out) for c in "\r\n\t"):
        raise SystemExit("Paths must fit in a TSV field")
    out.mkdir(mode=0o700, exist_ok=True)
    if any(out.iterdir()):
        raise SystemExit("Use an empty directory for each run")

    # Distinct seeded noise makes a wrong language, repeated block or wrong seek
    # measurable. Keep the actual video keyframes rather than testing audio alone.
    def fixture(name, seconds, tracks, delay=0, channels=None, seed=3456, trim_end=0):
        path = out / name
        video = ["-t", str(seconds)] if channels else ["-stream_loop", "-1"]
        args = [*FFMPEG, *video, "-i", sources[0]]
        for i, (rate, _) in enumerate(tracks):
            amplitude = 0.25 if channels else 0.45
            duration = (seconds if channels else seconds - delay) - trim_end
            noise = f"anoisesrc=s={seed + i}:a={amplitude}:r={rate}:d={duration},highpass=f=160,lowpass=f=2400"
            args += ["-itsoffset", str(delay), "-f", "lavfi", "-i", noise]
        args += ["-map", "0:v:0", "-c:v", "copy"]
        for i, (rate, codec) in enumerate(tracks):
            args += ["-map", f"{i + 1}:a", f"-c:a:{i}", codec]
            if channels:
                args += ["-ar", str(rate), "-ac", str(channels)]
            else:
                language = ("eng", "jpn")[i]
                args += [f"-b:a:{i}", "128k", f"-metadata:s:a:{i}", f"language={language}"]
        if not channels:
            args += ["-t", str(seconds)]
        subprocess.run([*args, path], check=True, timeout=90)
        return path

    multi = fixture("multi.mkv", 132, [(48000, "aac"), (44100, "aac")])
    native = fixture("multi.mp4", 16, [(44100, "aac"), (48000, "aac")])
    opus = fixture("opus.mkv", 33, [(48000, "libopus")])
    delayed = fixture("offset.mp4", 16, [(48000, "aac")], delay=0.4)
    cases = []
    for src in sources:
        cases += [(src.stem + "-middle", src, 0, 5.321, 8.567),
                  (src.stem + "-late", src, 0, 12.908, 15.987)]
    cases.append(("02-dual-other", sources[1], 1, 5.321, 8.567))
    for i, rate in enumerate((48000, 44100)):
        cases += [(f"mkv{rate}-intro", multi, i, 0, 2.241),
                  (f"mkv{rate}-early", multi, i, 0.143, 2.348),
                  (f"mkv{rate}-long", multi, i, 63.881, 90.031),
                  (f"mkv{rate}-end", multi, i, 128.369, 131.983),
                  (f"mp4sel{i}", native, i, 4.011, 7.25)]
    cases += [("opus-intro", opus, 0, 0, 2.516), ("opus-late", opus, 0, 28.821, 32.013),
              ("offset-intro", delayed, 0, 0, 2.408), ("offset-middle", delayed, 0, 5.951, 9.847)]
    codecs = [("ac3", 48000, 2), ("eac3", 48000, 2), ("flac", 48000, 2),
              ("flac", 96000, 6), ("flac", 192000, 2), ("pcm_s16le", 44100, 2), ("aac", 44100, 2)]
    for i, (codec, rate, channels) in enumerate(codecs):
        stem = f"{codec}{rate}x{channels}"
        src = fixture(stem + ".mkv", 8, [(rate, codec)], delay=0.022 if codec == "aac" else 0,
                      channels=channels, seed=8712 + i)
        for start in ((0, 0.01, 0.5, 3.271) if codec == "aac" else (0.5, 3.271)):
            cases.append((f"{stem}-{int(start * 1000)}", src, 0, start, round(start + 2.42, 3)))
    # A common 4,608-sample FLAC block spans 96 ms at 48 kHz. Losing one
    # on the first line is enough to reject the whole clip as incomplete.
    large = out / "flac-large.mkv"
    subprocess.run([*FFMPEG, "-i", out / "flac48000x2.mkv", "-c:v", "copy", "-c:a", "flac",
                    "-frame_size", "4608", large], check=True, timeout=90)
    for start, end in ((0, 2.5), (0.5, 3), (3.271, 6.1), (5.2, 7.999)):
        cases.append((f"flac-large-{int(start*1000)}", large, 0, start, end))
    # MPEG audio uses different packet sizes and codec tags across containers.
    for name, codec, rate in [("mp3.avi", "libmp3lame", 48000), ("mp3.mkv", "libmp3lame", 8000),
                              ("mp2.mkv", "mp2", 24000)]:
        path = fixture(name, 8, [(rate, codec)])
        for start in (0, 3.271):
            cases.append((f"{name}-{int(start * 1000)}", path, 0, start, round(start + 2.42, 3)))
    late = fixture("late.mkv", 8, [(48000, "aac")], delay=0.28)
    short = fixture("short.mkv", 8, [(48000, "aac")], trim_end=0.2)
    cases += [("mkv-delayed-intro", late, 0, 0, 2.3), ("mkv-delayed-early", late, 0, 0.099, 2.404),
              ("mkv-short", short, 0, 5.2, 7.99), ("mkv-minute", multi, 0, 4.001, 64.001)]
    with (out / "manifest.tsv").open("x", encoding="utf-8") as manifest:
        for row in cases:
            print(*row, sep="\t", file=manifest)
    print(f"Prepared {len(cases)} cases. Set TEST_RUNNER_SEIUN_AUDIO_RESULTS={out / 'results'}")


@lru_cache(maxsize=6)
def decode(path, track):
    # Decode from the beginning with the media clock intact, including any
    # initial silence. Ignore sub-2ms jitter from Matroska's millisecond ticks.
    filters = f"aresample={RATE}:first_pts=0:async=1:min_hard_comp=.002,highpass=f=100,lowpass=f=720,lowpass=f=720"
    pcm = subprocess.check_output([*FFMPEG, "-copyts", "-i", path, "-map", f"0:a:{track}",
                                   "-ac", "1", "-af", filters, "-f", "f32le", "-"], timeout=30)
    return np.frombuffer(pcm, dtype="<f4").astype(np.float64)


def measure(reference, audio, start, offset):
    # Search half a second either side. Larger misses, silent output or the
    # wrong language fail the correlation threshold even when duration matches.
    expected = round(start * RATE) + offset
    left = max(0, expected - RATE // 2)
    size = round(0.32 * RATE)
    region = reference[left:expected + size + RATE // 2]
    part = audio[offset:offset + size]
    if len(region) < size or len(part) < size:
        raise ValueError("Missing samples")
    part = part - part.mean()
    squares = np.r_[0, np.cumsum(region**2)]
    norms = np.sqrt(np.maximum((part @ part) * (squares[size:] - squares[:-size]), 1e-18))
    scores = np.correlate(region, part, mode="valid") / norms
    peak = int(scores.argmax())
    return (peak + left - expected) * 1000 / RATE, scores[peak]


def score(out):
    rows = (out / "manifest.tsv").read_text(encoding="utf-8").splitlines()
    if len(rows) != 55:
        raise SystemExit("Incomplete timing manifest")
    passed = windows = 0
    for line in rows:
        name, path, track, start, end = line.split("\t")
        duration = float(end) - float(start)
        try:
            source = decode(Path(path), int(track))
            audio = decode(out / "results" / f"{name}.wav", 0)
            error = len(audio) * 1000 / RATE - duration * 1000
            # Measure only the audible part. The duration check still covers
            # the optional silence before the first or after the final sample.
            delayed = name == "offset-intro" or name.startswith("mkv-delayed-")
            first = round((0.44 if delayed else 0.055) * RATE)
            last = min(len(audio), round(duration * RATE)) - round((0.65 if name == "mkv-short" else 0.38) * RATE)
            if last <= first:
                raise ValueError("Clip too short")
            offsets = np.linspace(first, last, max(3, min(8, math.ceil(duration / 1.2))), dtype=int)
            shifts, correlations = zip(*(measure(source, audio, float(start), i) for i in offsets))
            peak = max(map(abs, shifts))
            minimum = min(correlations)
            ok = peak <= MAX_SHIFT_MS and abs(error) <= MAX_DURATION_MS and minimum >= MIN_CORRELATION
            windows += len(offsets)
            if ok:
                passed += 1
            print(f"{name:20} {'PASS' if ok else 'FAIL'}  max shift {peak:7.3f} ms  "
                  f"duration error {error:+7.3f} ms  min correlation {minimum:.4f}")
        except (ValueError, subprocess.SubprocessError) as exc:
            print(f"{name} FAIL {exc}")
    print(f"{passed}/{len(rows)} passed across {windows} windows")
    return int(passed != len(rows))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="action", required=True)
    create = commands.add_parser("prepare")
    create.add_argument("clips", type=Path)
    create.add_argument("out", type=Path)
    commands.add_parser("score").add_argument("out", type=Path)
    args = parser.parse_args()
    if args.action == "prepare":
        prepare(args.clips.resolve(), args.out.resolve())
    else:
        raise SystemExit(score(args.out.resolve()))
