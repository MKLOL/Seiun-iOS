import contextlib
import importlib.util
import io
import json
import re
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("ios_parity_gate", ROOT / "tools/test_ios_parity.py")
gate = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(gate)


class ArchiveAssetTests(unittest.TestCase):
    def test_requires_named_catalog_renditions_and_the_current_zip_payloads(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(gate, "ROOT", Path(directory)):
            catalog = gate.ROOT / "Assets.car"
            payloads = {"SeiunWelcome": b"manga bytes", "SeiunWelcomeGlossary": b"glossary bytes"}
            assets = [{"Name": "SeiunWelcomePreview", "AssetType": "Image", "PixelWidth": 650, "PixelHeight": 200}]
            for name, data in payloads.items():
                folder = gate.ROOT / "Assets.xcassets" / (name + ".dataset")
                folder.mkdir(parents=True)
                (folder / (name + ".zip")).write_bytes(data)
                assets.append({"Name": name, "AssetType": "Data", "Data Length": len(data)})
            contents = b"|".join(payloads.values())
            catalog.write_bytes(contents)
            with patch.object(gate.subprocess, "check_output", return_value=json.dumps(assets)) as inspect:
                gate.verify_welcome_assets(catalog)
                inspect.assert_called_once_with(["assetutil", "--info", str(catalog)], text=True)
                for name, data in payloads.items():
                    catalog.write_bytes(contents.replace(data, b"!" * len(data)))
                    with self.subTest(stale=name), self.assertRaisesRegex(SystemExit, name):
                        gate.verify_welcome_assets(catalog)
                catalog.write_bytes(contents)
                for asset in assets:
                    inspect.return_value = json.dumps([item for item in assets if item != asset])
                    with self.subTest(omitted=asset["Name"]), self.assertRaisesRegex(SystemExit, asset["Name"]):
                        gate.verify_welcome_assets(catalog)


class ReleaseGateTests(unittest.TestCase):
    def setUp(self):
        self.family = patch.dict(gate.os.environ, {"HOSHI_IOS_DEVICE_FAMILY": "iPhone",
                                                  "HOSHI_IOS_RUNTIME": "",
                                                  "TEST_RUNNER_SEIUN_REPORT_MOVIE": "",
                                                  "TEST_RUNNER_HOSHI_TEST_BUNDLED_MEDIA": "0"})
        self.family.start()
        self.addCleanup(self.family.stop)
        self.dependencies = patch.object(gate, "require_dependencies")
        self.dependencies.start()
        self.addCleanup(self.dependencies.stop)
        self.boot = patch.object(gate, "boot_simulator")
        self.boot.start()
        self.addCleanup(self.boot.stop)

    def test_missing_dependency_fails_before_creating_a_simulator(self):
        self.dependencies.stop()
        with patch.object(gate.importlib.util, "find_spec", return_value=None), \
             patch.object(gate.subprocess, "check_output") as command:
            with self.assertRaisesRegex(RuntimeError, "requires.*regex"):
                gate.main()
        command.assert_not_called()

    def test_missing_node_or_swift_fails_instead_of_skipping_behavior_tests(self):
        self.dependencies.stop()
        for missing in ("node", "swift", "swiftc"):
            with self.subTest(missing=missing), \
                 patch.object(gate.importlib.util, "find_spec", return_value=object()), \
                 patch.object(gate.shutil, "which", side_effect=lambda name: None if name == missing else "/tool/" + name), \
                 patch.object(gate.subprocess, "check_output") as command:
                with self.assertRaisesRegex(RuntimeError, missing):
                    gate.main()
                command.assert_not_called()

    def runtime(self):
        return {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-0", "version": "27.0", "isAvailable": True,
                "supportedDeviceTypes": [{"identifier": "iphone-fixture", "productFamily": "iPhone"}]}

    def test_duo_selection_requires_the_hinge_device(self):
        runtime = self.runtime()
        with self.assertRaises(RuntimeError):
            gate.simulator_type([runtime], "iPhone Duo")
        duo = "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"
        runtime["supportedDeviceTypes"].insert(0, {"identifier": duo, "productFamily": "iPhone"})
        self.assertEqual(gate.simulator_type([runtime], "iPhone Duo")[0], duo)
        self.assertEqual(gate.simulator_type([runtime])[0], "iphone-fixture")

    def test_ipad_mini_selection_cannot_fall_back_to_an_iphone_or_ipad_pro(self):
        runtime = self.runtime()
        runtime["supportedDeviceTypes"] += [
            {"identifier": "com.apple.CoreSimulator.SimDeviceType.iPad-Pro", "productFamily": "iPad"},
            {"identifier": "com.apple.CoreSimulator.SimDeviceType.iPad-mini-A17-Pro", "productFamily": "iPad"},
        ]
        self.assertEqual(gate.simulator_type([runtime], "iPad mini"),
                         ("com.apple.CoreSimulator.SimDeviceType.iPad-mini-A17-Pro", runtime["identifier"]))
        with self.assertRaises(RuntimeError):
            gate.simulator_type([self.runtime()], "iPad mini")

    def test_ipad_pro_journeys_target_the_11_inch_device(self):
        runtime = self.runtime()
        runtime["supportedDeviceTypes"] += [
            {"identifier": "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M4", "productFamily": "iPad"},
            {"identifier": "com.apple.CoreSimulator.SimDeviceType.iPad-mini-A17-Pro", "productFamily": "iPad"},
        ]
        with self.assertRaises(RuntimeError):
            gate.simulator_type([runtime], "iPad Pro 11")
        pro = "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-11-inch-M4-16GB"
        runtime["supportedDeviceTypes"].append({"identifier": pro, "productFamily": "iPad"})
        self.assertEqual(gate.simulator_type([runtime], "iPad Pro 11"), (pro, runtime["identifier"]))

    def test_missing_runtime_fails_without_using_an_existing_device(self):
        with self.assertRaises(RuntimeError):
            gate.simulator_type([])
        unavailable = dict(self.runtime(), isAvailable=False)
        with self.assertRaises(RuntimeError):
            gate.simulator_type([unavailable])

    def test_exact_runtime_is_optional_and_never_silently_substituted(self):
        old = self.runtime()
        new = dict(old, identifier=old["identifier"][:-1] + "3", version="27.3")
        self.assertEqual(gate.simulator_type([old, new])[1], new["identifier"])
        self.assertEqual(gate.simulator_type([old, new], version="27.0")[1], old["identifier"])
        with self.assertRaisesRegex(RuntimeError, "27.1"):
            gate.simulator_type([old, new], version="27.1")

    def test_test_failure_is_returned_and_only_owned_device_is_deleted(self):
        import json
        with patch.object(gate.subprocess, "check_output", side_effect=[json.dumps({"runtimes": [self.runtime()]}), "owned-device\n"]), \
             patch.object(gate.subprocess, "run", return_value=subprocess.CompletedProcess([], 7)) as run:
            self.assertEqual(gate.main(), 7)
        self.assertIn("Hoshi regression iPhone", run.call_args_list[0].kwargs["env"]["HOSHI_IOS_SIMULATOR"])
        self.assertIn("-onlyUsePackageVersionsFromResolvedFile",
                      run.call_args_list[0].kwargs["env"]["HOSHI_XCODEBUILD_ARGS"].split())
        self.assertEqual(run.call_args_list[1].args[0], ["xcrun", "simctl", "shutdown", "owned-device"])
        self.assertEqual(run.call_args_list[2].args[0], ["xcrun", "simctl", "delete", "owned-device"])

    def test_interruption_still_removes_only_owned_device(self):
        import json
        with patch.object(gate.subprocess, "check_output", side_effect=[json.dumps({"runtimes": [self.runtime()]}), "owned-device"]), \
             patch.object(gate.subprocess, "run", side_effect=[KeyboardInterrupt(), subprocess.CompletedProcess([], 0), subprocess.CompletedProcess([], 0)]) as run:
            with self.assertRaises(KeyboardInterrupt):
                gate.main()
        self.assertEqual(run.call_args_list[-1].args[0], ["xcrun", "simctl", "delete", "owned-device"])

    def test_boot_failure_still_removes_only_owned_device(self):
        import json
        with patch.object(gate.subprocess, "check_output", side_effect=[json.dumps({"runtimes": [self.runtime()]}), "owned-device"]), \
             patch.object(gate, "boot_simulator", side_effect=RuntimeError("boot failed")), \
             patch.object(gate.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)) as run:
            with self.assertRaisesRegex(RuntimeError, "boot failed"):
                gate.main()
        self.assertEqual(run.call_args_list[0].args[0], ["xcrun", "simctl", "shutdown", "owned-device"])
        self.assertEqual(run.call_args_list[1].args[0], ["xcrun", "simctl", "delete", "owned-device"])

    def test_only_a_real_exact_xctest_pass_counts(self):
        required = [("VideoPlayerUITests", "testPlayback")]
        result = "Test Case '-[HoshiReaderUITests.VideoPlayerUITests testPlayback]' passed (1.205 seconds)."
        success = "\n** TEST SUCCEEDED **\n"
        self.assertTrue(gate.passed_cases(result + success, required))
        self.assertFalse(gate.passed_cases(result, required))
        for outcome in ("skipped", "failed"):
            self.assertFalse(gate.passed_cases(result.replace("passed", outcome) + "\n" + result + success, required))
            self.assertTrue(gate.passed_cases(result.replace("testPlayback", "other").replace("passed", outcome)
                                              + "\n" + result + success, required))
        for wrong in (
            "diagnostic: " + result,
            result.replace("HoshiReaderUITests", "OtherBundle"),
            result.replace("VideoPlayerUITests", "VideoPlayerUITestsExtra"),
            result.replace("testPlayback", "testPlaybackWithControls"),
            result.replace("passed", "skipped") + " other tests passed",
            result.replace("passed", "failed"),
        ):
            with self.subTest(wrong=wrong):
                self.assertFalse(gate.passed_cases(wrong + success, required))

    def test_journeys_reject_an_empty_movie_before_booting(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(gate.subprocess, "check_output") as command:
            movie = Path(directory) / "invalid.mp4"
            with self.assertRaisesRegex(SystemExit, "nonempty"):
                gate.main(movie)
            movie.touch()
            with self.assertRaisesRegex(SystemExit, "nonempty"):
                gate.main(movie)
            with patch.dict(gate.os.environ, {"TEST_RUNNER_SEIUN_REPORT_MOVIE": str(movie)}), \
                 self.assertRaisesRegex(SystemExit, "TEST_RUNNER_SEIUN_REPORT_MOVIE"):
                gate.main()
            command.assert_not_called()

    def test_only_journeys_can_run_without_server_test_dependencies(self):
        self.dependencies.stop()
        with patch.object(gate.importlib.util, "find_spec", return_value=None), \
             patch.object(gate.shutil, "which", side_effect=lambda name: None if name == "node" else "/bin/" + name):
            gate.require_dependencies(ui_only=True)
            with self.assertRaisesRegex(RuntimeError, "regex"):
                gate.require_dependencies()

    def test_journeys_are_isolated_and_cannot_pass_with_an_omitted_or_skipped_test(self):
        names = gate.UI_JOURNEYS + (gate.RECORDING_JOURNEY, gate.MOVIE_JOURNEY)
        defined = set()
        for path in (ROOT / "UITests").glob("*.swift"):
            suite = None
            for match in re.finditer(r"class (\w+)\s*:\s*XCTestCase\b|func (test(?:Journey|Session)\w+)\(", path.read_text()):
                if match[1]:
                    suite = match[1]
                else:
                    defined.add((suite, match[2]))
        self.assertEqual(set(names), defined)
        self.assertEqual(len(names), len(set(names)))
        fixtures = [(None, "passed", 0)]
        fixtures.extend((case, outcome, 1) for case in names for outcome in ("skipped", None))
        for affected, result, expected in fixtures:
            with self.subTest(affected=affected, result=result), tempfile.TemporaryDirectory() as directory, \
                 contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
                movie = Path(directory) / "real movie.mp4"
                movie.write_bytes(b"fixture")
                def run(command, **kwargs):
                    env = kwargs["env"]
                    self.assertEqual(env["TEST_RUNNER_SEIUN_REPORT_MOVIE"], str(movie.resolve()))
                    self.assertNotIn("TEST_RUNNER_HOSHI_KV_TOKEN", env)
                    self.assertNotIn("SIMCTL_CHILD_HOSHI_DEVICE_ACCEPTANCE", env)
                    self.assertFalse(any(option.startswith("-skip-testing:") for option in command))
                    for case in names:
                        self.assertIn("-only-testing:HoshiReaderUITests/" + "/".join(case), command)
                        outcome = result if case == affected else "passed"
                        if outcome:
                            print("Test Case '-[HoshiReaderUITests.%s %s]' %s" % (*case, outcome), file=kwargs["stdout"])
                    print("** TEST SUCCEEDED **", file=kwargs["stdout"])
                    return subprocess.CompletedProcess(command, 0)
                with patch.object(gate, "ROOT", Path(directory)), \
                     patch.object(gate.subprocess, "check_output", side_effect=[json.dumps({"runtimes": [self.runtime()]}), "owned-device"]), \
                     patch.object(gate, "boot_simulator"), \
                     patch.object(gate.subprocess, "run", side_effect=lambda cmd, **kw: run(cmd, **kw) if cmd[0] == "xcodebuild"
                                  else subprocess.CompletedProcess(cmd, 0)), \
                     patch.dict(gate.os.environ, {"TEST_RUNNER_HOSHI_KV_TOKEN": "fixture",
                                                  "SIMCTL_CHILD_HOSHI_DEVICE_ACCEPTANCE": "1"}):
                    self.assertEqual(gate.main(movie), expected)

    def test_ui_gate_must_execute_its_named_case_and_pass(self):
        cases = {
            "PodcastTranscriptUITests": [
                "testSessionPodcastFullWidthDictionaryKeepsPlaybackControlsReachable",
                "testJourneyPodcastTransportAcrossSpeedAppearanceAndRotation",
                "testJourneyPodcastLookupAndCancelHistoryAcrossRepeatedSheets",
                "testMissingPodcastRecordingKeepsTranscriptWithoutUnrelatedControls",
                "testTimestampPlaybackWordLookupEnglishAndFollowing",
                "testReaderAppearanceIsAvailableInsideTranscript",
                "testPodcastStatisticsTrackTranscriptStudyAndShareReadingLayout",
            ],
            "StatisticsSyncUITests": ["testSyncedActivityStreakControlsRetainedHistoryAndTrends"],
            "CloudMangaDownloadUITests": [
                "testTappedMangaShowsProgressMovesOntoTheShelfAndOpensAtItsPage",
                "testThreeVideoFilesUploadAndReopenWithTranslation",
            ],
            "BookshelfNavigationUITests": [
                "testSessionDictionaryCardWidthToggleRestoresCustomSize",
                "testSessionDictionaryClearResetsResultsAndKeepsTyping",
                "testJourneyShelfEditorAndSelectionStayReachable",
                "testJourneyInvalidImportInterruptedThenReopenedWithLargeText",
                "testJourneyAppearancePickerTabSwitchAndRelaunch",
                "testEveryTabAndAddMangaStayDirectlyAccessibleInBothOrientations",
                "testAddMangaOpensFilesAndEPUBRemainsInBookshelfOptions",
                "testMangaLinkImportRejectsUntrustedURLBeforeDownloading",
                "testFirstLaunchOpensRealTutorialAndKeepsPrivateControlsHidden",
                "testBooksOpensThreePageWelcomeWithoutSetup",
                "testCreditsAndBookSyncAccountLinks",
                "testSettingsDestinationsRemainReachable",
                "testAdvancedDestinationsAndShelfManagement",
            ],
            "VideoPlayerUITests": [
                "testSessionVideoLookupToRotatedReplayAndInterruptedPlayback",
                "testJourneyVideoNestedSettingsAndRecentSubtitles",
                "testJourneyVideoMenusDuringPlayback",
                "testVideoPlaysAndASubtitleWordOpensTheDictionary",
                "testVideoTranslationAndLookupFollowTheCurrentSubtitle",
                "testSameCueSeeksCancelDictionaryResumeIntent",
                "testTranslationHistoryBrowsesWithoutSeekingAndReplaysEarlierLine",
                "testTranslationHistoryKeysStayInsideThePausedPanel",
                "testTranslationToolsLeavePausedPlaybackInPlace",
                "testEpisodeStatisticsFollowPausedStudyToLibrary",
                "testEpisodeHistoryExportAndClearStayInTheFixture",
                "testWrappedSubtitleKeepsLookupClearOnRotation",
                "testOneTranslationButtonForOverlappingCuesInLandscape",
                "testVideoAnkiReturnKeepsLookupAndPlayer",
                "testPictureTapsAndManualLookupsResumeTheSamePlayer",
                "testReportingFromThePlayerPausesAndAllowsManualResume",
            ],
            "ZoomPopupUITests": [
                "testSessionZoomedLookupAcrossFuriganaAndNestedPreview",
                "testJourneyMangaLookupMenusAndBookmarkAfterInterruption",
                "testJourneyMangaHistoryAndRotatedCrop",
                "testPopupCardsLivePreview",
                "testUltraThinActionButtonsStayVisibleAndTappable",
                "testSelectionRectStaysNearZoomedMangaTap",
                "testLowMangaLookupKeepsTranslateAndCopyOnTheOppositeSide",
                "testRapidRepeatedMangaWordTapsKeepLookupResponsive",
                "testCancelledCropCannotCarryItsSelectionIntoTheNextPage",
                "testScreenshotCropProducesPngAfterZoomedPan",
                "testHistoryWithManyScreenshotsAndPoisonedTimestampSurvives",
                "testSavedTranslationHidesCopyOnlyForMatchedBubbleByDefault",
                "testSyncedMangaOffersOfflineTranslationAndCopyWithoutProvider",
                "testBookshelfCloudSyncShowsCompletionAndErrors",
                "testDelayedMangaLookupCannotReappearAfterTurningAwayAndBack",
                "testPinchAndDiagonalPanKeepThePageUntilPinchedBackToFit",
                "testMangaBackHasOneCircleAndKeepsItsTapTarget",
                "testSwitchingMangaWordsMasksThePreviousDefinitionWhileLookingUp",
            ],
        }
        passed = [
            f"Test Case '-[HoshiReaderUITests.{suite} {method}]' passed (0.05 seconds)."
            for suite, methods in cases.items() for method in methods
        ]
        success = "\n".join(passed + ["** TEST SUCCEEDED **"])
        movie_case = "HoshiReaderUITests/VideoPlayerUITests/testSessionReadWatchAndReturnToBook"
        movie_line = "Test Case '-[HoshiReaderUITests.VideoPlayerUITests testSessionReadWatchAndReturnToBook]' "
        fixtures = [(success, 0, False, 0), (success, 65, False, 65), ("** TEST SUCCEEDED **", 0, False, 1),
                    (success, 0, True, 1), (movie_line + "skipped\n" + success, 0, True, 1),
                    (movie_line + "passed\n" + success, 0, True, 0)]
        fixtures.extend((success.replace(line, ""), 0, False, 1) for line in passed)
        for log, status, with_movie, expected in fixtures:
            with self.subTest(status=status, movie=with_movie, missing=set(passed) - set(log.splitlines())), \
                 tempfile.TemporaryDirectory() as directory, contextlib.redirect_stderr(io.StringIO()):
                movie = Path(directory) / "session movie.mp4"
                if with_movie:
                    movie.write_bytes(b"fixture")
                calls = []
                def run(command, **kwargs):
                    calls.append(command)
                    if command[0] == "xcodebuild":
                        kwargs["stdout"].write(log)
                        return subprocess.CompletedProcess(command, status)
                    return subprocess.CompletedProcess(command, 0)
                servers = []
                @contextlib.contextmanager
                def server():
                    servers.append("started")
                    yield "http://127.0.0.1:9", "fixture-token"
                    servers.append("stopped")
                with patch.dict(gate.os.environ, {"TEST_RUNNER_SEIUN_REPORT_MOVIE": str(movie) if with_movie else ""}), \
                     patch.object(gate, "ROOT", Path(directory)), \
                     patch.object(gate, "sync_server", server), \
                     patch.object(gate.subprocess, "check_output", side_effect=[json.dumps({"runtimes": [self.runtime()]}), "owned-device"]), \
                     patch.object(gate.subprocess, "run", side_effect=lambda command, **kwargs: (envs.append(kwargs.get("env")), run(command, **kwargs))[1]):
                    envs = []
                    self.assertEqual(gate.main(), expected)
                self.assertEqual(servers, ["started", "stopped"], "the UI scenarios run against a live sync server")
                self.assertEqual(calls[2], ["xcrun", "simctl", "boot", "owned-device"])
                self.assertEqual(calls[3], ["xcrun", "simctl", "uninstall", "owned-device", "com.ristache.seiun"])
                self.assertEqual(envs[4]["TEST_RUNNER_HOSHI_KV_BASE_URL"], "http://127.0.0.1:9")
                if with_movie:
                    self.assertNotIn("-skip-testing:" + movie_case, calls[4])
                    self.assertEqual(envs[4]["TEST_RUNNER_SEIUN_REPORT_MOVIE"], str(movie.resolve()))
                else:
                    self.assertIn("-skip-testing:" + movie_case, calls[4])
                    self.assertNotIn("TEST_RUNNER_SEIUN_REPORT_MOVIE", envs[4])
                self.assertIn("tools/sync-test-server", calls[0])
                self.assertIn("Tests/Regression", calls[1])
                for suite, methods in cases.items():
                    selector = "-only-testing:HoshiReaderUITests/" + suite
                    if selector not in calls[4]:
                        for method in methods:
                            self.assertIn(selector + "/" + method, calls[4])
                self.assertEqual(calls[-1], ["xcrun", "simctl", "delete", "owned-device"])

        fresh = "Test Case '-[HoshiReaderUITests.BookshelfNavigationUITests testAutomaticWelcomeLibrariesAndMangaDeletion]' passed\n** TEST SUCCEEDED **"
        podcast = "\nTest Case '-[HoshiReaderUITests.BookshelfNavigationUITests testPodcastsTabOffersTheReadersOwnRecordingsWithoutALibraryAccount]' passed"
        video = "\nTest Case '-[HoshiReaderUITests.VideoPlayerUITests testVideoTabOffersToAddAVideo]' passed"
        extra = (
            "\nTest Case '-[HoshiReaderUITests.PodcastFilesUITests testJourneyPodcastRenameSaveAndCancelledDeletion]' passed"
            "\nTest Case '-[HoshiReaderUITests.VideoPlayerUITests testBundledVideoResumesAfterMultipleWordLookupsWhileManuallyPaused]' passed"
            "\nTest Case '-[HoshiReaderUITests.VideoPlayerUITests testBundledVideoShowsTheRightFrameOnSuccessivePausedSeeks]' passed"
            "\nTest Case '-[HoshiReaderUITests.ZoomPopupUITests testWelcomeMangaReopensHighlightedWordAfterRotationAndPageTurns]' passed"
        )
        for skip_fresh, media, expected in [(True, podcast + video + extra, 1), (False, podcast + extra, 1),
                                            (False, podcast + video, 1),
                                            (False, video + extra, 1), (False, podcast + video + extra, 0)]:
            with self.subTest(skip_fresh=skip_fresh, media=media), \
                 tempfile.TemporaryDirectory() as directory, contextlib.redirect_stderr(io.StringIO()):
                calls = []
                def run_bundled(command, **kwargs):
                    calls.append(command)
                    if command[0] == "xcodebuild":
                        env = kwargs["env"]
                        self.assertIn("platform=iOS Simulator,id=owned-device", command)
                        self.assertEqual(env["TEST_RUNNER_HOSHI_TEST_BUNDLED_MEDIA"], "1")
                        if "TEST_RUNNER_HOSHI_TEST_FRESH_LIBRARY" in env:
                            self.assertEqual(env["TEST_RUNNER_HOSHI_TEST_FRESH_LIBRARY"], "1")
                            self.assertIn("-only-testing:HoshiReaderUITests/BookshelfNavigationUITests/testAutomaticWelcomeLibrariesAndMangaDeletion", command)
                            kwargs["stdout"].write(fresh.replace("passed", "skipped") if skip_fresh else fresh)
                        else:
                            kwargs["stdout"].write(success + media)
                    return subprocess.CompletedProcess(command, 0)
                with patch.dict(gate.os.environ, {"TEST_RUNNER_HOSHI_TEST_BUNDLED_MEDIA": "1"}), \
                     patch.object(gate, "ROOT", Path(directory)), \
                     patch.object(gate, "sync_server", return_value=contextlib.nullcontext(("http://localhost", "test"))), \
                     patch.object(gate.subprocess, "check_output", side_effect=[json.dumps({"runtimes": [self.runtime()]}), "owned-device"]), \
                     patch.object(gate.subprocess, "run", side_effect=run_bundled):
                    self.assertEqual(gate.main(), expected)
                self.assertEqual(calls.count(["xcrun", "simctl", "uninstall", "owned-device", "com.ristache.seiun"]),
                                 1 if skip_fresh else 2)


class SimulatorReadinessTests(unittest.TestCase):
    def test_boot_waits_for_services_before_returning(self):
        with patch.object(gate.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)) as run:
            gate.boot_simulator("owned-device")
        self.assertEqual([call.args[0] for call in run.call_args_list], [
            ["xcrun", "simctl", "boot", "owned-device"],
            ["xcrun", "simctl", "bootstatus", "owned-device", "-b"],
        ])
        self.assertTrue(all(call.kwargs["check"] for call in run.call_args_list))

    def test_readiness_failure_is_not_ignored(self):
        error = subprocess.CalledProcessError(1, ["xcrun", "simctl", "bootstatus"])
        with patch.object(gate.subprocess, "run", side_effect=[subprocess.CompletedProcess([], 0), error]):
            with self.assertRaises(subprocess.CalledProcessError):
                gate.boot_simulator("owned-device")
