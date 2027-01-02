"""Keep App Store privacy disclosures, Info.plist ranks, and license notices aligned."""
import json
import plistlib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


class ReaderPrivacyManifestTests(unittest.TestCase):
    def test_consent_and_retention_are_disclosed_where_sharing_starts(self):
        for path in ("PRIVACY.md", "Features/Settings/AdvancedView.swift", "Features/Settings/FirstLaunchSetupView.swift"):
            notice = (ROOT / path).read_text()
            self.assertIn("90 days", notice)
            self.assertNotIn("400 days", notice)
            self.assertIn("seiun.moe", notice)
        policy = (ROOT / "PRIVACY.md").read_text()
        for term in ("Dragos Ristache", "United States", "withdraw", "data protection authority"):
            self.assertIn(term, policy)

    def test_apple_privacy_notice_describes_only_the_app_and_its_services(self):
        policy = (ROOT / "PRIVACY.md").read_text()
        for path in ("PRIVACY.md", "Features/Settings/FirstLaunchSetupView.swift",
                     "Features/Settings/AdvancedView.swift", "docs/APP_STORE_CHECKLIST.md"):
            with self.subTest(path=path):
                self.assertNotRegex((ROOT / path).read_text(), r"(?i)\bandroid\b|other Seiun clients")
        self.assertIn("Seiun for iPhone and iPad", policy)
        self.assertIn("Book Sync, optional usage reporting and support services", policy)

    def test_recording_backups_and_device_backups_are_distinct(self):
        for path in ("PRIVACY.md", "Features/Settings/FirstLaunchSetupView.swift"):
            with self.subTest(path=path):
                notice = (ROOT / path).read_text()
                self.assertNotIn("Nothing is backed up", notice)
                for term in ("Back up", "Remove backup", "device backups",
                             "recordings and transcripts", "does not change"):
                    self.assertIn(term, notice)
        notice = (ROOT / "PRIVACY.md").read_text()
        self.assertIn("up to twenty account database snapshots", notice)
        self.assertIn("including those paired with retained library snapshots", notice)

    def test_removing_a_book_keeps_personal_statistics(self):
        for path in ("PRIVACY.md", "Features/Settings/FirstLaunchSetupView.swift"):
            notice = (ROOT / path).read_text()
            self.assertIn("Removing a book from your library keeps its reading history in Statistics.", notice)
            self.assertIn("Optional usage reporting is separate.", notice)

    def test_bug_report_notice_explains_log_choice(self):
        for path in ("PRIVACY.md", "Features/Settings/FirstLaunchSetupView.swift"):
            with self.subTest(path=path):
                notice = (ROOT / path).read_text()
                for phrase in ("Attach logs", "checked by default", "preview", "uncheck", "Opening a report sends nothing"):
                    self.assertIn(phrase, notice)
                self.assertNotIn("No logs or other library files", notice)

    def test_library_and_installation_records_are_declared(self):
        manifest = ROOT / "PrivacyInfo.xcprivacy"
        with manifest.open("rb") as stream:
            policy = plistlib.load(stream)
        categories = {row["NSPrivacyCollectedDataType"]: row for row in policy["NSPrivacyCollectedDataTypes"]}
        flows = {
            "AppFunctionality": ["EmailAddress", "UserID", "DeviceID", "CustomerSupport", "OtherUserContent", "AudioData", "PhotosorVideos",
                                 "SearchHistory", "ProductInteraction", "OtherUsageData", "OtherDiagnosticData"],
            "Analytics": ["DeviceID", "ProductInteraction", "OtherUsageData", "OtherDiagnosticData"],
        }
        self.assertFalse(policy["NSPrivacyTracking"])
        self.assertEqual(len(categories), len(policy["NSPrivacyCollectedDataTypes"]))
        for purpose, types in flows.items():
            for kind in types:
                with self.subTest(kind=kind, purpose=purpose):
                    row = categories["NSPrivacyCollectedDataType" + kind]
                    self.assertIn("NSPrivacyCollectedDataTypePurpose" + purpose,
                                  row["NSPrivacyCollectedDataTypePurposes"])
                    self.assertTrue(row["NSPrivacyCollectedDataTypeLinked"])
                    self.assertFalse(row["NSPrivacyCollectedDataTypeTracking"])

    def test_required_reason_apis_cover_app_and_vlckit(self):
        with (ROOT / "PrivacyInfo.xcprivacy").open("rb") as stream:
            policy = plistlib.load(stream)
        accessed = {row["NSPrivacyAccessedAPIType"]: set(row["NSPrivacyAccessedAPITypeReasons"])
                    for row in policy["NSPrivacyAccessedAPITypes"]}
        expected = {
            "NSPrivacyAccessedAPICategoryUserDefaults": {"CA92.1"},
            "NSPrivacyAccessedAPICategoryActiveKeyboards": {"54BD.1"},
            "NSPrivacyAccessedAPICategoryDiskSpace": {"85F4.1"},
            "NSPrivacyAccessedAPICategoryFileTimestamp": {"C617.1", "3B52.1"},
            "NSPrivacyAccessedAPICategorySystemBootTime": {"35F9.1"},
        }
        for category, reasons in expected.items():
            with self.subTest(category=category):
                self.assertIn(category, accessed)
                self.assertTrue(reasons.issubset(accessed[category]), f"{category}: {accessed[category]}")

    def test_app_store_info_plist_usage_keys_and_about_notices(self):
        with (ROOT / "HoshiReader-Info.plist").open("rb") as stream:
            info = plistlib.load(stream)
        self.assertIn("audio", info.get("UIBackgroundModes", []))
        docs = info.get("CFBundleDocumentTypes", [])
        for uti in ("public.movie", "public.zip-archive"):
            matching = [d for d in docs if uti in d.get("LSItemContentTypes", [])]
            self.assertTrue(matching, f"{uti} missing from CFBundleDocumentTypes")
            for doc in matching:
                self.assertEqual(doc.get("LSHandlerRank"), "Alternate", f"{uti} should use Alternate handler rank")

        pbxproj = (ROOT / "Hoshi Reader.xcodeproj/project.pbxproj").read_text()
        self.assertIn("INFOPLIST_KEY_NSPhotoLibraryAddUsageDescription", pbxproj)
        self.assertNotIn("INFOPLIST_KEY_NSPhotoLibraryUsageDescription", pbxproj)
        self.assertIn("INFOPLIST_KEY_ITSAppUsesNonExemptEncryption = NO;", pbxproj)
        self.assertIn("INFOPLIST_KEY_NSSpeechRecognitionUsageDescription", pbxproj)

        about = (ROOT / "Features/Settings/AboutView.swift").read_text()
        self.assertNotIn("onLongPressGesture", about, "Keep Private access as a visible row without hidden Version gestures.")
        for package in ("Textual", "swiftui-math", "swift-concurrency-extras", "VLCKit"):
            self.assertIn(package, about, f"{package} attribution missing from AboutView.swift")

    def test_vlc_notice_matches_the_shipped_library(self):
        lock = ROOT / "Hoshi Reader.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        pins = json.loads(lock.read_text())["pins"]
        vlc = next(pin["state"] for pin in pins if pin["identity"] == "vlckit")
        about = (ROOT / "Features/Settings/AboutView.swift").read_text()
        self.assertIn(f'https://github.com/videolan/vlckit/tree/{vlc["revision"]}', about)
        self.assertIn("Pierre d'Herbemont", about)
        self.assertIn("VLC authors and VideoLAN", about)
        self.assertIn('LicenseTextView(file: "LGPL-2.1")', about)

    def test_credits_acknowledge_the_original_reader_and_the_sample_creators(self):
        about = (ROOT / "Features/Settings/AboutView.swift").read_text()
        self.assertIn('Section("Credits")', about)
        self.assertIn("Thanks to Manh-Hao Steffen Pham", about)
        self.assertIn("Thanks to Ioana-Maria Tamas for the drawing in the test video and app. "
                      "Test video and test manga made by Dragos Ristache. Audio by @voiceover_miho on fiverr.", about)

    def test_seiun_links_and_review_notes(self):
        checklist = (ROOT / "docs/APP_STORE_CHECKLIST.md").read_text()
        self.assertIn("| Support URL | https://seiun.moe/support |", checklist)
        self.assertIn("| Privacy policy URL | https://seiun.moe/privacy |", checklist)
        self.assertIn("| Marketing URL | https://seiun.moe/ |", checklist)
        self.assertIn("| TestFlight privacy policy URL | https://seiun.moe/privacy |", checklist)
        self.assertIn("| TestFlight marketing URL | https://seiun.moe/ |", checklist)
        listing = checklist.split("## Listing copy", 1)[1].split("## Privacy questionnaire", 1)[0]
        self.assertIn("Privacy Policy\nhttps://seiun.moe/privacy\n", listing)
        self.assertIn("Terms of Use\nhttps://www.apple.com/legal/internet-services/itunes/dev/stdeula/", listing)
        for path in ("Features/Settings/FirstLaunchSetupView.swift", "Features/Settings/AdvancedView.swift",
                     "Features/Settings/BugReportView.swift", "Features/HttpSync/HttpSyncSettingsView.swift",
                     "README.md", "docs/APP_STORE_CHECKLIST.md"):
            self.assertNotIn("dragos.games", (ROOT / path).read_text().lower())
        notes = checklist.split("## Suggested review notes", 1)[1]
        self.assertIn("No account is required", notes)
        self.assertLessEqual(len(notes.strip().encode("utf-8")), 4000)
        self.assertNotRegex(notes, r"(?i)\b(?:regenerate|generate|paste) (?:a |the )?(?:library )?token\b")
        for instruction in ("separate disposable account", "supplied demo username and password",
                            "Settings > Book Sync", "tap Sign in", "Grammar lessons",
                            "Translation provider", "AnkiMobile"):
            self.assertIn(instruction, notes)
        self.assertNotRegex(notes, r"(?i)\b(?:Hoshi|Sui)\b")

        about = (ROOT / "Features/Settings/AboutView.swift").read_text()
        self.assertIn("https://github.com/MKLOL/Seiun-iOS", about)
        self.assertNotIn("android", about.lower())
        for author in ("HuangAntimony", "KamWithK"):
            self.assertIn(author, about)
        for dependency in ("Hoshi Reader", "AnkiConnect", "hoshidicts"):
            self.assertIn(f'name: "{dependency}"', about)
        for path in ("Features/Settings/AboutView.swift", "Features/HttpSync/HttpSyncSettingsView.swift",
                     "README.md", "docs/APP_STORE_CHECKLIST.md"):
            with self.subTest(path=path):
                self.assertNotRegex((ROOT / path).read_text(), r'(?i)https?://[^\s"<>)]*(?:hoshi|sui-manga)')

    def test_anki_audio_and_automatic_duplicate_checks_are_disclosed(self):
        privacy = (ROOT / "Features/Settings/FirstLaunchSetupView.swift").read_text()
        connection = (ROOT / "Features/Settings/AnkiConnectView.swift").read_text()
        self.assertNotIn("not sent anywhere unless you back", privacy)
        self.assertIn("export a line of text and its audio to Anki", privacy)
        self.assertIn("a video frame", privacy)
        for text in (privacy, connection):
            self.assertIn("check for duplicates before you add a card", text)

    def test_account_management_is_available_without_a_working_library_token(self):
        settings = (ROOT / "Features/HttpSync/HttpSyncSettingsView.swift").read_text()
        privacy = (ROOT / "Features/Settings/FirstLaunchSetupView.swift").read_text()
        self.assertIn("https://seiun.moe/book-sync?tab=sync", settings)
        self.assertIn("Delete my account", settings)
        self.assertIn("500 MB", settings)
        self.assertIn("Delete my account", privacy)
        self.assertIn("https://seiun.moe/privacy", settings)
        self.assertIn("SeiunWebsite.privacy.link", privacy)
        self.assertIn("SeiunWebsite.account.link", privacy)
        self.assertIn("url == destination ? .systemAction : .discarded", settings)
