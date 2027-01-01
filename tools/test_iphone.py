#!/usr/bin/env python3
"""Run the offline Seiun smoke tests on a paired iPhone, isolated from the user's installation."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BUNDLE = "com.ristache.seiun.qa.Hoshi-Reader"
TESTS = """
AiRequestLifetimeTests/testScreenshotHistoryDisplayPreservesOrderAndCancelsWithoutRewritingSync
AnkiAudioTests/testAnkiMobileCanReadBothClipsEvenAfterAnotherDraft
AnkiAudioTests/testDeckChoiceFillsExpandedLapisAndExportsTwoSounds
AnkiAudioTests/testManualFieldsSurviveDeckChangeRefreshSavedHistoryAndResetToEmpty
AnkiAudioTests/testMissingProviderFallsBackToAppleAndKeepsTheOriginalSentence
AnkiAudioTests/testVideoFrameTemplatesAndFailedUploads
DeviceAcceptanceTests/testTheSampleRecordingIsTranscribedOnThisDevice
DictionaryRankingParityTests/testRapidMangaLookupsDiscardRemovedCardsAndStaleHighlights
LocalVideoInteractionTests/testImportedVideosResumeAfterPausedSeeksAndRateChanges
LocalVideoInteractionTests/testResumeKeepsThePresentedTimeThroughShortDecoderCorrections
LocalVideoInteractionTests/testTimestampGapFollowsLiveOutputButCannotAdvanceAcrossPausesOrStalls
LocalVideoInteractionTests/testSentenceAudioOnlyIncludesTheSelectedPodcastLine
DictionaryRankingParityTests/testDictionaryStringsPreserveUTF8AndEmbeddedNuls
MangaOCRTests/testMangaCropCanRetryAnEmptySelectionAndExportRealPixels
MangaOCRTests/testMangaCropIgnoresDuplicateConfirmationAndLatePixelsAfterCancellation
MangaOCRTests/testMangaCropRejectsOutgoingPageUntilTheNewSpreadLoads
MangaOCRTests/testScreenshotCropMatchesDisplayedPixelsForAllPhotoOrientations
PodcastTranscriptAppearanceTests/testFollowAndRewindDuringLeadingSilenceReturnToTopWithoutHighlightingEarly
PodcastTranscriptAppearanceTests/testIndependentReadingPositionSurvivesTranscriptProcessLoss
PodcastTranscriptAppearanceTests/testRapidTranscriptTapsRecordEveryBaseTextOffsetBeforeLookupCancellation
PodcastTranscriptPlaybackTests/testFinishedRecordingKeepsTheLastLineAndBackSkipButResumesFromZero
PodcastTranscriptPlaybackTests/testOriginalAndLessonResumeIndependentlyAndTimestampStartsOriginal
PodcastTranscriptPlaybackTests/testPausedFractionalTimestampKeepsItsHighlightThroughRapidSeeksAndReopening
PodcastTranscriptPlaybackTests/testPaused48kHzSampleBoundaryKeepsExactCueUntilPlaybackResumes
PodcastTranscriptPlaybackTests/testPausedScrubToEndRestartsRecordingOnFirstPlayPress
PodcastTranscriptPlaybackTests/testVideoSpeechBreaksAtCommaAndKeepsClosingMarksTogether
PodcastTranscriptPlaybackTests/testVideoSpeechSplitsSlowSpeechAtPauseWithoutSplittingTimedRuns
PodcastTranscriptPlaybackTests/testVideoSpeechWrapsVeryLongRunsWithoutLosingTextOrLeavingTinyTails
PodcastTranscriptPlaybackTests/testVideoSpeechDelayPreservesShortRepliesAndTheEndOfTheMovie
PodcastTranscriptPlaybackTests/testVideoSpeechOnlyRetriesBoundedAudibleGapsInTheMiddle
PodcastTranscriptPlaybackTests/testVideoSpeechRecoveryRejectsDuplicateAndOverlappingContext
PodcastTranscriptPlaybackTests/testVideoSpeechSecondPassFailurePreservesFirstPassButHonorsCancellation
PodcastTranscriptPlaybackTests/testAppleVideoTranscriptionRequiresOptInAndPreservesManualTracks
PodcastTranscriptPlaybackTests/testVideoSpeechRetryReadsOnlySelectedPCMAtDifferentOutputRate
PodcastTranscriptPlaybackTests/testVideoSpeechBreakCannotOverlapAnEarlierLongRun
PopupCardStyleTests/testLinkCallbacksStartingInReverseOrderKeepTheNewestTap
PopupCardStyleTests/testNestedLookupPaintsAtomicallyAndResumesInterruptedHistory
ReaderLifetimeTests/testPagedReaderReturnsToItsPageWhenThePageProcessEndsAndADeadPageCannotTurnTheChapter
RuntimeRegressionTests/testMangaSchemeProxyRoutesLateStopsToOriginalReceiverAndRetiresCompletedTasks
RuntimeRegressionTests/testMangaWebViewPoolReusesCleanViewsAndKeepsActiveReadersIndependent
VideoPlaybackTests/testEpisodeActivitySurvivesReactivationRecoveryAndStudyingTheLastLine
VideoPlaybackTests/testEpisodeJournalPersistsEveryInteractionWithoutTextOrDuplicateCheckpoints
VideoPlaybackTests/testEpisodeJournalStorageAndLosslessExport
VideoPlaybackTests/testEpisodeTimeCountsLongPausesExcludesInactiveAndFreezesFirstFinish
VideoPlaybackTests/testFrameTranslationWithoutSubtitlesUsesOnlyTheOriginalPausedVideo
VideoPlaybackTests/testMediaTimelineSplitsMidnightAndKeepsPodcastAndVideoHistoriesIndependent
VideoPlaybackTests/testPausedFiveSecondJumpsKeepPictureAndSoundMoving
VideoPlaybackTests/testPausedPreviewOnlyRepositionsTheNextExplicitPlay
VideoPlaybackTests/testResumeWaitsForPlayDispatchDuringAudioActivation
VideoPlaybackTests/testSubtitleSizeStaysWithinCurrentBuildRange
VideoPlaybackTests/testMovingClockCannotSaveUnwatchedProgressWhileBothOutputsStall
VideoPlaybackTests/testPlayKeepsThePlaceWhenThePausedPreviewStopsByItself
VideoPlaybackTests/testSnapshotWithMissingVideoOutputFailsWithoutCrashing
VideoPlaybackTests/testStudyDuringCallCancelsAutomaticResumeAndFastTogglesKeepPlaying
VideoPlaybackTests/testStudyResumeRetriesOneMissedPlayOnlyWhileStillPaused
VideoPlaybackTests/testVideoPausesWhenHeadphonesAreRemovedAndResumesOnlyAfterAnInterruptionThatStoppedIt
VideoPlaybackTests/testVideoPopupDismissalRespectsHeadphoneRemovalAndInterruptions
VideoPlaybackTests/testSubtitleLookupSurvivesReloadAndRejectsStaleAnswers
VideoPlaybackTests/testSubtitleReturnsAfterItsPageProcessEnds
VideoPlaybackTests/testSubtitleTapBuildsTheLookupFromTheTappedCharacter
VideoPlaybackTests/testSubtitleWrapWithReadings
VideoPlaybackTests/testTranslationBrowserKeepsCompletedDialogueUnderALingeringSign
VideoPlaybackTests/testTranslationBrowserReplaysVisibleLineOlderThanHistoryWindow
VideoPlaybackTests/testTranslationCardUsesTabletWidthAndStaysInsidePhone
VideoPlaybackTests/testVideoAnkiCapturesOnlyThePausedCueAndDoesNotMovePlayer
VideoPlaybackTests/testVideoAnkiRejectsChangesWithinTheSamePausedCue
VideoPlaybackTests/testVideoAnkiHandoffIsOneShotAndPreservesOnlyHealthyPausedFrames
VideoPlaybackTests/testVideoAnkiJPEGCropsDisplayedPixelsForAllOrientations
VideoPlaybackTests/testVideoAnkiJPEGKeepsOnlyTheSelectedPicture
VideoPlaybackTests/testVideoAnkiReturnDoesNotResumeOverAnotherAudioOwnerOrHeadphoneRemoval
WelcomeMangaInteractionTests/testSyntheticRapidMangaTapsRejectDelayedHighlightsAfterProcessLoss
""".split()


# Self-contained hosted tests for either compilation of the player. The second
# group also checks the detached panel's model and keyboard focus in temporary UIWindows.
VIDEO_TESTS = """
VideoPlaybackTests/testAnUnknownVideoDurationDoesNotTurnAnInterruptionIntoCompletion
VideoPlaybackTests/testFrozenOrMissingPictureFailsDespiteMovingAudioAndClock
VideoPlaybackTests/testSeekingToTheEndWhilePlayingCanReplayFromZero
VideoPlaybackTests/testUnexpectedLocalStopKeepsPositionUntilExplicitPlay
VideoPlaybackTests/testUnexpectedStopDuringStudyKeepsPositionAcrossBackground
VideoPlaybackTests/testPlayDuringEarlyTeardownPreservesThePausedPosition
VideoPlaybackTests/testRetiringMovieCannotStealOrDetachNewDrawable
VideoPlaybackTests/testPausedFrameTranslationExpiresEvenIfASeekReturnsToTheSameTime
VideoPlaybackTests/testOldSurfaceIsRejectedWhenTheSameMovieReopens
VideoPlaybackTests/testUnresponsivePlayNeverRestartsOrOverwritesThePendingSeek
VideoPlaybackTests/testSeekAfterEarlyStopStartsOnlyOnePausedReplacement
VideoPlaybackTests/testRapidSeekBurstsKeepLastTargetAndMotion
VideoPlaybackTests/testPlayStartsWhenTheOldPlayerNeverReportsThatItStopped
VideoPlaybackTests/testStuckTeardownRestartsAtTheRequestedPausedFrame
VideoPlaybackTests/testPauseRightAfterReplayingFromTheEndStopsTheDecoder
VideoPlaybackTests/testFinishedVideoStartsOverOnTheFirstPlayAfterLeavingTheApp
VideoPlaybackTests/testUnreadableVideoReleasesAudioAndAllowsAnotherMovieToPlay
VideoPlaybackTests/testPlayTriesAgainAfterACopiedVideoCouldNotBeOpened
VideoPlaybackTests/testFrameTranslationWithoutSubtitlesUsesOnlyTheOriginalPausedVideo
VideoPlaybackTests/testStudyDuringCallCancelsAutomaticResumeAndFastTogglesKeepPlaying
VideoPlaybackTests/testVideoPausesWhenHeadphonesAreRemovedAndResumesOnlyAfterAnInterruptionThatStoppedIt
VideoPlaybackTests/testVideoPopupDismissalRespectsHeadphoneRemovalAndInterruptions
VideoPlaybackTests/testVideoAnkiHandoffIsOneShotAndPreservesOnlyHealthyPausedFrames
VideoPlaybackTests/testSubtitleLookupSurvivesReloadAndRejectsStaleAnswers
VideoPlaybackTests/testVideoCoordinatesAudioOwnershipWithOtherPlayers
VideoPlaybackTests/testAddedVideoPlaysWithItsSubtitlesAndKeepsItsPlace
VideoPlaybackTests/testEditedMovieKeepsItsClockThroughCutsAndBackwardSeek
VideoPlaybackTests/testPodcastAndVideoHandoffRejectsStaleLookupAndInterruptionResumes
VideoPlaybackTests/testVideoAnkiReturnDoesNotResumeOverAnotherAudioOwnerOrHeadphoneRemoval
VideoPlaybackTests/testPendingBlackBarScanCannotOverrideANewerPresetOrSession
VideoPlaybackTests/testVideoFrameSelectionClampsReverseDragsAndIgnoresAccidentalTaps
VideoPlaybackTests/testVideoFrameRecognitionUsesOnlyTheSelectedPixelsAndKeepsLineBreaks
VideoPlaybackTests/testPlayKeepsThePlaceWhenThePausedPreviewStopsByItself
VideoPlaybackTests/testStudyPauseSlowsPollingAndResumesAtFullSpeedOnSeekAndPlay
VideoPlaybackTests/testVideoIdleTimerSharesOwnershipWithScreenAwake
VideoPlaybackTests/testVideoCardsLeaveTheWholeCaptionViewportClear
VideoPlaybackTests/testADriveIsGivenBackWhenThePlayerNeverReportsThatItStopped
VideoPlaybackTests/testInterruptedPlayRetainsOnlyAnUnstartedPreview
VideoPlaybackTests/testSeekTimeoutAndReplacementClearPreviewRetry
VideoPlaybackTests/testStaleLinkRemovalCannotDeleteAReimportedCopy
VideoPlaybackTests/testStaleLinkRemovalCannotRemoveAReplacementBookmark
VideoPlaybackTests/testRemovalJournalReplaysOnlyUnreferencedOwnedFiles
VideoPlaybackTests/testRemovalJournalSkipsReadOnlyAndDamagedSnapshots
VideoPlaybackTests/testVideoRecoveryAndSweepRespectFileOwnership
VideoPlaybackTests/testLegacyVideoRemovalProtectsUnknownFilesAndRecognizesExtensionlessImports
VideoPlaybackTests/testFailedVideoUnlinkRestoresRowAndClearsRemovalJournal
VideoPlaybackTests/testMissedPlayRetriesThePairedPreviewSeekOnlyOnce
VideoPlaybackTests/testRestoredExternalPreviewStopDoesNotReportDisconnect
VideoPlaybackTests/testRemovalPreservesVideoAndSubtitlesWhenTheIndexCannotCommit
VideoPlaybackTests/testReplacingPictureScanWaitsForPriorDecoderTeardown
VideoPlaybackTests/testVideoAnkiJPEGKeepsOnlyTheSelectedPicture
VideoPlaybackTests/testPausedFiveSecondJumpsKeepPictureAndSoundMoving
VideoPlaybackTests/testResumeWaitsForPlayDispatchDuringAudioActivation
VideoPlaybackTests/testPausedPreviewOnlyRepositionsTheNextExplicitPlay
VideoPlaybackTests/testStudyResumeRetriesOneMissedPlayOnlyWhileStillPaused
VideoPlaybackTests/testMovingClockCannotSaveUnwatchedProgressWhileBothOutputsStall
LocalVideoInteractionTests/testResumeKeepsThePresentedTimeThroughShortDecoderCorrections
LocalVideoInteractionTests/testTimestampGapFollowsLiveOutputButCannotAdvanceAcrossPausesOrStalls
VideoPlaybackTests/testPausedSubtitleStepsKeepCloselySpacedBoundariesWithDelay
VideoPlaybackTests/testSubtitleSizeStaysWithinCurrentBuildRange
VideoPlaybackTests/testTranslationButtonTracksWidestCueWithoutShrinkingShortLinesTwice
VideoPlaybackTests/testTranslationCardUsesTabletWidthAndStaysInsidePhone
VideoPlaybackTests/testTranslationCardFitsBesideRaisedSubtitleInShortWindow
VideoPlaybackTests/testModalCommandsRouteReturnAndKeypadEnterButNeverTransportSeek
VideoPlaybackTests/testTranslationHistoryOpensOnExactDelayedCueTransition
VideoPlaybackTests/testTranslationBrowserLimitsHistoryTo36AndKeepsActiveOverlaps
VideoPlaybackTests/testTranslationBrowserKeepsCompletedDialogueUnderALingeringSign
VideoPlaybackTests/testTranslationBrowserReplaysVisibleLineOlderThanHistoryWindow
VideoPlaybackTests/testStudyNotesPreserveVocabularyLinesAndRemoveRemoteLinks
VideoPlaybackTests/testANoteBelowTheWordTableIsNotItsLastRow
VideoPlaybackTests/testSavedVideoTranslationsRespectIdentityImportPriorityAndHistory
VideoPlaybackTests/testLocalSubtitleTranslationCancelsResumesAndProtectsImportedLines
VideoGrammarTests/testMatchesFullRawSubtitleIncludingTableAndPreservesLineContext
VideoGrammarTests/testRejectsBrokenReferencesWrongEpisodeAndUntrustedLibraryContent
VideoGrammarTests/testUnavailableOptionalNotesDoNotRetryEachTimeALineIsOpened
""".split()
MAC_STUDY_TESTS = """
StudyMarksTests/testLateMovieDurationRevalidatesWithoutChangingSavedAudioOrTranslation
RuntimeRegressionTests/testPlaybackTraceStartsWithTheHostAndPersistsOnlyDecoderDiagnostics
StudyMarksTests/testAnkiTimingRejectsOutsideAndOverlongCuesButKeepsPartialLines
StudyMarksTests/testInvalidTimingAllowsBookmarksButNoReviewOrQueue
StudyMarksTests/testTimingRepairRequiresConfirmationAndPreservesUncertainEntries
StudyMarksTests/testSavedLessonRepairsTimingOnlyForTheMatchingMovieAndTrack
VideoPlaybackTests/testSavedLessonHoldNeverDisplacesAUserSeekOrSendsAPausedPreview
VideoPlaybackTests/testPlayAfterLongSavedLessonPauseKeepsMovieAndSoundMoving
StudyWordLookupTests/testStudySplitClampsDragsWithoutLosingThePreferredRatio
StudyWordLookupTests/testStudySplitKeepsLessonAndHistoryIndependent
StudyWordLookupTests/testShortStudyHistoryStaysVisibleWhenWindowExpands
StudyWordLookupTests/testStudyWindowAcquiresKeyboardWhenActivatedAndRespectsSearchFocus
StudyWordLookupTests/testHiddenMovieDisablesTransportButKeepsStudyNavigation
StudyMarksTests/testSavedStudySearchMatchesLocalFieldsAndPreservesTheTabAndOrder
StudyMarksTests/testSavedStudySearchExcludesHiddenAndUncertainWordsFromExport
StudyMarksTests/testSavedStudyReplayRequiresTheOpenMovieExactTrackAndCue
StudyMarksTests/testPinnedStudyLineSurvivesReopeningAndRefreshesTranslationsAndDelay
StudyMarksTests/testPinnedStudyLineCannotMoveToAnotherMovieTrackOrSnapshot
StudyMarksTests/testSelectionSurvivesInFlightUploadFailureButExcludesUncertainSubmission
StudyWordLookupTests/testLessonProcessRecoveryUsesLastAllowedPageOncePerOpen
AnkiAudioTests/testMacStudyMediaDisconnectReportsDefiniteFailureBeforeAddNote
VideoGrammarTests/testMacGrammarMatchesManualImportsAndAlternateTranslationsWithoutSync
VideoGrammarTests/testMacGrammarValidatesVolumeAndRejectsDamagedLibrary
AnkiAudioTests/testMacStudyBatchExportsTwoTimedCardsWithoutOpeningPlayer
AnkiAudioTests/testMacStudyUploadFailureAndLostNoteReplyHaveDifferentRetryRules
StudyMarksTests/testRewritesKeepOrderAndLaterSuccessfulWriteClearsTransientError
StudyMarksTests/testParentCancellationStopsPreparationAndRetainsSelection
StudyMarksTests/testChangedDestinationDuringSendLeavesWordWithoutFalseFailure
StudyWordLookupTests/testCourseOnlyOpensExistingLocalHTMLInsideResolvedRoot
StudyWordLookupTests/testSavedStudyMountsWithoutMainWindowEnvironment
StudyWordLookupTests/testMacStudyClickUsesRubyGlyphAndSkipsTrailingSpace
StudyWordLookupTests/testVocabularyRowsUseDisplayedGlyphsAndPreserveRepeatedWords
StudyWordLookupTests/testVocabularyRequiresCompleteDictionaryMatchAndExportsInflectedSurface
StudyMarksTests/testUnconfirmedCardIsHeldAcrossRelaunchUntilExplicitRetry
StudyMarksTests/testReviewIsReadOnlyUntilConfirmedAndDeduplicates
StudyMarksTests/testSupersededOrDismissedLookupCannotPresent
StudyMarksTests/testEmptyAndRemovedSelectionsDoNotExport
StudyMarksTests/testOnlySelectedEligibleWordsReachMediaAndSend
StudyMarksTests/testNewWordWhenTranslationFinishesDuringLookup
StudyMarksTests/testTranslationDuringFailedSend
StudyMarksTests/testTranslationsArrivingDuringPreparationSurviveRetry
StudyMarksTests/testPartialBatchRetriesOnlyDefiniteFailures
StudyMarksTests/testBatchCannotReenterAndOnlySendsOriginalWords
StudyMarksTests/testPlaybackAndStopAreCheckedBeforeSending
StudyMarksTests/testCannotSendWithoutDurableReviewFlag
StudyMarksTests/testCorruptMarkCannotDiscardAnotherOrInventDuplicates
StudyMarksTests/testDedupeIsScopedToMovieTrackCueAndReading
StudyMarksTests/testFrameUsesSignedSubtitleDelayAndOnlyVisibleInterval
StudyMarksTests/testBookmarkAndWordPersistIndependentOfEachOtherAndPlayback
StudyWordLookupTests/testPopupFieldsUseTheInflectedSurfaceAndDoNotCarryOverAcrossCards
StudyWordLookupTests/testSavedReadingIsResolvedAgainWithoutChangingHomophones
StudyWordLookupTests/testSavedStudyMeaningUsesPlainTextFromStructuredAndSimpleEntries
StudyWordLookupTests/testStartsUseVisibleUTF16AndSkipNonWords
StudyFrameTests/testDeferredSentenceAudioFromLinkedSampleAfterLookupClosed
StudyFrameTests/testDeferredJPEGRejectsReplacedMovieAndInvalidTimes
StudyFrameTests/testDeferredJPEGUsesExactCueTimeAndSavedDisplayCrop
VideoPlaybackTests/testMacStudyPreviewsKeepDialogueWithoutWordTablesOrLinks
VideoPlaybackTests/testMacStudyHistorySkipsActiveLinesAndFollowsPinnedSelection
VideoPlaybackTests/testMacStudyWindowFollowsOverlapsAndKeepsTheWholeStudyCard
VideoPlaybackTests/testMacStudyHistoryTracksForwardAndBackwardJumpsUnderASign
VideoPlaybackTests/testMacStudyPinnedHistoryRefreshesTextAndDelay
VideoPlaybackTests/testMacStudyTrackSwitchWithUnchangedSignAndCount
""".split()


def run(*args, **kwargs):
    return subprocess.run(args, cwd=ROOT, check=True, **kwargs)


def verify(log, tests=TESTS):
    # A later passing retry must not mask a crash, timeout or skip in the same run.
    results = re.findall(r"^Test Case '-\[HoshiReaderTests\.(\w+) (\w+)\]' (passed|failed|skipped)\b", log, re.M)
    passed = {f"{suite}/{method}" for suite, method, outcome in results if outcome == "passed"}
    failed = {f"{suite}/{method}" for suite, method, outcome in results if outcome != "passed"}
    missing = sorted(set(tests) - (passed - failed))
    if missing:
        raise RuntimeError(f"Device tests did not pass or were skipped: {missing}")


def stage(files, folder, *, transcription=False):
    if not files or (not transcription and files[0].suffix.lower() != ".mp4"):
        raise ValueError("Put a real MP4 with audio first, at least 15 seconds long.")
    folder.mkdir()
    for index, clip in enumerate(files, 1):
        if not clip.is_file() or clip.suffix.lower() not in {".mov", ".mp4", ".mkv", ".m4v", ".webm"}:
            raise ValueError(f"Expected an individual local video file, item {index}")
        # Never enumerate or transfer neighbouring files, subtitles or posters.
        shutil.copyfile(clip, folder / f"{index:03}{clip.suffix.lower()}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True, help="Paired physical iPhone UDID")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--clips", nargs="+", type=Path, help="Local test videos, MP4 first")
    mode.add_argument("--video-regressions", choices=["ios", "mac-study"],
                      help="Run only the silent player regressions using generated media")
    parser.add_argument("--derived-data", type=Path, default=ROOT / "build/DD-phone-checks")
    parser.add_argument("--packages", type=Path, help="Existing Xcode SourcePackages directory")
    parser.add_argument("--speech-results", type=Path,
                        help="Only generate timed Japanese subtitles, without displaying clips. Save JSON to a new directory outside the repo.")
    args = parser.parse_args()
    tests = TESTS
    results = args.speech_results.resolve() if args.speech_results else None
    if args.video_regressions:
        if results:
            parser.error("Speech results require explicit clips")
        tests = VIDEO_TESTS + (MAC_STUDY_TESTS if args.video_regressions == "mac-study" else [])
    if results:
        if results.is_relative_to(ROOT) or results.exists() or not results.parent.is_dir():
            parser.error("Use a new speech results folder outside the repo under an existing directory")
        tests = ["DeviceAcceptanceTests/testGenerateJapaneseVideoSubtitlesOnDevice"]
    if not re.fullmatch(r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}", args.device):
        parser.error("Use the physical iPhone UDID from xcrun devicectl list devices")
    derived = args.derived_data.resolve()
    derived.mkdir(parents=True, exist_ok=True)

    def device(*command, timeout="120"):
        run("xcrun", "devicectl", "device", *command, "--device", args.device, "--timeout", timeout)

    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        clips = folder / "clips"
        if args.clips:
            stage(args.clips, clips, transcription=bool(results))
        entitlements = folder / "LocalQA.entitlements"
        entitlements.write_bytes(plistlib.dumps({}))
        config = folder / "DeviceTests.xcconfig"
        config.write_text("PRODUCT_BUNDLE_IDENTIFIER = com.ristache.seiun.qa.$(TARGET_NAME:rfc1034identifier)\n"
                          f"CODE_SIGN_ENTITLEMENTS = {entitlements}\n"
                          "CODE_SIGN_STYLE = Automatic\nINFOPLIST_KEY_CFBundleDisplayName = Seiun QA\n")
        common = ["-project", "Hoshi Reader.xcodeproj", "-scheme", "Hoshi Reader",
                  "-configuration", "Debug", "-destination", f"platform=iOS,id={args.device}",
                  "-derivedDataPath", derived, "-xcconfig", config, "-jobs", "1" if args.video_regressions else "5",
                  "-parallel-testing-enabled", "NO", "-collect-test-diagnostics", "never",
                  "-IDEPackageEnablePrebuilts=NO", "-onlyUsePackageVersionsFromResolvedFile"]
        if args.video_regressions == "mac-study":
            common.append("SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG SEIUN_MAC_BUILD")
        if args.packages:
            common += ["-clonedSourcePackagesDirPath", args.packages.resolve()]
        run("xcodebuild", "build-for-testing", *common)
        app = derived / "Build/Products/Debug-iphoneos/Seiun.app"
        if plistlib.loads((app / "Info.plist").read_bytes())["CFBundleIdentifier"] != BUNDLE:
            raise RuntimeError("Refusing to install anything except the disposable QA bundle")
        listing = folder / "qa-app.json"
        device("info", "apps", "--bundle-id", BUNDLE, "--json-output", listing)
        if json.loads(listing.read_bytes())["result"]["apps"]:
            raise RuntimeError("A QA installation already exists. Leaving it untouched.")
        run("codesign", "--verify", "--deep", "--strict", app)
        device("install", "app", app)
        try:
            env = dict(os.environ, TEST_RUNNER_HOSHI_DEVICE_ACCEPTANCE="1", TEST_RUNNER_HOSHI_TEST_VIDEO_AUDIO="0")
            # A previous real-clip run must never leak into a synthetic run.
            for key in ("SEIUN_EXTERNAL_CLIPS_ONLY", "SEIUN_EXPECTED_CLIPS"):
                env.pop("TEST_RUNNER_" + key, None)
            if args.clips:
                device("copy", "to", "--domain-type", "appDataContainer", "--domain-identifier", BUNDLE,
                       "--source", clips, "--destination", "Library/Caches/SeiunTestClips")
                env.update(TEST_RUNNER_SEIUN_EXPECTED_CLIPS=str(len(args.clips)), TEST_RUNNER_SEIUN_EXTERNAL_CLIPS_ONLY="1")
            # Host paths exported for a simulator must not affect the physical phone.
            for key in ("SEIUN_REPORT_MOVIE", "HOSHI_VIDEO_PLAYBACK_DIRECTORY"):
                env.pop("TEST_RUNNER_" + key, None)
            if results:
                env["TEST_RUNNER_SEIUN_MEASURE_TRANSCRIPTION"] = "1"
            log = derived / ("speech-checks.log" if results else "device-checks.log")
            print(f"Running {len(tests)} tests. XCTest log at {log}", flush=True)
            try:
                with log.open("w") as output:
                    run("xcodebuild", "test-without-building", *common,
                        *(f"-only-testing:HoshiReaderTests/{name}" for name in tests),
                        env=env, stdout=output, stderr=subprocess.STDOUT, timeout=1200)
            except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
                # Xcode also exits nonzero for infrastructure failures after all cases ran.
                verify(log.read_text(errors="replace"), tests)
                raise RuntimeError(f"Xcode did not finish successfully. See {log}") from error
            verify(log.read_text(errors="replace"), tests)
            if results:
                device("copy", "from", "--domain-type", "appDataContainer", "--domain-identifier", BUNDLE,
                       "--source", "Library/Caches/SeiunSpeechResults", "--destination", results)
                for index in range(1, len(args.clips) + 1):
                    if not json.loads((results / f"{index:03}.json").read_text()):
                        raise RuntimeError(f"Missing generated subtitles for clip {index}")
            print(f"Passed {len(tests)} device checks with {len(args.clips or [])} external video fixtures.")
        finally:
            device("uninstall", "app", BUNDLE)


if __name__ == "__main__":
    main()
