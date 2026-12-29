"""Create silent podcast fixtures for PodcastFilesUITests on a disposable iPad simulator."""
import json
import pathlib
import subprocess
import sys
import wave


def seed(udid):
    groups = subprocess.check_output(
        ["xcrun", "simctl", "get_app_container", udid, "com.apple.DocumentsApp", "groups"],
        text=True,
    )
    paths = dict(line.split("\t", 1) for line in groups.splitlines() if "\t" in line)
    folder = pathlib.Path(paths["group.com.apple.FileProvider.LocalStorage"]) / "File Provider Storage" / "Seiun Tests"
    folder.mkdir(parents=True, exist_ok=False)
    with wave.open(str(folder / "01 Sky.wav"), "wb") as audio:
        audio.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
        audio.writeframes(bytes(10 * 16000 * 2))
    (folder / "01 Sky.srt").write_text(
        "1\n00:00:00,000 --> 00:00:07,000\n空が青いです。\n\n"
        "2\n00:00:07,000 --> 00:00:10,000\n鳥が飛びます。\n", encoding="utf-8"
    )
    (folder / "02 River.vtt").write_text(
        "WEBVTT\n\n00:00:00.000 --> 00:00:03.000\n川の音が聞こえます。\n", encoding="utf-8"
    )
    document = {
        "episode": "a" * 64, "duration": 10, "version": 1,
        "lines": [{
            "start": 0, "end": 3, "text": "今日は晴れです。", "english": "It is sunny today.",
            "readings": [{"offset": 0, "surface": "今日", "reading": "きょう"}],
        }],
    }
    (folder / "04 Replace.json").write_text(json.dumps(document), encoding="utf-8")
    (folder / "05 Invalid.srt").write_text("This is not a timed subtitle.\n", encoding="utf-8")


if __name__ == "__main__":
    seed(sys.argv[1])
