# SPDX-License-Identifier: GPL-3.0-or-later
"""Add a trusted, privately prepared lesson archive to a staged Mac wrapper."""

import hashlib
import json
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path


def check_pack(pack):
    required = {"Course/Start Here.html", "Course/Resources/reader.css",
                "Course/Resources/reader.js", "Course/Resources/search.js",
                "Course/academy.json", "lessons.json"}
    found = {}
    for file in pack.rglob("*"):
        name = file.relative_to(pack).as_posix()
        if file.is_symlink():
            raise ValueError(f"Unexpected symbolic link in lesson archive: {name}")
        if file.is_dir() or name == "manifest.json":
            continue
        if not file.is_file() or not (
            name in required
            or re.fullmatch(r"(video|manga)/[0-9a-f]{64}\.plist", name)
            or re.fullmatch(r"Course/0[123] [^/]+/[^/]+/[^/]+\.html", name)
            or re.fullmatch(r"Course/Resources/media/[^/]+\.(jpg|png|webp|wav|mp3|m4a)", name)
        ):
            raise ValueError(f"Unexpected file in lesson archive: {name}")
        found[name] = hashlib.sha256(file.read_bytes()).hexdigest()
    if found != json.loads((pack / "manifest.json").read_bytes()):
        raise ValueError("Lesson archive is incomplete or has changed")
    if not required <= found.keys():
        raise ValueError("Missing required files in lesson archive")
    pages = json.loads((pack / "Course/academy.json").read_bytes())
    if not isinstance(pages, dict) or not pages or any(
        not re.fullmatch(r"[1-9][0-9]{0,17}", key) or not isinstance(path, str)
        or not path.startswith("01 ") or "Course/" + path not in found
        for key, path in pages.items()
    ):
        raise ValueError("Invalid Academy lesson index")


def run(*args):
    return subprocess.check_output(args)


def embed(stage, pack):
    # Never modify Xcode's product, an iOS archive, or a regular signed iPad build.
    app = stage / "Wrapper/Seiun.app"
    if (stage.name != "Seiun Mac.app" or app.is_symlink() or app.parent.is_symlink()
            or not (stage / "WrappedBundle").is_symlink()
            or (stage / "WrappedBundle").resolve() != app.resolve()
            or plistlib.loads((app / "Info.plist").read_bytes())["CFBundleIdentifier"] != "com.ristache.seiun"
            or b"study-migaku-library" not in (app / "Seiun").read_bytes()):
        raise ValueError("Expected a staged Seiun Mac build")
    run("codesign", "--verify", "--strict", "--deep", app)
    target = app / "SeiunMacGrammar"
    if target.exists() or target.is_symlink():
        raise ValueError("Use a fresh staging directory for each build")
    check_pack(pack)
    entitlements = ("codesign", "--display", "--xml", "--entitlements", "-", app)
    before = plistlib.loads(run(*entitlements))
    with tempfile.TemporaryDirectory() as tmp:
        run("codesign", "--display", "--extract-certificates=" + tmp + "/cert", app)
        # codesign accepts the SHA-1 identifier of the original leaf certificate.
        identity = hashlib.sha1((Path(tmp) / "cert0").read_bytes()).hexdigest()
        run("ditto", "--norsrc", "--noextattr", "--noacl", pack, target)
        run("codesign", "--force", "--sign", identity, "--timestamp=none",
            "--preserve-metadata=identifier,entitlements,requirements,flags,runtime",
            "--generate-entitlement-der", app)
    run("codesign", "--verify", "--strict", "--deep", app)
    if before != plistlib.loads(run(*entitlements)):
        raise ValueError("Signing changed the app entitlements")


if __name__ == "__main__":
    embed(Path(sys.argv[1]), Path(sys.argv[2]))
