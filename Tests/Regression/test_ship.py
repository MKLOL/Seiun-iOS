"""Exercise the release command in a temporary checkout with fake Apple tools."""
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(Path("/usr/bin/lockf").exists() and Path("/usr/libexec/PlistBuddy").exists(),
                     "the TestFlight script runs on macOS")
class ShippingTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        shutil.copy(ROOT / "ship.sh", self.root)
        shutil.copy(ROOT / "ExportOptions.plist", self.root)
        self.version = self.root / "Version.xcconfig"
        self.original = "MARKETING_VERSION = 2.3.0\nCURRENT_PROJECT_VERSION = 12\n"
        self.version.write_text(self.original)
        (self.root / "tools").mkdir()
        (self.root / "tools/prepare-hoshi-core.sh").write_text("exit 0\n")
        (self.root / "tools/test_ios_parity.py").write_text(
            "import os, sys\nfrom pathlib import Path\n"
            "if len(sys.argv) == 1:\n"
            "    Path('test-media').write_text(os.environ.get('TEST_RUNNER_HOSHI_TEST_BUNDLED_MEDIA', ''))\n"
            "else:\n"
            "    assert sys.argv[1:] == ['--verify-welcome-assets', 'build/testflight/Seiun.xcarchive/Products/Applications/Seiun.app/Assets.car']\n"
            "    if os.environ.get('FAIL_STAGE') == 'catalog': sys.exit('invalid catalog')\n"
        )
        self.samples = self.root / "Features/Setup/Samples"
        self.samples.mkdir(parents=True)
        for name in ("mp3", "mp4", "ja.srt", "translated.srt"):
            (self.samples / f"Seiun Sample.{name}").write_text(f"sample {name}")
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.executable("xcodebuild", """#!/bin/bash
set -eu
if [[ "$1" == archive ]]; then
    [[ " $* " == *" -onlyUsePackageVersionsFromResolvedFile "* ]] || exit 1
    [[ " $* " == *" -IDEPackageEnablePrebuilts=NO "* ]] || exit 1
    while (( $# )); do
        case "$1" in
            -archivePath) archive=$2; shift ;;
            CURRENT_PROJECT_VERSION=*) build=${1#*=} ;;
        esac
        shift
    done
    app="$archive/Products/Applications/Seiun.app"
    mkdir -p "$app"
    # The iOS Saved Study export includes the shared Anki queue.
    echo study-add-selected-anki > "$app/Seiun"
    if [[ "$FAIL_STAGE" == private-code ]]; then echo study-migaku-library >> "$app/Seiun"; fi
    if [[ "$FAIL_STAGE" == private-window ]]; then echo study-window-reading-options >> "$app/Seiun"; fi
    if [[ "$FAIL_STAGE" == private-grammar ]]; then echo SeiunMacGrammar >> "$app/Seiun"; fi
    if [[ "$FAIL_STAGE" == private-pack ]]; then mkdir "$app/SeiunMacGrammar"; fi
    for framework in VideoSnapshot VLCKit; do
        [[ "$FAIL_STAGE" != "omit:$framework" ]] || continue
        mkdir -p "$app/Frameworks/$framework.framework"
        echo fixture > "$app/Frameworks/$framework.framework/$framework"
    done
    for file in Features/Setup/Samples/*; do
        [[ -f "$file" ]] || continue
        case "${FAIL_STAGE:-}" in
            "omit:$file") continue ;;
            "replace:$file") echo stale > "$app/${file##*/}" ;;
            *) cp "$file" "$app" ;;
        esac
    done
    cp fixture.plist "$archive/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :ApplicationProperties:CFBundleVersion $build" "$archive/Info.plist"
    echo "archive $build" >> calls
else
    [[ "$1" == -exportArchive ]] || exit 1
    [[ "$(command -v rsync)" == "/usr/bin/rsync" ]] || exit 1
    if [[ "${FAIL_STAGE:-}" == export ]]; then exit 1; fi
    mkdir -p build/testflight/export
    touch 'build/testflight/export/Seiun.ipa'
    echo export >> calls
fi
""")
        self.executable("xcrun", """#!/bin/bash
set -eu
[[ "$1" == altool ]] && [[ "$2" == --validate-app || "$2" == --upload-app ]] || exit 1
echo "$2" >> calls
[[ "${FAIL_STAGE:-}" != upload || "$2" != --upload-app ]] || exit 1
""")
        self.executable("rsync", "#!/bin/bash\nexit 1\n")
        self.executable("security", "#!/bin/bash\nexit 0\n")
        self.fixture("com.ristache.seiun")

    def fixture(self, bundle):
        properties = {"CFBundleIdentifier": bundle, "CFBundleShortVersionString": "2.3.0",
                      "CFBundleVersion": "12", "ApplicationPath": "Applications/Seiun.app"}
        (self.root / "fixture.plist").write_bytes(plistlib.dumps({"ApplicationProperties": properties}))

    def executable(self, name, script):
        path = self.bin / name
        path.write_text(script)
        path.chmod(0o755)

    def run_ship(self, *flags, fail=""):
        env = {"PATH": str(self.bin) + os.pathsep + os.environ["PATH"], "HOME": str(self.root),
               "TEAM_ID": "MOCKTEAM", "APPLE_ID": "test@example.invalid", "KEYCHAIN_ITEM": "mock",
               "FAIL_STAGE": fail}
        result = subprocess.run(["/bin/bash", "./ship.sh", *flags], cwd=self.root, env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=15)
        return result

    def calls(self):
        path = self.root / "calls"
        return path.read_text().splitlines() if path.exists() else []

    def test_all_app_configurations_inherit_the_shipping_version(self):
        graph = json.loads(subprocess.check_output(
            ["plutil", "-convert", "json", "-o", "-", str(ROOT / "Hoshi Reader.xcodeproj/project.pbxproj")]
        ))
        objects = graph["objects"]
        project = objects[graph["rootObject"]]
        app = next(objects[key] for key in project["targets"]
                   if objects[key]["productType"] == "com.apple.product-type.application")
        for owner in (project, app):
            ids = objects[owner["buildConfigurationList"]]["buildConfigurations"]
            for key in ids:
                config = objects[key]
                with self.subTest(owner=owner.get("name", "project"), config=config["name"]):
                    self.assertNotIn("CURRENT_PROJECT_VERSION", config["buildSettings"])
                    self.assertNotIn("MARKETING_VERSION", config["buildSettings"])
                    if owner is project:
                        self.assertEqual(objects[config["baseConfigurationReference"]]["path"], self.version.name)

    def test_automatic_signing_uses_seiun_cloudkit_container(self):
        graph = json.loads(subprocess.check_output(
            ["plutil", "-convert", "json", "-o", "-", str(ROOT / "Hoshi Reader.xcodeproj/project.pbxproj")]
        ))
        objects = graph["objects"]
        app = next(objects[key] for key in objects[graph["rootObject"]]["targets"]
                   if objects[key]["productType"] == "com.apple.product-type.application")
        for key in objects[app["buildConfigurationList"]]["buildConfigurations"]:
            settings = objects[key]["buildSettings"]
            with self.subTest(configuration=objects[key]["name"]):
                self.assertEqual(settings["PRODUCT_BUNDLE_IDENTIFIER"], "com.ristache.seiun")
                self.assertEqual(settings["CODE_SIGN_STYLE"], "Automatic")
                profile = plistlib.loads((ROOT / settings["CODE_SIGN_ENTITLEMENTS"]).read_bytes())
                self.assertEqual(profile["com.apple.developer.icloud-container-identifiers"],
                                 ["iCloud.com.ristache.seiun"])
                self.assertEqual(profile["com.apple.developer.icloud-services"], ["CloudKit"])

    def test_mac_study_code_or_resources_block_ios_export(self):
        for stage in ("private-code", "private-window", "private-grammar", "private-pack"):
            with self.subTest(stage=stage):
                result = self.run_ship("--build-only", fail=stage)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("private Mac study", result.stdout)
                self.assertNotIn("export", self.calls())

    def test_unreadable_executable_cannot_pass_mac_study_gate(self):
        self.executable("grep", """#!/bin/bash
if [[ "${1:-}" == -aEq && "${2:-}" == *study-window-reading-options* ]]; then
    exit 2
fi
exec /usr/bin/grep "$@"
""")
        for stage in ("", "private-code"):
            with self.subTest(stage=stage):
                result = self.run_ship("--build-only", fail=stage)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("could not inspect iOS executable", result.stdout)
                self.assertNotIn("export", self.calls())

    def test_mock_archive_rejects_each_missing_package_flag(self):
        script = self.root / "ship.sh"
        original = script.read_text()
        for flag in ("-onlyUsePackageVersionsFromResolvedFile", "-IDEPackageEnablePrebuilts=NO"):
            with self.subTest(flag=flag):
                self.assertIn(flag, original)
                script.write_text(original.replace(flag, ""))
                result = self.run_ship("--build-only")
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("export", self.calls())

    def test_build_only_exports_current_version(self):
        result = self.run_ship("--build-only")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.calls(), ["archive 12", "export"])
        self.assertEqual((self.root / "test-media").read_text(), "1")
        self.assertEqual(self.version.read_text(), self.original)

    def test_a_build_without_its_samples_is_not_uploaded(self):
        (self.samples / "Seiun Sample.mp4").unlink()
        (self.samples / "Seiun Sample.ja.srt").write_text("")
        result = self.run_ship()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        for name in ("mp4", "ja.srt"):
            self.assertIn(f"missing: Features/Setup/Samples/Seiun Sample.{name}", result.stdout)
        self.assertEqual(self.calls(), [])
        self.assertEqual(self.version.read_text(), self.original)
        self.assertEqual(self.run_ship("--build-only").returncode, 0)
        self.assertNotEqual((self.root / "test-media").read_text(), "1")

    def test_missing_or_replaced_archived_sample_stops_before_export(self):
        for sample in sorted(self.samples.iterdir()):
            for failure in ("omit", "replace"):
                with self.subTest(sample=sample.name, failure=failure):
                    (self.root / "calls").write_text("")
                    result = self.run_ship(fail=f"{failure}:{sample.relative_to(self.root)}")
                    self.assertNotEqual(result.returncode, 0, result.stdout)
                    self.assertIn(sample.name, result.stdout)
                    self.assertEqual(self.calls(), ["archive 13"])
                    self.assertEqual(self.version.read_text(), self.original)

    def test_missing_framework_stops_before_export(self):
        for framework in ("VideoSnapshot", "VLCKit"):
            with self.subTest(framework=framework):
                (self.root / "calls").write_text("")
                result = self.run_ship(fail="omit:" + framework)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn(framework + ".framework", result.stdout)
                self.assertEqual(self.calls(), ["archive 13"])
                self.assertEqual(self.version.read_text(), self.original)

    def test_invalid_tutorial_catalog_stops_before_export(self):
        result = self.run_ship(fail="catalog")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("invalid catalog", result.stdout)
        self.assertEqual(self.calls(), ["archive 13"])
        self.assertEqual(self.version.read_text(), self.original)

    def test_validated_upload_records_only_the_submitted_number(self):
        result = self.run_ship("--validate")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.calls(), ["archive 13", "export", "--validate-app", "--upload-app"])
        self.assertEqual((self.root / "test-media").read_text(), "1")
        self.assertEqual(self.version.read_text(), self.original.replace("12", "13"))

    def test_no_bump_uploads_current_number(self):
        result = self.run_ship("--no-bump")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.calls(), ["archive 12", "export", "--upload-app"])
        self.assertEqual(self.version.read_text(), self.original)

    def test_unsuccessful_export_or_upload_preserves_version(self):
        for stage in ("export", "upload"):
            with self.subTest(stage=stage):
                result = self.run_ship(fail=stage)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertEqual(self.version.read_text(), self.original)

    def test_wrong_archived_identity_stops_before_export(self):
        self.fixture("com.example.other")
        result = self.run_ship()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("archived CFBundleIdentifier", result.stdout)
        self.assertEqual(self.calls(), ["archive 13"])
        self.assertEqual(self.version.read_text(), self.original)

    def test_invalid_and_duplicate_versions_stop_before_archive(self):
        for invalid in (self.original.replace("12", "1.2"), self.original + "CURRENT_PROJECT_VERSION = 99\n"):
            with self.subTest(invalid=invalid):
                self.version.write_text(invalid)
                result = self.run_ship()
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertEqual(self.calls(), [])
                self.assertEqual(self.version.read_text(), invalid)
