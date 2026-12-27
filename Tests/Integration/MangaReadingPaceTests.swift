import XCTest
@testable import Sui_Manga

/// Android `MangaReadingPaceTest`: completed manga pages persist as a per-day/device seconds
/// histogram and merge without losing samples. Pace uses the entire recorded reading time.
nonisolated final class MangaReadingPaceTests: XCTestCase {
    private let phone = ReadingDevice(id: "phone", name: "Phone")
    private let tablet = ReadingDevice(id: "tablet", name: "Tablet")
    private let start = Date(timeIntervalSince1970: 1_793_620_800) // 2026-11-01 12:00 UTC

    private func day(_ device: ReadingDevice? = nil, samples: [Int: Int] = [:], stamp: Int = 1) -> Statistics {
        var row = Statistics.empty(title: "Manga", day: MangaStatisticsTracker.dateKey(for: start), device: device ?? phone)
        row.lastStatisticModified = stamp
        row.mangaPageSeconds = samples
        return row
    }
    private func tracker(_ history: [Statistics] = [], tracking: Bool = true) -> MangaStatisticsTracker {
        MangaStatisticsTracker(title: "Manga", initialStatistics: history, enabled: true, now: start, device: phone, trackPageDurations: tracking)
    }
    private func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

    func testAnIdlePageCannotDistortTheMedianOfCompletedPages() {
        let statistics = day(samples: [30: 1, 40: 1, 50: 1, 3600: 1])
        XCTAssertEqual(statistics.medianPageSeconds, 45)
    }
    func testTheMedianWeightsEveryPageRatherThanEveryDistinctDuration() {
        XCTAssertEqual(day(samples: [30: 3, 40: 1, 3600: 1]).medianPageSeconds, 30)
        XCTAssertEqual(day(samples: [30: 2, 40: 2, 3600: 0]).medianPageSeconds, 35)
    }
    func testMergingOlderSnapshotsOrNewerStrippedCountersCannotErasePageEvidence() {
        let old = day(samples: [30: 4, 3600: 1])
        var newer = old
        newer.lastStatisticModified = 2; newer.readingTime = 500; newer.mangaPageSeconds = [30: 2, 40: 2]
        var expected = newer
        expected.mangaPageSeconds = [30: 4, 40: 2, 3600: 1]
        XCTAssertEqual(Statistics.merged([old, newer]), [expected])
        XCTAssertEqual(Statistics.merged([newer, old]), [expected])
        XCTAssertEqual(Statistics.merged([old, newer, old, newer]), [expected])

        var stripped = newer
        stripped.mangaPageSeconds = [:]
        XCTAssertEqual(Statistics.merged([old, stripped]).first?.mangaPageSeconds, old.mangaPageSeconds)
        XCTAssertEqual(Statistics.merged([stripped, old]).first?.mangaPageSeconds, old.mangaPageSeconds)
    }
    @MainActor func testTtuDayExportsDoNotDuplicateDevicePageSamples() {
        XCTAssertEqual(ReadingStatisticsStore.collapsed([day(samples: [30: 2])]).first?.mangaPageSeconds, [:])
    }
    func testEntireReadingTimeCountsEvenWhenTheSlowestFivePagesTakeHalfOfIt() throws {
        // Trimming this complete histogram used to leave 856 seconds for 40 turns (168.2 pages/h).
        var statistics = day(samples: [1: 5, 21: 24, 22: 16, 150: 3, 210: 1, 213: 1])
        statistics.charactersRead = 50
        statistics.readingTime = 1_734

        let progress = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 43, pageCount: 221))
        XCTAssertEqual(progress.pages, 43)
        XCTAssertEqual(progress.remainingPages, 178)
        let pace = try XCTUnwrap(progress.secondsPerPage)
        XCTAssertEqual(pace, 1_734.0 / 43)
        XCTAssertEqual(3600 / pace, 89.3, accuracy: 0.05)
        XCTAssertEqual(try XCTUnwrap(progress.remainingSeconds), 7_177.953488372093, accuracy: 0.000_001)
        XCTAssertEqual(MangaStatisticsView.averagePageSeconds(statistics), 1_734.0 / 50)

        statistics.mangaPageSeconds = [:]
        XCTAssertEqual(MangaStatisticsView.volumeProgress(statistics, position: 43, pageCount: 221), progress)
    }

    func testForecastCountsQuickTurnsWithoutChangingMeasuredAverage() throws {
        var statistics = day(samples: [1: 34, 105: 16])
        statistics.charactersRead = 50
        statistics.readingTime = 1_734
        let pages = Array(repeating: 100, count: 221)
        let volume = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 43, pageCount: 221,
            forecast: MangaForecast(pageCharacters: pages, priorBooks: [])))
        XCTAssertEqual(volume.pages, 43)
        XCTAssertEqual(volume.quickTurns, 34)
        XCTAssertEqual(volume.historyBooks, 0)
        XCTAssertEqual(3600 / (try XCTUnwrap(volume.secondsPerPage)), 89.3, accuracy: 0.05)
        XCTAssertEqual(try XCTUnwrap(volume.remainingSeconds), 1_700.0 / 16 * 178, accuracy: 0.000_001)
        XCTAssertEqual(volume.finishText, "≈ 5h 15m")
        XCTAssertEqual(volume.explanation, "Based on text left and your pace in this book. 34 quick page turns (3s or less).")

        let prior = MangaForecast.PriorBook(pages: 100, characters: 10_000, readingSeconds: 5_000)
        let blended = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 43, pageCount: 221,
            forecast: MangaForecast(pageCharacters: pages, priorBooks: [prior])))
        XCTAssertEqual(blended.historyBooks, 1)
        XCTAssertEqual(blended.secondsPerPage, volume.secondsPerPage)
        XCTAssertEqual(try XCTUnwrap(blended.remainingSeconds), 2_300.0 / 26 * 178, accuracy: 0.000_001)
        XCTAssertEqual(blended.finishText, "≈ 4h 22m")
        XCTAssertEqual(blended.explanation, "Based on text left and your reading history. 34 quick page turns (3s or less).")
    }

    func testThreeBookForecastLimitsOneSlowVolumeWithoutChangingMeasuredPace() throws {
        var statistics = day(samples: [40: 20])
        statistics.charactersRead = 20
        statistics.readingTime = 800
        let history = [3_000.0, 4_000.0, 9_000.0].map {
            MangaForecast.PriorBook(pages: 100, characters: 10_000, readingSeconds: $0)
        }
        let forecast = MangaForecast(pageCharacters: Array(repeating: 100, count: 31), priorBooks: history)
        let volume = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 21, pageCount: 31, forecast: forecast))
        XCTAssertEqual(volume.historyBooks, 3)
        XCTAssertEqual(volume.secondsPerPage, 40)
        // The adjusted rates of 36, 48 and 72 give 60 pages at 52 seconds per page.
        XCTAssertEqual(try XCTUnwrap(volume.remainingSeconds), 490, accuracy: 0.000_001)
        XCTAssertEqual(volume.finishText, "≈ 8m")
    }

    func testForecastWeightsWordlessPagesAndCapsDenseCreditPages() throws {
        var statistics = day(samples: [40: 3])
        statistics.charactersRead = 3
        statistics.readingTime = 120
        func remaining(_ first: Int, _ credits: Int) throws -> Double {
            let forecast = MangaForecast(pageCharacters: [100, 100, 100, first, 100, credits, 0], priorBooks: [])
            let progress = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 4, pageCount: 7, forecast: forecast))
            XCTAssertEqual(progress.secondsPerPage, 40)
            return try XCTUnwrap(progress.remainingSeconds)
        }
        let wordless = 40.0 * (5 + 116 + 270) / 116
        XCTAssertEqual(try remaining(0, 300), wordless, accuracy: 0.000_001)
        XCTAssertEqual(try remaining(0, Int(Int32.max)), wordless, accuracy: 0.000_001)
        XCTAssertEqual(try remaining(20, 300), 40.0 * (44 + 116 + 270) / 116, accuracy: 0.000_001)
    }

    func testTextlessForecastExplainsTheThreeSecondBoundaryWithoutClaimingOCR() throws {
        var statistics = day(samples: [3: 1, 4: 1, 30: 2])
        statistics.charactersRead = 4
        statistics.readingTime = 67
        let forecast = MangaForecast(pageCharacters: Array(repeating: 0, count: 20), priorBooks: [])
        let volume = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 5, pageCount: 20, forecast: forecast))
        XCTAssertEqual(volume.secondsPerPage, 67.0 / 4)
        XCTAssertEqual(volume.quickTurns, 1)
        XCTAssertEqual(volume.explanation, "Based on your reading history. 1 quick page turn (3s or less).")
        statistics.mangaPageSeconds = [4: 1, 5: 1, 29: 2]
        let normal = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 5, pageCount: 20, forecast: forecast))
        XCTAssertEqual(normal.explanation, "Based on your reading history.")
    }

    func testDenserUpcomingPagesRaiseTheEstimateWithoutChangingAveragePace() throws {
        var statistics = day(samples: [40: 20])
        statistics.charactersRead = 20
        statistics.readingTime = 800
        func forecast(_ characters: Int) throws -> MangaStatisticsView.VolumeProgress {
            let pages = Array(repeating: 80, count: 20) + Array(repeating: characters, count: 80)
            return try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 21, pageCount: 100,
                forecast: MangaForecast(pageCharacters: pages, priorBooks: [])))
        }
        let sparse = try forecast(40), dense = try forecast(120)
        XCTAssertEqual(sparse.secondsPerPage, dense.secondsPerPage)
        XCTAssertLessThan(try XCTUnwrap(sparse.remainingSeconds), try XCTUnwrap(dense.remainingSeconds))
    }

    func testInsufficientHistoryNeverFallsBackToNaiveETAAndFinishedHasZeroLeft() throws {
        var statistics = day(samples: [30: 2])
        statistics.charactersRead = 2
        statistics.readingTime = 60
        let forecast = MangaForecast(pageCharacters: Array(repeating: 100, count: 20), priorBooks: [])
        let partial = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 2, pageCount: 20, forecast: forecast))
        XCTAssertEqual(partial.secondsPerPage, 30)
        XCTAssertNil(partial.remainingSeconds)
        XCTAssertNil(partial.explanation)
        XCTAssertEqual(partial.finishText, "Keep reading to estimate")
        let finished = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 20, pageCount: 20, forecast: forecast))
        XCTAssertEqual(finished.finishText, "0s")
        XCTAssertNil(finished.explanation)
        let legacy = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 2, pageCount: 20))
        XCTAssertEqual(legacy.finishText, StatisticsNumbers.formattedDuration(540))
        XCTAssertNil(legacy.explanation)
    }

    func testForecastUsesApproximateMinutesAndHandlesOversizedTimes() {
        let format = MangaStatisticsView.VolumeProgress.approximateTime
        XCTAssertEqual(format(0.2), "<1m")
        XCTAssertEqual(format(59.99), "<1m")
        XCTAssertEqual(format(60), "≈ 1m")
        XCTAssertEqual(format(3_570), "≈ 1h")
        XCTAssertEqual(format(13_080), "≈ 3h 38m")
        XCTAssertFalse(format(.greatestFiniteMagnitude).isEmpty)
    }

    func testHistoryExcludesCurrentBookAndAliasesDuplicatesAndIncompleteTotals() throws {
        func book(_ key: String, id: UUID = UUID(), type: ContentType = .mokuro) -> BookMetadata {
            BookMetadata(id: id, title: "Manga", cover: nil, folder: nil, lastAccess: .distantPast, contentType: type, syncId: key)
        }
        func summary(_ book: BookMetadata, pages: Int = 30, characters: Int = 1500, seconds: Double = 900) -> BookReadingSummary {
            var statistics = day()
            statistics.charactersRead = pages
            statistics.readingTime = seconds
            let text = MangaTextStatistic(dateKey: statistics.dateKey, charactersRead: characters)
            return BookReadingSummary(book: book, reading: [statistics], mangaText: [text], finished: false, days: [], devices: [])
        }
        let current = book("current"), prior = book("prior")
        let rows = [
            summary(current), summary(book("current")), summary(book("renamed", id: current.id)),
            summary(book("icloud:" + ICloudStatisticsDay.bookKey("current"))),
            summary(book("novel", type: .epub)), summary(book("no-pages"), pages: 0),
            summary(book("no-ocr"), characters: 0), summary(book("no-time"), seconds: 0),
            summary(prior), summary(book("prior")), summary(book("duplicate", id: prior.id)),
            summary(book("icloud:" + ICloudStatisticsDay.bookKey("prior")))
        ]
        func progress(_ books: [BookReadingSummary]) throws -> MangaStatisticsView.VolumeProgress {
            let forecast = MangaForecast(pageCharacters: Array(repeating: 50, count: 11),
                                         priorBooks: MangaForecast.history(books, excluding: current))
            return try XCTUnwrap(MangaStatisticsView.volumeProgress(day(), position: 1, pageCount: 11, forecast: forecast))
        }
        let baseline = try progress(rows)
        XCTAssertEqual(baseline.historyBooks, 1)
        XCTAssertEqual(baseline.remainingSeconds, 360)
        let partial = summary(book("prior"), pages: 2, characters: 100, seconds: 60)
        XCTAssertEqual(try progress([partial] + rows), baseline)
        XCTAssertEqual(try progress(rows + [summary(book("same-title-other-volume"))]).historyBooks, 2)
    }

    func testColdLocalForecastCountsUTF16AndSkipsPartialBooksThenRefreshesOnReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("manga-pace-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let prior = root.appendingPathComponent("prior")
        try FileManager.default.createDirectory(at: prior, withIntermediateDirectories: true)
        let metadata = BookMetadata(title: "Prior", cover: nil, folder: "prior", lastAccess: .distantPast, contentType: .mokuro, syncId: "prior")
        let current = BookMetadata(title: "Current", cover: nil, folder: "current", lastAccess: .distantPast, contentType: .mokuro, syncId: "current")
        try JSONEncoder().encode(metadata).write(to: prior.appendingPathComponent(FileNames.metadata))
        try Data("{}".utf8).write(to: prior.appendingPathComponent(FileNames.mokuro))
        var row = day()
        row.charactersRead = 30
        row.readingTime = 900
        try JSONEncoder().encode([row]).write(to: prior.appendingPathComponent(FileNames.statistics))

        func page(_ index: Int, _ boxes: [[String]]) -> MokuroPage {
            MokuroPage(index: index, imagePath: "page.png", imageWidth: 320, imageHeight: 640, textBoxes: boxes.map {
                MokuroTextBox(left: 0, top: 0, width: 20, height: 40, fontSize: 10, vertical: true, lines: $0)
            })
        }
        let pages = [page(0, [["漢　字", "あ い"], ["𠮷"]]), page(1, []), page(2, [["\t読\n"]])]
        let cold = await MangaForecast.load(current: current, pages: pages, cached: nil, directory: root)
        XCTAssertEqual(cold.pageCharacters, [6, 0, 1])
        XCTAssertTrue(cold.priorBooks.isEmpty)

        let text = MangaTextStatistic(dateKey: row.dateKey, charactersRead: 1_500, deviceId: row.deviceId)
        try JSONEncoder().encode([text]).write(to: prior.appendingPathComponent(FileNames.mangaStatistics))
        let warm = await MangaForecast.load(current: current, pages: pages, cached: cold.pageCharacters, directory: root)
        XCTAssertEqual(warm.pageCharacters, cold.pageCharacters)
        XCTAssertEqual(warm.priorBooks, [.init(pages: 30, characters: 1_500, readingSeconds: 900,
                                               syncId: "icloud:" + ICloudStatisticsDay.bookKey("prior"))])
    }

    func testJumpAheadCannotCreateReadingCreditAndRereadingCannotInflateProgress() throws {
        var statistics = day()
        statistics.charactersRead = 12
        statistics.readingTime = 481.25
        let jumped = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 90, pageCount: 100))
        XCTAssertEqual(jumped.pages, 12)
        XCTAssertEqual(jumped.secondsPerPage, 481.25 / 12)
        XCTAssertEqual(jumped.remainingSeconds, 481.25 / 12 * 10)
        let reread = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 5, pageCount: 100))
        XCTAssertEqual(reread.pages, 5)
        XCTAssertEqual(reread.secondsPerPage, 481.25 / 5)
        XCTAssertEqual(reread.remainingPages, 95)
        XCTAssertEqual(statistics.charactersRead, 12)
    }

    func testJumpBackKeepsObservedPaceWithoutTreatingCoverAsRepresentative() throws {
        var statistics = day(samples: [40: 50])
        statistics.charactersRead = 50
        statistics.readingTime = 2_000
        for cover in [0, 100, 300] {
            let forecast = MangaForecast(pageCharacters: [cover] + Array(repeating: 100, count: 150), priorBooks: [])
            for position in [1, 2] {
                let progress = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: position,
                    pageCount: 151, forecast: forecast))
                XCTAssertEqual(progress.pages, position)
                XCTAssertEqual(progress.remainingSeconds, Double(151 - position) * 40)
            }
        }
    }

    @MainActor func testResumeOnOddSpreadCountsBothPagesForTurnsCharactersAndTiming() async throws {
        let id = "spread-" + UUID().uuidString
        let root = try BookStorage.getBooksDirectory().appendingPathComponent(id, isDirectory: true)
        let journal = ReadingPositionRepository.journalURL(id, in: ReadingPositionRepository.shared.directory)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: journal)
        }
        let book = BookMetadata(title: "Spread", cover: nil, folder: id, lastAccess: .distantPast, contentType: .mokuro, syncId: id)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try BookStorage.save(book, inside: root, as: FileNames.metadata)
        let pages: [[String: Any]] = (0..<8).map { index in
            let text = index == 4 ? "日本" : index == 5 ? "あ いう" : "他"
            let box: [String: Any] = ["box": [0, 0, 20, 80], "lines": [text], "font_size": 12]
            return ["img_path": "\(index).png", "img_width": 320, "img_height": 640, "blocks": [box]]
        }
        try JSONSerialization.data(withJSONObject: ["pages": pages]).write(to: root.appendingPathComponent(FileNames.mokuro))
        try BookStorage.save(Bookmark(chapterIndex: 5, progress: 0.75, characterCount: 6, lastModified: .now),
                             inside: root, as: FileNames.bookmark)
        let model = MangaReaderViewModel(metadata: book)
        defer { model.usage?.close(); model.twoPageEnabled = false }
        await model.load(controller: MangaWebViewController(), userConfig: UserConfig(), bookmarkRefresh: { _ in })
        model.twoPageEnabled = true
        model.isLandscape = true
        if model.statistics?.isTracking == false { model.toggleStatisticsTracking() }
        XCTAssertEqual(model.pageIndex, 5)
        for pass in 1...2 {
            if pass == 2 {
                model.goToPage(5)
                let forecast = await model.loadForecast()
                XCTAssertEqual(forecast?.pageCharacters, [1, 1, 1, 1, 2, 3, 1, 1])
            }
            model.navigate(.forward)
            XCTAssertEqual(model.pageIndex, 6)
            let statistics = try XCTUnwrap(model.statistics?.allTime)
            XCTAssertEqual(statistics.charactersRead, 2 * pass)
            XCTAssertEqual(statistics.mangaPageSeconds.values.reduce(0, +), 2 * pass)
            XCTAssertEqual(model.allTimeCharacters, 5 * pass)
        }
    }

    @MainActor func testSpreadPositionIsTheLastPageShownAndNeverExceedsTheBook() throws {
        var statistics = day()
        statistics.charactersRead = 50
        statistics.readingTime = 1_760
        XCTAssertEqual(MangaStatisticsView.visiblePage(index: 42, count: 221, twoPage: false), 43)
        for index in [42, 43] {
            let position = MangaStatisticsView.visiblePage(index: index, count: 221, twoPage: true)
            XCTAssertEqual(position, 44)
            let progress = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: position, pageCount: 221))
            XCTAssertEqual(progress.pages, 44)
            XCTAssertEqual(progress.remainingPages, 177)
            XCTAssertEqual(progress.remainingSeconds, 7_080)
        }
        XCTAssertEqual(MangaStatisticsView.visiblePage(index: 220, count: 221, twoPage: true), 221)
        XCTAssertEqual(MangaStatisticsView.visiblePage(index: 0, count: 0, twoPage: true), 0)
    }

    @MainActor func testSpreadForecastCountsBothVisiblePagesUntilTheFinalSpread() throws {
        var statistics = day(samples: [60: 4])
        statistics.charactersRead = 4
        statistics.readingTime = 240
        func progress(_ pages: [Int], index: Int, twoPage: Bool = true) throws -> MangaStatisticsView.VolumeProgress {
            let position = MangaStatisticsView.visiblePage(index: index, count: pages.count, twoPage: twoPage)
            let forecast = MangaForecast(pageCharacters: pages, priorBooks: [])
            return try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: position, pageCount: pages.count,
                                                                   forecast: forecast, twoPage: twoPage))
        }

        for count in [17, 18] {
            // From pages 5–6, turn past pages 5–16 to reach the final spread in either book.
            var pages = Array(repeating: 100, count: count)
            let spread = try progress(pages, index: 4)
            XCTAssertEqual(spread.pages, 4)
            XCTAssertEqual(spread.remainingPages, count - 6)
            XCTAssertEqual(spread.remainingSeconds, 720)
            XCTAssertEqual(try progress(pages, index: 5), spread)
            let single = try progress(pages, index: 4, twoPage: false)
            XCTAssertEqual(single.remainingSeconds, Double(count - 5) * 60)

            for index in 16..<count {
                pages[index] = 300
                XCTAssertEqual(try progress(pages, index: 4), spread)
                XCTAssertEqual(try progress(pages, index: index).remainingSeconds, 0)
            }
            pages[4] = 300
            let denseFirst = try progress(pages, index: 4)
            XCTAssertGreaterThan(try XCTUnwrap(denseFirst.remainingSeconds), 720)
            pages[4] = 100
            pages[5] = 300
            XCTAssertEqual(try progress(pages, index: 5), denseFirst)
        }
    }

    func testEarlierShortSampleHistoryNoLongerBiasesPaceOrETA() throws {
        var statistics = day(samples: [15: 75, 16: 75])
        statistics.charactersRead = 150
        statistics.readingTime = 6_164
        let progress = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 150, pageCount: 253))
        XCTAssertEqual(progress.secondsPerPage, 6_164.0 / 150)
        XCTAssertEqual(try XCTUnwrap(progress.remainingSeconds), 4_232.613333333334, accuracy: 0.000_001)
    }

    func testAndroidPaceBitsSurviveTheCoreBridge() throws {
        var statistics = day(samples: [185: 126_420_183, 8: 627_563_288])
        statistics.charactersRead = 753_983_455
        statistics.readingTime = 17_187.030244680296
        let progress = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 753_983_455, pageCount: 753_983_456))
        XCTAssertEqual(progress.secondsPerPage?.bitPattern, 0x3ef7e6fa694a7977)
    }

    func testMissingPagesOrInvalidTimesCannotProduceAPaceAndFinishedBooksHaveNoTimeLeft() throws {
        var statistics = day(samples: [1: .max, 2: .max])
        statistics.readingTime = 10
        XCTAssertNil(MangaStatisticsView.averagePageSeconds(statistics))
        let empty = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 1, pageCount: 10))
        XCTAssertEqual(empty.pages, 0)
        XCTAssertNil(empty.secondsPerPage)
        XCTAssertNil(empty.remainingSeconds)

        statistics.charactersRead = 10
        for time in [0.0, -30, .nan, .infinity, .leastNonzeroMagnitude] {
            statistics.readingTime = time
            XCTAssertNil(MangaStatisticsView.averagePageSeconds(statistics))
            let progress = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 10, pageCount: 20))
            XCTAssertNil(progress.secondsPerPage)
            XCTAssertNil(progress.remainingSeconds)
            let finished = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 20, pageCount: 20))
            XCTAssertEqual(finished.remainingPages, 0)
            XCTAssertEqual(finished.remainingSeconds, 0)
        }
        statistics.readingTime = .greatestFiniteMagnitude
        let overflow = try XCTUnwrap(MangaStatisticsView.volumeProgress(statistics, position: 1, pageCount: 10))
        XCTAssertNil(overflow.remainingSeconds)
    }

    func testAndroidWireFormatRoundTripsDropsInvalidBucketsAndOmitsEmptyHistograms() throws {
        let json = #"[{"title":"Manga","dateKey":"2026-11-01","charactersRead":2,"readingTime":70.0,"minReadingSpeed":0,"altMinReadingSpeed":0,"lastReadingSpeed":0,"maxReadingSpeed":0,"lastStatisticModified":5,"deviceId":"tablet","mangaPageSeconds":{"30":1,"40":1,"x":9,"-5":2}}]"#
        let decoded = try JSONDecoder().decode([Statistics].self, from: Data(json.utf8))
        XCTAssertEqual(decoded.first?.mangaPageSeconds, [30: 1, 40: 1])
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [[String: Any]]
        XCTAssertEqual(encoded?.first?["mangaPageSeconds"] as? [String: Int], ["30": 1, "40": 1])
        let empty = try JSONSerialization.jsonObject(with: JSONEncoder().encode([day()])) as? [[String: Any]]
        XCTAssertNil(empty?.first?["mangaPageSeconds"])
    }
    func testCompletedPageDurationsSurviveSavingAndReopening() throws {
        var first = tracker()
        first.start(currentPage: 0, now: start)
        first.pageChanged(currentPage: 1, completedPages: 1, now: at(30))
        first.pause(currentPage: 1, now: at(31))
        let saved = try JSONDecoder().decode([Statistics].self, from: JSONEncoder().encode(first.statisticsForPersistence()!))
        XCTAssertEqual(saved.map(\.mangaPageSeconds), [[30: 1]])
        XCTAssertEqual(saved.first?.deviceId, phone.id)

        var reopened = tracker(saved)
        XCTAssertEqual(reopened.session.mangaPageSeconds, [:])
        XCTAssertEqual(reopened.allTime.medianPageSeconds, 30)
        reopened.start(currentPage: 1, now: at(100))
        reopened.pageChanged(currentPage: 2, completedPages: 1, now: at(150))
        XCTAssertEqual(reopened.statisticsForPersistence()?.first?.mangaPageSeconds, [30: 1, 50: 1])
        XCTAssertEqual(reopened.allTime.medianPageSeconds, 40)
    }
    func testPeriodicTicksAccumulateOnePageWithoutCreatingSamples() {
        var tracker = tracker()
        tracker.start(currentPage: 0, now: start)
        for tick in 1...3 { tracker.update(currentPage: 0, now: at(Double(tick * 10))) }
        XCTAssertEqual(tracker.allTime.mangaPageSeconds, [:])
        XCTAssertEqual(tracker.statisticsForPersistence()?.first?.mangaPageSeconds, [:])

        tracker.pageChanged(currentPage: 1, completedPages: 1, now: at(30))
        XCTAssertEqual(tracker.allTime.mangaPageSeconds, [30: 1])
        XCTAssertEqual(tracker.statisticsForPersistence()?.first?.mangaPageSeconds, [30: 1])
    }
    func testJumpingAndGoingBackDiscardThePreviousPageDuration() {
        var tracker = tracker()
        tracker.start(currentPage: 0, now: start)
        tracker.pageChanged(currentPage: 10, completedPages: 0, now: at(600))
        tracker.pageChanged(currentPage: 10, completedPages: 0, now: at(640))
        XCTAssertEqual(tracker.allTime.mangaPageSeconds, [:])

        tracker.pageChanged(currentPage: 11, completedPages: 1, now: at(670))
        XCTAssertEqual(tracker.allTime.mangaPageSeconds, [30: 1])
        XCTAssertEqual(tracker.allTime.readingTime, 670)
    }
    func testResumingTheSamePageExcludesTimeSpentInTheBackground() {
        var tracker = tracker()
        tracker.start(currentPage: 0, now: start)
        tracker.update(currentPage: 0, now: at(10))
        tracker.pause(currentPage: 0, now: at(15))
        tracker.start(currentPage: 0, now: at(3615))
        tracker.pageChanged(currentPage: 1, completedPages: 1, now: at(3630))
        XCTAssertEqual(tracker.allTime.mangaPageSeconds, [30: 1])
        XCTAssertEqual(tracker.allTime.readingTime, 30)
    }
    func testNavigationWhilePausedInvalidatesTheOldPageDuration() {
        var tracker = tracker()
        tracker.start(currentPage: 0, now: start)
        tracker.pause(currentPage: 0, now: at(20))
        tracker.pageChanged(currentPage: 0, completedPages: 1, now: at(3620))
        tracker.start(currentPage: 0, now: at(3620))
        tracker.pageChanged(currentPage: 1, completedPages: 1, now: at(3630))
        XCTAssertEqual(tracker.allTime.mangaPageSeconds, [10: 1])
        XCTAssertEqual(tracker.allTime.readingTime, 30)
    }
    func testSameDayDeviceHistoriesAreAddedWithoutRewritingAnotherDevicesSamples() {
        let phoneHistory = day(phone, samples: [30: 2]), tabletHistory = day(tablet, samples: [50: 1])
        var tracker = tracker([phoneHistory, tabletHistory])
        XCTAssertEqual(tracker.allTime.medianPageSeconds, 30)
        tracker.start(currentPage: 0, now: start)
        tracker.pageChanged(currentPage: 1, completedPages: 1, now: at(40))

        let persisted = tracker.statisticsForPersistence()!
        XCTAssertEqual(persisted.first { $0.deviceId == tablet.id }, tabletHistory)
        XCTAssertEqual(persisted.first { $0.deviceId == phone.id }?.mangaPageSeconds, [30: 2, 40: 1])
        XCTAssertEqual(tracker.allTime.mangaPageSeconds, [30: 2, 40: 1, 50: 1])
        XCTAssertEqual(tracker.allTime.medianPageSeconds, 35)
    }
    func testZeroElapsedTimeDoesNotInventACompletedPageSample() {
        var tracker = tracker()
        tracker.start(currentPage: 0, now: start)
        tracker.pageChanged(currentPage: 1, completedPages: 1, now: start)
        XCTAssertEqual(tracker.allTime.mangaPageSeconds, [:])
        XCTAssertNil(tracker.allTime.medianPageSeconds)
    }
    func testPageDurationTrackingRequiresTheMangaOptIn() {
        var tracker = tracker(tracking: false)
        tracker.start(currentPage: 0, now: start)
        tracker.pageChanged(currentPage: 1, completedPages: 1, now: at(30))
        XCTAssertEqual(tracker.allTime.mangaPageSeconds, [:])
        XCTAssertEqual(tracker.allTime.readingTime, 30)
    }
    func testTakingPageSnapshotsAcrossMidnightKeepsLocalAndSyncedHistory() throws {
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let evening = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-01T23:59:40Z"))
        var live = MangaStatisticsTracker(title: "Manga", initialStatistics: [], enabled: true,
                                          now: evening, device: phone, timeZone: utc)
        live.start(currentPage: 0, now: evening, timeZone: utc)
        live.update(currentPage: 1, now: evening.addingTimeInterval(10), timeZone: utc)
        let first = live
        let before = try XCTUnwrap(first.statisticsForPersistence())
        XCTAssertEqual(before.count, 1)
        XCTAssertEqual(before.first?.readingTime, 10)
        XCTAssertEqual(live.statisticsForPersistence(), before)

        var remote = Statistics.empty(title: "Manga", day: "2026-11-01", device: tablet)
        remote.readingTime = 35
        remote.lastStatisticModified = 1
        live.mergeHistory([remote])
        live.update(currentPage: 2, now: evening.addingTimeInterval(30), timeZone: utc)
        let after = try XCTUnwrap(live.statisticsForPersistence())
        XCTAssertEqual(after.count, 3)
        XCTAssertEqual(after.filter { $0.deviceId == phone.id }.map(\.readingTime).sorted(), [10, 20])
        XCTAssertEqual(after.first { $0.deviceId == tablet.id }?.readingTime, 35)
        XCTAssertEqual(live.allTime.readingTime, 65)
        XCTAssertEqual(first.statisticsForPersistence(), before)
        live.mergeHistory(after)
        XCTAssertEqual(live.statisticsForPersistence(), after)
    }

    func testTodayIncludesPreviousDayHoursFromTwoDatesAheadAfterSync() throws {
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let calendar = StatisticsZone.calendar(zone: utc)
        let today = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-10T12:00:00Z"))
        var older = Statistics.empty(title: "Manga", day: "2026-01-08", device: phone)
        older.readingTime = 3600
        var tracker = MangaStatisticsTracker(title: "Manga", initialStatistics: [older], enabled: true,
            now: today, device: phone, timeZone: utc)
        XCTAssertEqual(tracker.dayTotal(at: today, resetHour: 3, calendar: calendar).readingTime, 0)

        var ahead = Statistics.empty(title: "Manga", day: "2026-01-12", device: tablet)
        ahead.readingTime = 1200
        ahead.charactersRead = 100
        ahead.readingTimeByHour = ["2026-01-11T02:00": 600, "2026-01-11T04:00": 600]
        tracker.mergeHistory([ahead])
        let text = [
            MangaTextStatistic(dateKey: "2026-01-12", charactersRead: 20, deviceId: tablet.id),
            MangaTextStatistic(dateKey: "2026-01-08", charactersRead: 80, deviceId: phone.id),
        ]
        let total = tracker.dayTotal(at: today, resetHour: 3, calendar: calendar)
        XCTAssertEqual(total.dateKey, "2026-01-10")
        XCTAssertEqual(total.readingTime, 600)
        XCTAssertEqual(total.charactersRead, 50)
        XCTAssertEqual(tracker.textTotal(text, at: today, resetHour: 3, calendar: calendar), 10)
        XCTAssertEqual(tracker.dayTotal(at: today, resetHour: 5, calendar: calendar).readingTime, 1200)
        XCTAssertEqual(tracker.allTime.readingTime, 4800)
    }

    func testASpreadTurnSplitsItsTimeBetweenBothPages() {
        var tracker = tracker()
        tracker.start(currentPage: 0, now: start)
        tracker.pageChanged(currentPage: 2, completedPages: 2, now: at(61))
        XCTAssertEqual(tracker.allTime.mangaPageSeconds, [31: 2])
    }
}
