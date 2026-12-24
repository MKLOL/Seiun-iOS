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
    @AppStorage(ReadingDay.resetKey) private var resetHour = 3
    let model: MangaReaderViewModel
    let userConfig: UserConfig
    @Environment(\.dismiss) private var dismiss

    private var statistics: MangaStatisticsTracker? { model.statistics }

    var body: some View {
        let position = Self.visiblePage(index: model.pageIndex, count: model.pageCount, twoPage: model.twoPageActive)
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
                        volume: Self.volumeProgress(allTime, position: position, pageCount: model.pageCount)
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
                statRow("Time to Finish", volume.remainingSeconds.map(StatisticsNumbers.formattedDuration) ?? Self.pacePending)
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
    }

    nonisolated static func volumeProgress(_ statistics: Statistics, position: Int, pageCount: Int) -> VolumeProgress? {
        var payload: [String: Any] = ["pages": statistics.charactersRead, "position": position, "pageCount": pageCount]
        if statistics.readingTime.isFinite { payload["readingSeconds"] = statistics.readingTime }
        guard let result = try? HoshiCore.call("manga.progress", payload: payload) as? [String: Any],
              let pages = result["pages"] as? Int, let remaining = result["remainingPages"] as? Int else { return nil }
        return VolumeProgress(pages: pages, remainingPages: remaining,
                              secondsPerPage: (result["secondsPerPage"] as? String).flatMap(Double.init),
                              remainingSeconds: (result["remainingSeconds"] as? String).flatMap(Double.init))
    }

    nonisolated static func averagePageSeconds(_ statistics: Statistics) -> Double? {
        guard statistics.readingTime.isFinite else { return nil }
        let payload: [String: Any] = ["pages": statistics.charactersRead, "readingSeconds": statistics.readingTime]
        return ((try? HoshiCore.call("manga.pace", payload: payload)) as? String).flatMap(Double.init)
    }
}
