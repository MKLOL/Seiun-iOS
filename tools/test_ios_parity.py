#!/usr/bin/env python3
"""Check an archived tutorial catalog or run the iOS gate on a disposable simulator."""
import argparse
import json
import importlib.util
from contextlib import contextmanager
import os
import re
import shlex
import shutil
from pathlib import Path
import subprocess
import sys
import uuid

ROOT = Path(__file__).resolve().parents[1]


def verify_welcome_assets(catalog):
    """Check the actual Release renditions, independently of the simulator build."""
    assets = json.loads(subprocess.check_output(["assetutil", "--info", str(catalog)], text=True))
    contents = catalog.read_bytes()
    for name in ("SeiunWelcome", "SeiunWelcomeGlossary"):
        source = (ROOT / "Assets.xcassets" / (name + ".dataset") / (name + ".zip")).read_bytes()
        if not source or source not in contents or not any(
            item.get("Name") == name and item.get("AssetType") == "Data"
            and item.get("Data Length") == len(source) for item in assets
        ):
            raise SystemExit(f"error: archived sample missing or different: {name}")
    # The catalog compiler may recompress an image, unlike the two ZIP payloads.
    if not any(item.get("Name") == "SeiunWelcomePreview" and item.get("AssetType") == "Image"
               and item.get("PixelWidth", 0) > 0 and item.get("PixelHeight", 0) > 0 for item in assets):
        raise SystemExit("error: archived sample preview missing or empty: SeiunWelcomePreview")
    print("Verified Seiun Welcome, glossary and preview in", catalog)


def passed_cases(output, required):
    # A filtered run can succeed with zero tests. Match XCTest outcomes only, including
    # the exact bundle, suite and method, so similarly named cases cannot fill the gap.
    required = set(required)
    passed = set()
    for suite, method, outcome in re.findall(
        r"^Test Case '-\[HoshiReaderUITests\.(\w+) (\w+)\]' (passed|skipped|failed)(?:\s|$)", output, re.MULTILINE,
    ):
        case = suite, method
        if outcome == "passed":
            passed.add(case)
        elif case in required:
            return False
    return "** TEST SUCCEEDED **" in output.splitlines() and passed.issuperset(required)


def require_dependencies(*, ui_only=False):
    if not ui_only and importlib.util.find_spec("regex") is None:
        raise RuntimeError(
            "The regression gate requires the pretranslation tool's regex dependency. "
            "Activate a Python virtual environment and run: python -m pip install 'regex>=2024.5.15'"
        )
    tools = ("xcodebuild", "xcrun") if ui_only else ("xcodebuild", "xcrun", "swift", "swiftc", "node")
    missing = [tool for tool in tools if not shutil.which(tool)]
    if missing:
        raise RuntimeError("The full regression gate requires these commands on PATH: " + ", ".join(missing))


def simulator_type(runtimes, family="iPhone", version=None):
    if family not in ("iPhone", "iPhone Duo", "iPad mini", "iPad Pro 11"):
        raise RuntimeError("HOSHI_IOS_DEVICE_FAMILY must be iPhone, iPhone Duo, iPad mini or iPad Pro 11")
    available = sorted(
        (r for r in runtimes if r.get("isAvailable") and ".iOS-" in r["identifier"]),
        key=lambda r: tuple(int(p) for p in r["version"].split(".")), reverse=True,
    )
    for runtime in available:
        if version and runtime["version"] != version:
            continue
        for device in runtime.get("supportedDeviceTypes", []):
            duo = device["identifier"].endswith(".iPhone-Duo")
            if ((family == "iPhone" and device.get("productFamily") == "iPhone" and not duo)
                    or (family == "iPhone Duo" and duo)
                    or (family == "iPad mini" and "iPad-mini" in device["identifier"])
                    or (family == "iPad Pro 11" and "iPad-Pro-11-inch" in device["identifier"])):
                return device["identifier"], runtime["identifier"]
    target = f"iOS {version}" if version else "iOS"
    raise RuntimeError(f"Install an {target} simulator runtime supporting {family} before running the regression gate.")


def boot_simulator(device):
    """Wait for a newly created device's services before Xcode launches the test host."""
    subprocess.run(["xcrun", "simctl", "boot", device], check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    subprocess.run(["xcrun", "simctl", "bootstatus", device, "-b"], check=True,
                   stdout=subprocess.DEVNULL)


@contextmanager
def sync_server():
    """The real local sync server holding the Android corpus, for UI scenarios that sync."""
    sys.path.insert(0, str(ROOT / "Tests/Regression"))
    import test_sync_integration as integration
    server = integration.ServerProcess()
    try:
        server.call("POST", "/_test/load", integration.CORPUS.read_bytes())
        yield server.base, integration.TOKEN
    finally:
        server.stop()


# A standalone run uses the same tests and real application as release QA.
# The local podcast fixture imports the bundled sample audio without playing it.
UI_JOURNEYS = (
    ("BookshelfNavigationUITests", "testJourneyAppearancePickerTabSwitchAndRelaunch"),
    ("BookshelfNavigationUITests", "testJourneyInvalidImportInterruptedThenReopenedWithLargeText"),
    ("BookshelfNavigationUITests", "testJourneyShelfEditorAndSelectionStayReachable"),
    ("BookshelfNavigationUITests", "testSessionDictionaryCardWidthToggleRestoresCustomSize"),
    ("BookshelfNavigationUITests", "testSessionDictionaryClearResetsResultsAndKeepsTyping"),
    ("PodcastTranscriptUITests", "testJourneyPodcastLookupAndCancelHistoryAcrossRepeatedSheets"),
    ("PodcastTranscriptUITests", "testJourneyPodcastTransportAcrossSpeedAppearanceAndRotation"),
    ("PodcastTranscriptUITests", "testSessionPodcastFullWidthDictionaryKeepsPlaybackControlsReachable"),
    ("VideoPlayerUITests", "testJourneyVideoMenusDuringPlayback"),
    ("VideoPlayerUITests", "testJourneyVideoNestedSettingsAndRecentSubtitles"),
    ("VideoPlayerUITests", "testSessionVideoLookupToRotatedReplayAndInterruptedPlayback"),
    ("ZoomPopupUITests", "testJourneyMangaHistoryAndRotatedCrop"),
    ("ZoomPopupUITests", "testJourneyMangaLookupMenusAndBookmarkAfterInterruption"),
    ("ZoomPopupUITests", "testSessionZoomedLookupAcrossFuriganaAndNestedPreview"),
)
RECORDING_JOURNEY = ("PodcastFilesUITests", "testJourneyPodcastRenameSaveAndCancelledDeletion")
MOVIE_JOURNEY = ("VideoPlayerUITests", "testSessionReadWatchAndReturnToBook")


def run_journeys(common, env, movie, family):
    cases = UI_JOURNEYS + (RECORDING_JOURNEY, MOVIE_JOURNEY)
    command = common + ["-only-testing:HoshiReaderUITests/" + "/".join(case) for case in cases]
    # No inherited sync credentials, device acceptance flags or capture destinations.
    clean = {key: value for key, value in env.items() if not key.startswith(("SIMCTL_CHILD_", "TEST_RUNNER_"))}
    clean["TEST_RUNNER_SEIUN_REPORT_MOVIE"] = str(movie.resolve())
    log = ROOT / "build" / ("ui-journeys-" + family.replace(" ", "-") + "-" + uuid.uuid4().hex[:8] + ".log")
    log.parent.mkdir(parents=True, exist_ok=True)
    print(f"Running {len(cases)} UI journeys on {family}. Log at {log}", flush=True)
    with log.open("w") as output:
        result = subprocess.run(command, cwd=ROOT, env=clean, stdout=output, stderr=subprocess.STDOUT,
                                check=False, timeout=1800)
    if result.returncode or not passed_cases(log.read_text(), cases):
        print(f"UI journeys failed or incomplete. See {log}", file=sys.stderr)
        return result.returncode or 1
    print(f"All {len(cases)} UI journeys passed on {family}.")
    return 0


def main(journey_movie=None):
    if journey_movie is not None and (not journey_movie.is_file() or not journey_movie.stat().st_size):
        raise SystemExit("Supply a nonempty local video with sound for --ui-journeys.")
    supplied = os.environ.get("TEST_RUNNER_SEIUN_REPORT_MOVIE") if journey_movie is None else None
    movie = Path(supplied).resolve() if supplied else None
    if movie is not None and (not movie.is_file() or not movie.stat().st_size):
        raise SystemExit("TEST_RUNNER_SEIUN_REPORT_MOVIE must name a nonempty local video with sound.")
    require_dependencies(ui_only=journey_movie is not None)
    listing = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "runtimes", "-j"], text=True))
    family = os.environ.get("HOSHI_IOS_DEVICE_FAMILY", "iPhone")
    device_type, runtime = simulator_type(listing["runtimes"], family, os.environ.get("HOSHI_IOS_RUNTIME"))
    name = "Hoshi regression " + family + " " + uuid.uuid4().hex[:8]
    device = subprocess.check_output(["xcrun", "simctl", "create", name, device_type, runtime], text=True).strip()
    if not device:
        raise RuntimeError("Simulator creation returned no device ID.")
    env = dict(os.environ, HOSHI_IOS_SIMULATOR=name)
    if movie is not None:
        env["TEST_RUNNER_SEIUN_REPORT_MOVIE"] = str(movie)
    else:
        env.pop("TEST_RUNNER_SEIUN_REPORT_MOVIE", None)
    # The release gate always runs the complete hosted suite, regardless of shell test filters.
    env["HOSHI_XCODEBUILD_ARGS"] = (
        "-IDEPackageEnablePrebuilts=NO -onlyUsePackageVersionsFromResolvedFile CODE_SIGN_IDENTITY=- "
        "-parallel-testing-enabled NO -collect-test-diagnostics never"
    )
    try:
        boot_simulator(device)
        common = [
            "xcodebuild", "test", "-project", "Hoshi Reader.xcodeproj", "-scheme", "HoshiReaderUITests",
            "-destination", f"platform=iOS Simulator,id={device}",
            "-derivedDataPath", env.get("HOSHI_DERIVED_DATA", str(ROOT / "build/DD-sim")),
        ] + shlex.split(env["HOSHI_XCODEBUILD_ARGS"])
        if journey_movie is not None:
            return run_journeys(common, env, journey_movie, family)
        for suite in ("tools/sync-test-server", "Tests/Regression"):
            tests = subprocess.run(
                [sys.executable, "-m", "unittest", "discover", "-s", suite, "-v"],
                cwd=ROOT, env=env, check=False,
            )
            if tests.returncode:
                return tests.returncode
        manga_cases = (
            ("ZoomPopupUITests", "testPopupCardsLivePreview"),
            ("ZoomPopupUITests", "testUltraThinActionButtonsStayVisibleAndTappable"),
            ("ZoomPopupUITests", "testSelectionRectStaysNearZoomedMangaTap"),
            ("ZoomPopupUITests", "testLowMangaLookupKeepsTranslateAndCopyOnTheOppositeSide"),
            ("ZoomPopupUITests", "testSavedTranslationHidesCopyOnlyForMatchedBubbleByDefault"),
            ("ZoomPopupUITests", "testSyncedMangaOffersOfflineTranslationAndCopyWithoutProvider"),
            ("ZoomPopupUITests", "testBookshelfCloudSyncShowsCompletionAndErrors"),
            ("ZoomPopupUITests", "testDelayedMangaLookupCannotReappearAfterTurningAwayAndBack"),
            ("ZoomPopupUITests", "testRapidRepeatedMangaWordTapsKeepLookupResponsive"),
            ("ZoomPopupUITests", "testCancelledCropCannotCarryItsSelectionIntoTheNextPage"),
            ("ZoomPopupUITests", "testScreenshotCropProducesPngAfterZoomedPan"),
            ("ZoomPopupUITests", "testHistoryWithManyScreenshotsAndPoisonedTimestampSurvives"),
            ("ZoomPopupUITests", "testMangaBackHasOneCircleAndKeepsItsTapTarget"),
            ("ZoomPopupUITests", "testSwitchingMangaWordsMasksThePreviousDefinitionWhileLookingUp"),
            ("ZoomPopupUITests", "testPinchAndDiagonalPanKeepThePageUntilPinchedBackToFit"),
        ) + tuple(case for case in UI_JOURNEYS if case[0] == "ZoomPopupUITests")
        command = common + [
            "-only-testing:HoshiReaderUITests/PodcastTranscriptUITests",
            "-only-testing:HoshiReaderUITests/StatisticsSyncUITests",
            "-only-testing:HoshiReaderUITests/CloudMangaDownloadUITests",
            "-only-testing:HoshiReaderUITests/BookshelfNavigationUITests",
            "-only-testing:HoshiReaderUITests/VideoPlayerUITests",
        ] + ["-only-testing:HoshiReaderUITests/" + "/".join(case) for case in manga_cases]
        # The cross-tab session opens the supplied file in the normal library.
        # Other player tests can still use their generated clip.
        if movie is None:
            command.append("-skip-testing:HoshiReaderUITests/" + "/".join(MOVIE_JOURNEY))
        if family == "iPhone Duo":
            command.append("-only-testing:HoshiReaderUITests/IPhoneDuoUITests")
        log = ROOT / "build/ios-parity-ui.log"
        log.parent.mkdir(parents=True, exist_ok=True)
        # The hosted sync scenarios leave books in the app's container on this owned simulator; the
        # UI scenarios start from a fresh install, as a reader's first sync would.
        # Uninstalling needs a booted device; booting one that already runs fails harmlessly.
        subprocess.run(["xcrun", "simctl", "boot", device], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        uninstall = ["xcrun", "simctl", "uninstall", device, "com.ristache.seiun"]
        subprocess.run(uninstall, check=True)
        bundled = env.get("TEST_RUNNER_HOSHI_TEST_BUNDLED_MEDIA") == "1"
        env.pop("TEST_RUNNER_HOSHI_TEST_FRESH_LIBRARY", None)
        if bundled:
            command.append("-only-testing:HoshiReaderUITests/" + "/".join(RECORDING_JOURNEY))
            # This case checks all three samples and removes the book. Run it by
            # itself before the other tests import books or delete the welcome media.
            fresh = ("BookshelfNavigationUITests", "testAutomaticWelcomeLibrariesAndMangaDeletion")
            case = "HoshiReaderUITests/" + "/".join(fresh)
            welcome_log = log.with_name("ios-parity-welcome.log")
            with welcome_log.open("w") as output:
                welcome = subprocess.run(
                    common + ["-only-testing:" + case], cwd=ROOT,
                    env=dict(env, TEST_RUNNER_HOSHI_TEST_FRESH_LIBRARY="1"),
                    stdout=output, stderr=subprocess.STDOUT, check=False, timeout=1800,
                )
            if welcome.returncode or not passed_cases(welcome_log.read_text(), [fresh]):
                print(f"Fresh library gate failed. See {welcome_log}", file=sys.stderr)
                return welcome.returncode or 1
            subprocess.run(uninstall, check=True)
            command.append("-skip-testing:" + case)
            command.append("-only-testing:HoshiReaderUITests/ZoomPopupUITests/testWelcomeMangaReopensHighlightedWordAfterRotationAndPageTurns")
        with sync_server() as (base, token), log.open("w") as output:
            # xcodebuild hands TEST_RUNNER_ variables to the UI test runner without the prefix.
            ui_env = dict(env, TEST_RUNNER_HOSHI_KV_BASE_URL=base, TEST_RUNNER_HOSHI_KV_TOKEN=token)
            ui = subprocess.run(command, cwd=ROOT, env=ui_env, stdout=output, stderr=subprocess.STDOUT, check=False, timeout=5400)
        output = log.read_text()
        required = tuple(case for case in UI_JOURNEYS if case[0] != "ZoomPopupUITests") + (
            ("PodcastTranscriptUITests", "testMissingPodcastRecordingKeepsTranscriptWithoutUnrelatedControls"),
            ("PodcastTranscriptUITests", "testTimestampPlaybackWordLookupEnglishAndFollowing"),
            ("PodcastTranscriptUITests", "testReaderAppearanceIsAvailableInsideTranscript"),
            ("PodcastTranscriptUITests", "testPodcastStatisticsTrackTranscriptStudyAndShareReadingLayout"),
            ("StatisticsSyncUITests", "testSyncedActivityStreakControlsRetainedHistoryAndTrends"),
            ("CloudMangaDownloadUITests", "testTappedMangaShowsProgressMovesOntoTheShelfAndOpensAtItsPage"),
            ("BookshelfNavigationUITests", "testEveryTabAndAddMangaStayDirectlyAccessibleInBothOrientations"),
            ("BookshelfNavigationUITests", "testAddMangaOpensFilesAndEPUBRemainsInBookshelfOptions"),
            ("VideoPlayerUITests", "testVideoPlaysAndASubtitleWordOpensTheDictionary"),
            ("CloudMangaDownloadUITests", "testThreeVideoFilesUploadAndReopenWithTranslation"),
            ("VideoPlayerUITests", "testVideoTranslationAndLookupFollowTheCurrentSubtitle"),
            ("VideoPlayerUITests", "testSameCueSeeksCancelDictionaryResumeIntent"),
            ("VideoPlayerUITests", "testTranslationHistoryBrowsesWithoutSeekingAndReplaysEarlierLine"),
            ("VideoPlayerUITests", "testTranslationHistoryKeysStayInsideThePausedPanel"),
            ("VideoPlayerUITests", "testTranslationToolsLeavePausedPlaybackInPlace"),
            ("VideoPlayerUITests", "testEpisodeStatisticsFollowPausedStudyToLibrary"),
            ("VideoPlayerUITests", "testEpisodeHistoryExportAndClearStayInTheFixture"),
            ("VideoPlayerUITests", "testWrappedSubtitleKeepsLookupClearOnRotation"),
            ("VideoPlayerUITests", "testOneTranslationButtonForOverlappingCuesInLandscape"),
            ("VideoPlayerUITests", "testVideoAnkiReturnKeepsLookupAndPlayer"),
            ("VideoPlayerUITests", "testPictureTapsAndManualLookupsResumeTheSamePlayer"),
            ("VideoPlayerUITests", "testReportingFromThePlayerPausesAndAllowsManualResume"),
            ("BookshelfNavigationUITests", "testMangaLinkImportRejectsUntrustedURLBeforeDownloading"),
            ("BookshelfNavigationUITests", "testFirstLaunchOpensRealTutorialAndKeepsPrivateControlsHidden"),
            ("BookshelfNavigationUITests", "testBooksOpensThreePageWelcomeWithoutSetup"),
            ("BookshelfNavigationUITests", "testCreditsAndBookSyncAccountLinks"),
            ("BookshelfNavigationUITests", "testSettingsDestinationsRemainReachable"),
            ("BookshelfNavigationUITests", "testAdvancedDestinationsAndShelfManagement"),
        ) + manga_cases
        if movie is not None:
            required += (MOVIE_JOURNEY,)
        if bundled:
            required += (
                RECORDING_JOURNEY,
                ("BookshelfNavigationUITests", "testPodcastsTabOffersTheReadersOwnRecordingsWithoutALibraryAccount"),
                ("VideoPlayerUITests", "testVideoTabOffersToAddAVideo"),
                ("VideoPlayerUITests", "testBundledVideoResumesAfterMultipleWordLookupsWhileManuallyPaused"),
                ("VideoPlayerUITests", "testBundledVideoShowsTheRightFrameOnSuccessivePausedSeeks"),
                ("ZoomPopupUITests", "testWelcomeMangaReopensHighlightedWordAfterRotationAndPageTurns"),
            )
        if family == "iPhone Duo":
            required += tuple(("IPhoneDuoUITests", name) for name in (
                "testBookshelfTabsNavigationAndRotationAcrossFoldAndUnfold",
                "testDictionarySearchPreservesInputAcrossLiveFoldAndUnfold",
                "testMangaReaderAndPopupSurviveLiveFoldUnfoldAndRotation",
                "testVideoPlayerRotationAndLiveFoldUnfold",
                "testPodcastTranscriptAndControlsSurviveLiveFoldUnfold",
                "testScrollingBookKeepsItsPlaceInsideALongParagraphAcrossFold",
                "testBookFillsTheInnerDisplayAfterUnfolding",
                "testPopupCardSettingsFollowALiveFold",
                "testGoToPageKeepsItsKeyboardAcrossFold",
            ))
        if ui.returncode or not passed_cases(output, required):
            print(f"iOS UI regression gate failed; see {log}", file=sys.stderr)
            return ui.returncode or 1
        return 0
    finally:
        # Never erase, replace, or select a developer's existing simulator.
        subprocess.run(["xcrun", "simctl", "shutdown", device], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        subprocess.run(["xcrun", "simctl", "delete", device], check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--ui-journeys", type=Path, metavar="MOVIE",
                      help="test app menus on a disposable simulator using a local clip with sound (60s or longer recommended)")
    mode.add_argument("--verify-welcome-assets", type=Path, metavar="Assets.car",
                        help="verify the archived welcome assets without running a simulator")
    args = parser.parse_args()
    if args.verify_welcome_assets is not None:
        verify_welcome_assets(args.verify_welcome_assets)
        raise SystemExit(0)
    raise SystemExit(main(args.ui_journeys))
