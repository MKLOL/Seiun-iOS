"""Exercise the iPhone runner with a fake app bundle and no Apple tools or device."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("iphone_runner", ROOT / "tools/test_iphone.py")
runner = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runner)

QA = "com.ristache.seiun.qa.Hoshi-Reader"
PHONE = "00000000-ABCDEF0123456789"


def result(name, status="passed"):
    suite, method = name.split("/")
    return f"Test Case '-[HoshiReaderTests.{suite} {method}]' {status} (0.100 seconds).\n"


class SelectionTests(unittest.TestCase):
    def test_only_explicit_existing_cases_include_the_device_regressions(self):
        self.assertEqual(len(runner.TESTS), len(set(runner.TESTS)))
        self.assertLessEqual({
            "AnkiAudioTests/testAnkiMobileCanReadBothClipsEvenAfterAnotherDraft",
            "LocalVideoInteractionTests/testImportedVideosResumeAfterPausedSeeksAndRateChanges",
            "LocalVideoInteractionTests/testTimestampGapFollowsLiveOutputButCannotAdvanceAcrossPausesOrStalls",
            "VideoPlaybackTests/testMovingClockCannotSaveUnwatchedProgressWhileBothOutputsStall",
            "PodcastTranscriptPlaybackTests/testPaused48kHzSampleBoundaryKeepsExactCueUntilPlaybackResumes",
            "PodcastTranscriptPlaybackTests/testPausedFractionalTimestampKeepsItsHighlightThroughRapidSeeksAndReopening",
            "VideoPlaybackTests/testPausedFiveSecondJumpsKeepPictureAndSoundMoving",
            "VideoPlaybackTests/testPausedPreviewOnlyRepositionsTheNextExplicitPlay",
            "VideoPlaybackTests/testResumeWaitsForPlayDispatchDuringAudioActivation",
            "VideoPlaybackTests/testSubtitleSizeStaysWithinCurrentBuildRange",
            "WelcomeMangaInteractionTests/testSyntheticRapidMangaTapsRejectDelayedHighlightsAfterProcessLoss",
        }, set(runner.TESTS))
        self.assertNotIn("DeviceAcceptanceTests/testARecordingGoesToICloudAndComesBack", runner.TESTS)
        sources = [path.read_text() for path in (ROOT / "Tests/Integration").glob("*.swift")]
        for name in set(runner.TESTS + runner.VIDEO_TESTS + runner.MAC_STUDY_TESTS):
            with self.subTest(selector=name):
                self.assertRegex(name, r"^\w+Tests/test\w+$")
                suite, method = name.split("/")
                self.assertTrue(any(f"class {suite}:" in s and f"func {method}(" in s for s in sources))

    def test_synthetic_suites_keep_player_checks_shared_and_window_checks_separate(self):
        shared, private = set(runner.VIDEO_TESTS), set(runner.MAC_STUDY_TESTS)
        self.assertEqual(len(shared), len(runner.VIDEO_TESTS))
        self.assertEqual(len(private), len(runner.MAC_STUDY_TESTS))
        self.assertTrue(shared.isdisjoint(private))
        self.assertTrue({
            "VideoPlaybackTests/testAnUnknownVideoDurationDoesNotTurnAnInterruptionIntoCompletion",
            "VideoPlaybackTests/testFrozenOrMissingPictureFailsDespiteMovingAudioAndClock",
            "VideoPlaybackTests/testRapidSeekBurstsKeepLastTargetAndMotion",
            "VideoPlaybackTests/testPauseRightAfterReplayingFromTheEndStopsTheDecoder",
            "VideoPlaybackTests/testUnexpectedLocalStopKeepsPositionUntilExplicitPlay",
            "VideoPlaybackTests/testUnexpectedStopDuringStudyKeepsPositionAcrossBackground",
            "VideoPlaybackTests/testRetiringMovieCannotStealOrDetachNewDrawable",
            "VideoPlaybackTests/testUnresponsivePlayNeverRestartsOrOverwritesThePendingSeek",
        }.issubset(shared))
        self.assertTrue({
            "RuntimeRegressionTests/testPlaybackTraceStartsWithTheHostAndPersistsOnlyDecoderDiagnostics",
            "StudyMarksTests/testAnkiTimingRejectsOutsideAndOverlongCuesButKeepsPartialLines",
            "StudyMarksTests/testInvalidTimingAllowsBookmarksButNoReviewOrQueue",
            "StudyMarksTests/testTimingRepairRequiresConfirmationAndPreservesUncertainEntries",
            "StudyMarksTests/testSavedLessonRepairsTimingOnlyForTheMatchingMovieAndTrack",
            "StudyWordLookupTests/testShortStudyHistoryStaysVisibleWhenWindowExpands",
            "VideoPlaybackTests/testSavedLessonHoldNeverDisplacesAUserSeekOrSendsAPausedPreview",
            "VideoPlaybackTests/testPlayAfterLongSavedLessonPauseKeepsMovieAndSoundMoving",
            "StudyWordLookupTests/testStudyWindowAcquiresKeyboardWhenActivatedAndRespectsSearchFocus",
            "StudyMarksTests/testSavedStudySearchExcludesHiddenAndUncertainWordsFromExport",
            "StudyMarksTests/testPinnedStudyLineCannotMoveToAnotherMovieTrackOrSnapshot",
        }.issubset(private))
        self.assertFalse(any("/testMacStudy" in name or name.startswith("StudyMarksTests/") for name in shared))

    def test_retry_cannot_hide_a_failed_or_skipped_playback_case(self):
        case = "VideoPlaybackTests/testPauseRightAfterReplayingFromTheEndStopsTheDecoder"
        for outcome in ("failed", "skipped"):
            with self.subTest(outcome=outcome), self.assertRaisesRegex(RuntimeError, re.escape(case)):
                runner.verify(result(case, outcome) + result(case), [case])
        runner.verify(result("OtherTests/testUnselected", "failed") + result(case), [case])

    def test_only_exact_passing_xctest_results_count(self):
        first, *rest = runner.TESTS
        other = "".join(map(result, rest))
        runner.verify(other + result(first))
        for line in ("", result(first, "started"), result(first, "failed"), result(first, "skipped"),
                     result(first + "Extra"), result(first).replace("HoshiReaderTests.", "OtherTests."),
                     "diagnostic: " + result(first)):
            with self.subTest(line=line), self.assertRaisesRegex(RuntimeError, re.escape(first)):
                runner.verify(other + result(rest[0]) + line + "** TEST SUCCEEDED **\n")


class IPhoneRunnerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.derived = self.root / "derived data"
        self.clips = [self.root / "A movie.MP4", self.root / "Other.mkv"]
        for file in [*self.clips, self.root / "adjacent.mov", self.root / "poster.jpg", self.root / "Other.srt"]:
            file.write_bytes(file.name.encode())
        self.bundle = QA
        self.installed = []
        self.actions = []
        self.fail_action = None
        self.log = "".join(map(result, runner.TESTS)) + "** TEST SUCCEEDED **\n"

    def test_stage_preserves_order_and_only_copies_explicit_videos(self):
        folder = self.root / "selected"
        runner.stage(self.clips, folder)
        self.assertEqual({p.name: p.read_bytes() for p in folder.iterdir()},
                         {"001.mp4": b"A movie.MP4", "002.mkv": b"Other.mkv"})
        self.assertTrue(all(p.exists() for p in self.clips))

    def test_stage_rejects_missing_first_mp4_and_nonvideo_inputs(self):
        for i, files in enumerate([[], self.clips[::-1], [self.root / "missing.mp4"],
                                   [*self.clips, self.root / "Other.srt"], [*self.clips, self.root]]):
            with self.subTest(files=files), self.assertRaises(ValueError):
                runner.stage(files, self.root / str(i))

    def invoke(self, device=PHONE, mode=None):
        args = ["test_iphone.py", "--device", device, "--derived-data", str(self.derived)]
        self.mode = mode
        self.tests = runner.TESTS
        if mode:
            args += ["--video-regressions", mode]
            self.tests = runner.VIDEO_TESTS + (runner.MAC_STUDY_TESTS if mode == "mac-study" else [])
            self.log = "".join(map(result, self.tests)) + "** TEST SUCCEEDED **\n"
        else:
            args += ["--clips", *map(str, self.clips)]
        with patch.object(sys, "argv", args), patch.object(runner, "run", side_effect=self.command), \
                patch.object(subprocess, "Popen", side_effect=AssertionError("Unexpected external process")), \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            runner.main()

    def command(self, *args, **kwargs):
        def value(flag):
            return args[args.index(flag) + 1]

        if args[0] == "xcrun":
            self.assertEqual(args[:3], ("xcrun", "devicectl", "device"))
            self.assertEqual(value("--device"), PHONE)
            action = args[3]
        else:
            action = args[1] if args[0] == "xcodebuild" else args[0]
        self.actions.append(action)
        if action == self.fail_action:
            if action == "test-without-building":
                kwargs["stdout"].write(self.log)
            raise subprocess.CalledProcessError(65, args)
        app = self.derived / "Build/Products/Debug-iphoneos/Seiun.app"
        if action in ("build-for-testing", "test-without-building"):
            self.assertEqual(any("SEIUN_MAC_BUILD" in str(a) for a in args), self.mode == "mac-study")
            if self.mode:
                self.assertEqual(value("-jobs"), "1")
        if action == "build-for-testing":
            self.assertEqual(value("-configuration"), "Debug")
            self.assertEqual(value("-destination"), f"platform=iOS,id={PHONE}")
            config = Path(value("-xcconfig")).read_text()
            self.assertIn("PRODUCT_BUNDLE_IDENTIFIER = com.ristache.seiun.qa.", config)
            entitlements = next(s.split("=", 1)[1].strip() for s in config.splitlines()
                                if s.startswith("CODE_SIGN_ENTITLEMENTS"))
            self.assertEqual(plistlib.loads(Path(entitlements).read_bytes()), {})
            app.mkdir(parents=True, exist_ok=True)
            (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": self.bundle}))
        elif action == "info":
            self.assertEqual(value("--bundle-id"), QA)
            Path(value("--json-output")).write_text(json.dumps({"result": {"apps": self.installed}}))
        elif action == "codesign":
            self.assertIn("--verify", args)
            self.assertEqual(Path(args[-1]), app)
        elif action == "install":
            self.assertEqual(Path(args[5]), app)
        elif action == "copy":
            self.assertEqual(value("--domain-identifier"), QA)
            self.assertEqual(value("--destination"), "Library/Caches/SeiunTestClips")
            self.staged = Path(value("--source"))
            self.assertEqual(sorted(p.name for p in self.staged.iterdir()), ["001.mp4", "002.mkv"])
        elif action == "test-without-building":
            self.assertEqual(value("-destination"), f"platform=iOS,id={PHONE}")
            self.assertCountEqual([a for a in args if str(a).startswith("-only-testing")],
                                  [f"-only-testing:HoshiReaderTests/{name}" for name in self.tests])
            env = kwargs["env"]
            self.assertEqual(env["TEST_RUNNER_HOSHI_DEVICE_ACCEPTANCE"], "1")
            self.assertEqual(env["TEST_RUNNER_HOSHI_TEST_VIDEO_AUDIO"], "0")
            if self.mode:
                self.assertNotIn("TEST_RUNNER_SEIUN_REPORT_MOVIE", env)
                self.assertNotIn("TEST_RUNNER_HOSHI_VIDEO_PLAYBACK_DIRECTORY", env)
                self.assertNotIn("TEST_RUNNER_SEIUN_EXPECTED_CLIPS", env)
                self.assertNotIn("TEST_RUNNER_SEIUN_EXTERNAL_CLIPS_ONLY", env)
            else:
                self.assertEqual(env["TEST_RUNNER_SEIUN_EXTERNAL_CLIPS_ONLY"], "1")
                self.assertEqual(env["TEST_RUNNER_SEIUN_EXPECTED_CLIPS"], "2")
            kwargs["stdout"].write(self.log)
        elif action == "uninstall":
            self.assertEqual(args[4:6], ("app", QA))
        else:
            self.fail(f"Unexpected tool call {action}")
        return subprocess.CompletedProcess(args, 0)

    def test_synthetic_run_ignores_real_movie_environment(self):
        with patch.dict(runner.os.environ, {
            "TEST_RUNNER_SEIUN_REPORT_MOVIE": "/unrelated.mov",
            "TEST_RUNNER_HOSHI_VIDEO_PLAYBACK_DIRECTORY": "/elsewhere",
            "TEST_RUNNER_SEIUN_EXTERNAL_CLIPS_ONLY": "1",
            "TEST_RUNNER_SEIUN_EXPECTED_CLIPS": "4",
        }):
            self.invoke(mode="mac-study")
        self.assertNotIn("copy", self.actions)

    def test_generated_video_suite_has_no_clip_transfer_or_mac_flag(self):
        self.invoke(mode="ios")
        self.assertNotIn("copy", self.actions)
        self.assertEqual(self.actions[-1], "uninstall")
        self.assertIn("VideoPlaybackTests/testPausedFiveSecondJumpsKeepPictureAndSoundMoving", self.tests)
        self.assertTrue(set(runner.MAC_STUDY_TESTS).isdisjoint(self.tests))

    def test_only_explicit_study_mode_adds_mac_cases(self):
        self.invoke(mode="mac-study")
        self.assertNotIn("copy", self.actions)
        self.assertEqual(self.actions[-1], "uninstall")
        self.assertEqual(len(set(self.tests)), len(self.tests))
        self.assertIn("VideoPlaybackTests/testMacStudyHistoryTracksForwardAndBackwardJumpsUnderASign", self.tests)

    def test_success_uses_and_removes_only_disposable_bundle(self):
        self.invoke()
        self.assertEqual(self.actions, ["build-for-testing", "info", "codesign", "install", "copy",
                                        "test-without-building", "uninstall"])
        self.assertFalse(self.staged.exists())

    def test_simulator_identifier_stops_before_build(self):
        with self.assertRaises(SystemExit):
            self.invoke("12345678-1234-1234-1234-123456789ABC")
        self.assertEqual(self.actions, [])

    def test_release_bundle_is_never_installed_or_removed(self):
        self.bundle = "com.ristache.seiun"
        with self.assertRaises(RuntimeError):
            self.invoke()
        self.assertEqual(self.actions, ["build-for-testing"])

    def test_preexisting_qa_installation_is_never_touched(self):
        self.installed = [{"bundleIdentifier": QA}]
        with self.assertRaises(RuntimeError):
            self.invoke()
        self.assertEqual(self.actions, ["build-for-testing", "info"])

    def test_failed_install_does_not_claim_ownership(self):
        self.fail_action = "install"
        with self.assertRaises(subprocess.CalledProcessError):
            self.invoke()
        self.assertNotIn("uninstall", self.actions)

    def test_copy_failure_removes_only_owned_installation(self):
        self.fail_action = "copy"
        with self.assertRaises(subprocess.CalledProcessError):
            self.invoke()
        self.assertEqual(self.actions[-2:], ["copy", "uninstall"])
        self.assertEqual(self.actions.count("uninstall"), 1)

    def test_test_process_failure_reports_the_missing_case_and_cleans_up(self):
        self.fail_action = "test-without-building"
        self.log = result(runner.TESTS[0], "failed") + "".join(map(result, runner.TESTS[1:]))
        with self.assertRaisesRegex(RuntimeError, re.escape(runner.TESTS[0])):
            self.invoke()
        self.assertEqual(self.actions[-2:], ["test-without-building", "uninstall"])

    def test_nonzero_exit_after_passing_cases_is_not_success(self):
        self.fail_action = "test-without-building"
        with self.assertRaisesRegex(RuntimeError, "device-checks.log"):
            self.invoke()
        self.assertEqual(self.actions[-2:], ["test-without-building", "uninstall"])

    def test_successful_command_with_a_skip_still_fails_and_cleans_up(self):
        self.log = self.log.replace(result(runner.TESTS[0]), result(runner.TESTS[0], "skipped"))
        with self.assertRaises(RuntimeError):
            self.invoke()
        self.assertEqual(self.actions[-2:], ["test-without-building", "uninstall"])
        self.assertFalse(self.staged.exists())


if __name__ == "__main__":
    unittest.main()
