//
//  MangaStatisticsView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//
//  The tracker stores forward page turns in Statistics.charactersRead.
//  Only the All Time calculation limits those turns to progress through the volume.
//

import SwiftUI
import Combine

struct MangaStatisticsView: View {
    @State private var now = Date.now
    @State private var forecast: MangaForecast?
    @AppStorage(ReadingDay.resetKey) private var resetHour = 3
    let model: MangaReaderViewModel
    let userConfig: UserConfig
    @Environment(\.dismiss) private var dismiss

    private var statistics: MangaStatisticsTracker? { model.statistics }

    var body: some View {
        let twoPage = model.twoPageActive
        let position = Self.visiblePage(index: model.pageIndex, count: model.pageCount, twoPage: twoPage)
        NavigationStack {
            List {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Page \(position) of \(model.pageCount)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            ProgressView(value: Double(position), total: Double(max(model.pageCount, 1)))
                        }
                    }
                }

                if let statistics {
                    let allTime = statistics.allTime
                    statisticsSection(
                        title: "All Time",
                        stat: allTime,
                        characters: model.allTimeCharacters,
                        volume: Self.volumeProgress(allTime, position: position, pageCount: model.pageCount,
                                                    forecast: forecast, twoPage: twoPage)
                    )
                    statisticsSection(
                        title: "Session",
                        stat: statistics.session,
                        characters: model.sessionCharacters,
                        isTracking: statistics.isTracking,
                        showToggle: true
                    )
                    statisticsSection(title: "Today", stat: statistics.today, characters: model.todayCharacters)
                }
            }
            .id(ReadingDay.key(ReadingDay.today(at: now, resetHour: resetHour)) + StatisticsZone.calendar.timeZone.identifier)
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in now = .now }
            .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { now = $0 }
            .monospacedDigit()
            .onAppear {
                // Refresh the snapshot so the displayed reading time reflects elapsed session time.
                model.persistStatistics()
            }
            .task(id: model.bookRoot) { forecast = await model.loadForecast() }
            .navigationTitle("Manga Statistics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
            }
        }
    }

    @ViewBuilder
    private func statisticsSection(
        title: String,
        stat: Statistics,
        characters: Int,
        volume: VolumeProgress? = nil,
        isTracking: Bool = false,
        showToggle: Bool = false
    ) -> some View {
        Section {
            statRow("Characters Read", characters.formatted())
            statRow("Page Turns", stat.charactersRead.formatted())
            if let volume, volume.pages != stat.charactersRead {
                statRow("Pages Used for Pace", volume.pages.formatted())
            }
            let pageSeconds = volume == nil ? Self.averagePageSeconds(stat) : volume?.secondsPerPage
            let formattedPace = pageSeconds.map { seconds in
                "\((3600 / seconds).formatted(.number.precision(.fractionLength(1)))) pages / h"
            }
            statRow("Average Pace", formattedPace ?? Self.pacePending)
            statRow("Reading Time", StatisticsNumbers.formattedDuration(stat.readingTime))
            if let volume {
                statRow("Pages Remaining", volume.remainingPages.formatted())
                let pending = forecast == nil && volume.remainingPages > 0
                statRow("Time to Finish", pending ? "Estimating…" : volume.finishText)
                if let explanation = volume.explanation {
                    Text(explanation).font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            HStack {
                Text(title)
                if showToggle {
                    Button {
                        model.toggleStatisticsTracking()
                    } label: {
                        Image(systemName: isTracking ? "pause.fill" : "play.fill")
                    }
                    .foregroundStyle(.primary)
                }
            }
        }
    }

    private func statRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text("**\(value)**")
        }
    }

    /// The last page of a spread is also the point from which the remaining pages are counted.
    static func visiblePage(index: Int, count: Int, twoPage: Bool) -> Int {
        guard count > 0 else { return 0 }
        let page = min(max(index, 0), count - 1)
        let last = twoPage ? min(MangaReaderViewModel.spreadStart(page) + 1, count - 1) : page
        return last + 1
    }

    nonisolated static let pacePending = "Read a page to estimate"

    nonisolated struct VolumeProgress: Equatable {
        let pages: Int
        let remainingPages: Int
        let secondsPerPage: Double?
        let remainingSeconds: Double?
        let hasForecast: Bool
        let hasText: Bool
        let quickTurns: Int
        let historyBooks: Int

        var finishText: String {
            guard remainingPages > 0 else { return "0s" }
            guard let seconds = remainingSeconds else { return "Keep reading to estimate" }
            return hasForecast ? Self.approximateTime(seconds) : StatisticsNumbers.formattedDuration(seconds)
        }

        static func approximateTime(_ seconds: Double) -> String {
            guard seconds >= 60 else { return "<1m" }
            let minutes = StatisticsNumbers.integer((seconds / 60).rounded())
            guard minutes >= 60 else { return "≈ \(minutes)m" }
            let remainder = minutes % 60
            return "≈ \(minutes / 60)h" + (remainder == 0 ? "" : " \(remainder)m")
        }

        var explanation: String? {
            guard hasForecast, remainingSeconds != nil, remainingPages > 0 else { return nil }
            let basis: String
            if !hasText { basis = "Based on your reading history." }
            else if historyBooks > 0 { basis = "Based on text left and your reading history." }
            else { basis = "Based on text left and your pace in this book." }
            guard quickTurns > 0 else { return basis }
            let turns = quickTurns == 1 ? "1 quick page turn" : "\(quickTurns.formatted()) quick page turns"
            return "\(basis) \(turns) (3s or less)."
        }
    }

    nonisolated static func volumeProgress(_ statistics: Statistics, position: Int, pageCount: Int,
                                           forecast: MangaForecast? = nil, twoPage: Bool = false) -> VolumeProgress? {
        var payload: [String: Any] = ["pages": statistics.charactersRead, "position": position, "pageCount": pageCount]
        if statistics.readingTime.isFinite { payload["readingSeconds"] = statistics.readingTime }
        let hasForecast = pageCount > 0 && forecast?.pageCharacters.count == pageCount
        if hasForecast, let forecast {
            // Progress uses the last visible page. Reading time includes the entire open spread.
            payload["spreadSize"] = twoPage ? 2 : 1
            payload["pageCharacters"] = forecast.pageCharacters
            payload["samples"] = statistics.mangaPageSeconds.map { [$0.key, $0.value] }
            payload["priorBooks"] = forecast.priorBooks.map { book -> [String: Any] in
                var prior: [String: Any] = ["pages": book.pages, "characters": book.characters, "readingSeconds": book.readingSeconds]
                prior["syncId"] = book.syncId
                return prior
            }
        }
        guard let result = try? HoshiCore.call("manga.progress", payload: payload) as? [String: Any],
              let pages = result["pages"] as? Int, let remaining = result["remainingPages"] as? Int else { return nil }
        return VolumeProgress(pages: pages, remainingPages: remaining,
                              secondsPerPage: (result["secondsPerPage"] as? String).flatMap(Double.init),
                              remainingSeconds: (result["remainingSeconds"] as? String).flatMap(Double.init),
                              hasForecast: hasForecast, hasText: forecast?.pageCharacters.contains { $0 > 0 } == true,
                              quickTurns: result["quickTurns"] as? Int ?? 0,
                              historyBooks: result["historyBooks"] as? Int ?? 0)
    }

    nonisolated static func averagePageSeconds(_ statistics: Statistics) -> Double? {
        guard statistics.readingTime.isFinite else { return nil }
        let payload: [String: Any] = ["pages": statistics.charactersRead, "readingSeconds": statistics.readingTime]
        return ((try? HoshiCore.call("manga.pace", payload: payload)) as? String).flatMap(Double.init)
    }
}
