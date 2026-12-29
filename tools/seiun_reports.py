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
SSH = [
    "ssh", "-T", "-x", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
    "-o", "StrictHostKeyChecking=yes", "dragos-games", "python3", "-I", "-",
]
REMOTE_QUERY = """
import base64
import json
import sqlite3

db = sqlite3.connect(database + '?mode=ro', uri=True)
db.row_factory = sqlite3.Row
if report_id is None:
    result = [dict(row) for row in db.execute('''
        SELECT id, created_at FROM book_sync_bug_reports
        WHERE created_at > datetime('now', '-30 days')
        ORDER BY created_at DESC, id DESC LIMIT 20
    ''')]
else:
    row = db.execute('''
        SELECT id, created_at, platform, area, version, device, description,
               screenshot IS NOT NULL AS has_screenshot,
               CASE WHEN ? AND length(screenshot) <= 4194304 THEN screenshot END AS image
        FROM book_sync_bug_reports
        WHERE id = ? AND created_at > datetime('now', '-30 days')
    ''', (include_image, report_id)).fetchone()
    result = None
    if row is not None:
        result = dict(row)
        result['has_screenshot'] = bool(result['has_screenshot'])
        image = result.pop('image')
        if image is not None:
            result['jpeg'] = base64.b64encode(image).decode('ascii')
db.close()
print(json.dumps(result))
"""


def lookup(report_id, include_image):
    source = (
        f"database = {DATABASE.as_uri()!r}\n"
        f"report_id = {report_id!r}\n"
        f"include_image = {include_image!r}\n"
    ) + REMOTE_QUERY
    try:
        reply = subprocess.run(
            SSH, input=source.encode("ascii"), check=True, timeout=30,
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        )
        return json.loads(reply.stdout)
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
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as output:
            output.write(data)
    except FileExistsError:
        sys.exit("Refusing to overwrite an existing file.")
    except OSError:
        sys.exit("Could not save the screenshot.")


class Parser(argparse.ArgumentParser):
    def error(self, message):
        # Escape terminal controls even if argparse echoes malformed arguments.
        super().error(json.dumps(message)[1:-1])


def main(argv=None):
    parser = Parser(description=__doc__, allow_abbrev=False)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--recent", action="store_true", help="List the latest 20 IDs and UTC timestamps only.")
    mode.add_argument("id", nargs="?", help="Read a single report by its 16-digit lowercase hexadecimal ID.")
    parser.add_argument("--screenshot", type=Path, metavar="FILE.jpg", help="Save the JPEG to a new private file.")
    args = parser.parse_args(argv)
    if not args.recent and not re.fullmatch("[0-9a-f]{16}", args.id):
        parser.error("Expected a 16-digit lowercase hexadecimal report ID.")
    if args.screenshot and (args.recent or args.screenshot.suffix.lower() not in {".jpeg", ".jpg"}):
        parser.error("--screenshot requires a report ID and a .jpg or .jpeg output path.")

    result = lookup(args.id, args.screenshot is not None)
    if result is None:
        sys.exit("Report not found or expired.")
    if isinstance(result, dict):
        jpeg = result.pop("jpeg", None)
        if args.screenshot:
            save_jpeg(args.screenshot, jpeg)
    # Escape control characters, including C1 and bidirectional overrides.
    print(json.dumps(result, ensure_ascii=True, indent=2))


if __name__ == "__main__":
    main()
