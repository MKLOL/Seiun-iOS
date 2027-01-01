#!/usr/bin/env python3
"""Read private Seiun bug reports using the developer's existing SSH access."""

import argparse
import base64
import json
import os
from pathlib import Path
import re
import subprocess
import sys


# The SSH command is constant and the local output path never leaves this host.
DATABASE = Path("/var/www/game-app/backend/data/book_sync/book_sync.db")
MAX_VIDEO = 40 * 1024 * 1024
SSH = [
    "ssh", "-T", "-x", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
    "-o", "StrictHostKeyChecking=yes", "dragos-games", "python3", "-I", "-",
]
REMOTE_QUERY = """
import base64
import json
import sqlite3
import sys

db = sqlite3.connect(database + '?mode=ro', uri=True)
db.row_factory = sqlite3.Row
clip = None
if report_id is None:
    result = [dict(row) for row in db.execute('''
        SELECT id, created_at FROM book_sync_bug_reports
        WHERE created_at > datetime('now', '-30 days')
        ORDER BY created_at DESC, id DESC LIMIT 20
    ''')]
else:
    # Support the original screenshot-only database until the server is updated.
    columns = {column['name'] for column in db.execute('PRAGMA table_info(book_sync_bug_reports)')}
    video = 'video' if 'video' in columns else 'NULL'
    row = db.execute(f'''
        SELECT id, created_at, platform, area, version, device, description,
               screenshot IS NOT NULL AS has_screenshot,
               CASE WHEN ? AND length(screenshot) <= 4194304 THEN screenshot END AS image,
               {video} IS NOT NULL AS has_video,
               CASE WHEN ? AND length({video}) <= ? THEN {video} END AS clip
        FROM book_sync_bug_reports
        WHERE id = ? AND created_at > datetime('now', '-30 days')
    ''', (include_image, include_video, max_video, report_id)).fetchone()
    result = None
    if row is not None:
        result = dict(row)
        result['has_screenshot'] = bool(result['has_screenshot'])
        result['has_video'] = bool(result['has_video'])
        image = result.pop('image')
        if image is not None:
            result['jpeg'] = base64.b64encode(image).decode('ascii')
        clip = result.pop('clip')
        if clip is not None:
            result['clip_length'] = len(clip)
db.close()
# Keep large videos out of JSON. The explicit length lets the caller reject
# interrupted transfers before creating a local file.
print(json.dumps(result), flush=True)
if clip is not None:
    sys.stdout.buffer.write(clip)
"""


def lookup(report_id, include_image, include_video=False):
    source = (
        f"database = {DATABASE.as_uri()!r}\n"
        f"report_id = {report_id!r}\n"
        f"include_image = {include_image!r}\n"
        f"include_video = {include_video!r}\n"
        f"max_video = {MAX_VIDEO}\n"
    ) + REMOTE_QUERY
    try:
        reply = subprocess.run(
            SSH, input=source.encode("ascii"), check=True, timeout=120 if include_video else 30,
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        )
        end = reply.stdout.index(b"\n")
        result = json.loads(reply.stdout[:end])
        clip = memoryview(reply.stdout)[end + 1:]
        length = result.pop("clip_length", 0) if isinstance(result, dict) else 0
        if len(clip) != length or length > MAX_VIDEO or (length and not include_video):
            raise ValueError
        if length:
            result["mp4"] = clip
        return result
    except (OSError, ValueError, subprocess.SubprocessError):
        sys.exit("Could not read Seiun reports. Check SSH access and server availability.")


def save_jpeg(path, encoded):
    try:
        data = base64.b64decode(encoded, validate=True)
    except (TypeError, ValueError):
        sys.exit("No valid screenshot available.")
    if (len(data) > 4 * 1024 * 1024
            or not data.startswith(b"\xff\xd8\xff") or not data.endswith(b"\xff\xd9")):
        sys.exit("No valid screenshot available.")
    save_private(path, data)


def save_video(path, data):
    # Only accept the server's MP4 export format. Never open or play a report.
    if not data or len(data) < 16 or data[4:8] != b"ftyp":
        sys.exit("No valid video available.")
    save_private(path, data)


def save_private(path, data):
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        sys.exit("Refusing to overwrite an existing file.")
    except OSError:
        sys.exit("Could not create the attachment file.")
    try:
        with os.fdopen(fd, "wb") as output:
            output.write(data)
    except OSError:
        path.unlink(missing_ok=True)
        sys.exit("Could not save the attachment.")


class Parser(argparse.ArgumentParser):
    def error(self, message):
        # Escape terminal controls even if argparse echoes malformed arguments.
        super().error(json.dumps(message)[1:-1])


def main(argv=None):
    parser = Parser(description=__doc__, allow_abbrev=False)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--recent", action="store_true", help="List the latest 20 IDs and UTC timestamps only.")
    mode.add_argument("id", nargs="?", help="Read a single report by its 16-digit lowercase hexadecimal ID.")
    attachment = parser.add_mutually_exclusive_group()
    attachment.add_argument("--screenshot", type=Path, metavar="FILE.jpg", help="Save the JPEG to a new private file.")
    attachment.add_argument("--video", type=Path, metavar="FILE.mp4", help="Save the MP4 to a new private file.")
    args = parser.parse_args(argv)
    if not args.recent and not re.fullmatch("[0-9a-f]{16}", args.id):
        parser.error("Expected a 16-digit lowercase hexadecimal report ID.")
    if args.screenshot and (args.recent or args.screenshot.suffix.lower() not in {".jpeg", ".jpg"}):
        parser.error("--screenshot requires a report ID and a .jpg or .jpeg output path.")
    if args.video and (args.recent or args.video.suffix.lower() != ".mp4"):
        parser.error("--video requires a report ID and a .mp4 output path.")

    result = lookup(args.id, args.screenshot is not None, args.video is not None)
    if result is None:
        sys.exit("Report not found or expired.")
    if isinstance(result, dict):
        jpeg = result.pop("jpeg", None)
        mp4 = result.pop("mp4", None)
        if args.screenshot:
            save_jpeg(args.screenshot, jpeg)
        if args.video:
            save_video(args.video, mp4)
    # Escape control characters, including C1 and bidirectional overrides.
    print(json.dumps(result, ensure_ascii=True, indent=2))


if __name__ == "__main__":
    main()
