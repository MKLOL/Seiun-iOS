import SwiftUI
import Combine

struct StatisticsOverviewView: View {
    @Environment(UserConfig.self) private var userConfig
    @State private var cloud = ICloudReadingStatistics.shared
    @State private var model = StatisticsOverview()
    @State private var usage = UsageStatisticsModel()
    @State private var selectedTab = 0
    @State private var readingDate = ReadingDay.today(at: .now, resetHour: ReadingDay.resetHour)
    @AppStorage(ReadingDay.resetKey) private var resetHour = 3
    @AppStorage(StatisticsPreferencesStore.zoneKey) private var historyZoneID: String?

    var body: some View {
        List {
            StatisticsTabPicker(selection: $selectedTab, labels: ["Overview", "Trends"])
            if selectedTab == 0 { overviewSections }
            else { StatisticsTrendsSections(reading: model.days, usage: usage) }
        }
        .onScrollPhaseChange { _, phase in model.setScrolling(phase.isScrolling) }
        .modifier(StatisticsReadableWidth())
        .environment(\.calendar, StatisticsZone.calendar)
        .environment(\.timeZone, StatisticsZone.calendar.timeZone)
        .seiunGroupedScreen()
        .navigationTitle("Statistics")
        .onAppear { refresh(); HttpSyncManager.shared.syncInBackground(); Task { await HttpStatisticsLane.shared.refresh() } }
        .task { await usage.reload() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refresh(); Task { await HttpStatisticsLane.shared.refresh(); await usage.reload(resetHour: resetHour) }
        }
        .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { now in
            let day = ReadingDay.today(at: now, resetHour: resetHour)
            if day != readingDate { refresh(); Task { await usage.reload(resetHour: resetHour) } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .usageLogChanged).receive(on: RunLoop.main).debounce(for: .milliseconds(200), scheduler: RunLoop.main)) { _ in Task { await usage.reload() } }
        .onReceive(NotificationCenter.default.publisher(for: .readingStatisticsChanged)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .hoshiLibraryChanged)) { _ in refresh() }
        .onChange(of: resetHour) { _, _ in refresh(); Task { await usage.reload(resetHour: resetHour) } }
        .onChange(of: historyZoneID) { _, _ in refresh(); Task { await usage.reload(resetHour: resetHour) } }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            refresh(); Task { await usage.reload(resetHour: resetHour) }
        }
    }
    private func refresh() {
        // A single import can notify once for every book. Refresh the day once with its snapshot.
        model.scheduleReload(resetHour: resetHour) { [day = $readingDate, resetHour] in
            let today = ReadingDay.today(at: .now, resetHour: resetHour)
            if day.wrappedValue != today { day.wrappedValue = today }
        }
    }
    @ViewBuilder private var overviewSections: some View {
        @Bindable var config = userConfig
        if HttpSyncSettingsStore.shared.isConfigured {
            Section { StatisticsSyncStatus() }
        }
        let calendar = StatisticsZone.calendar
        let days = model.streakDays(today: readingDate, calendar: calendar)
        let today = days.recent.first { $0.date == readingDate } ?? DailyReading(date: readingDate)
        UsageTodaySection(reading: today, usage: usage.today)
        if model.loaded {
            StreakSections(days: days, readingDate: readingDate, resetHour: resetHour, calendar: calendar)
        }
        let rows = model.bookRows
        if rows.isEmpty {
            if model.loaded {
                Section {
                    ContentUnavailableView("No Reading Yet", systemImage: "books.vertical",
                                           description: Text("No reading time recorded yet. Your history, charts and books appear here once you read."))
                }
            }
        } else {
            Section("All time") {
                LabeledContent("Reading time", value: StatisticsMath.readingTime(rows.reduce(0.0) { StatisticsNumbers.adding($0, $1.seconds) }))
                LabeledContent("Characters", value: rows.reduce(0) { StatisticsNumbers.adding($0, $1.characters) }.formatted())
            }
            Section("Last 16 weeks") { ReadingHeatmap(days: model.days) }
            Section("Time by weekday") { WeekdayReadingChart(days: model.days) }
            DeviceReadingSection(devices: model.devices, showBookCount: true)
            Section("Books") {
                ForEach(rows) { item in
                    NavigationLink {
                        BookStatisticsDetailView(bookId: item.id)
                    } label: {
                        BookReadingRow(item: item)
                    }
                }
            }
        }
        Section {
            Toggle("Sync reading statistics with iCloud", isOn: Binding(get: { cloud.enabled }, set: cloud.setEnabled))
            if cloud.enabled {
                Button("Sync now") { cloud.synchronize() }.disabled(cloud.working)
            }
            if cloud.working { ProgressView("Syncing reading statistics…") }
            else if !cloud.message.isEmpty { Text(cloud.message).font(.footnote).foregroundStyle(.secondary) }
        } footer: {
            Text("Your private iCloud account stores reading times, page and character counts, and book identifiers that match your history across devices. Import a book on this device to see its title.")
        }
    }
}

/// Keep last-checked changes independent of the chart and book list layout.
private struct StatisticsSyncStatus: View {
    var body: some View {
        if let problem = HttpStatisticsLane.shared.problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary) }
        else if let checked = HttpStatisticsLane.shared.lastChecked, !HttpUsageLane.shared.logsWaiting { Text("Other devices checked \(checked.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary) }
        else { Text("Checking other devices’ reading…").font(.caption).foregroundStyle(.secondary) }
    }
}

/// The streak with today's progress, then the goal and what a reading day is.
private struct StreakSections: View {
    let days: (older: ArraySlice<DailyReading>, recent: ArraySlice<DailyReading>, revision: UUID)
    let readingDate: Date
    let resetHour: Int
    let calendar: Calendar
    @AppStorage(StatisticsPreferencesStore.historyKey) private var goalHistory = ""
    @AppStorage(ReadingDay.goalKey) private var goal = 10
    @Environment(\.locale) private var locale
    private var hourLabels: [String] {
        // A fixed UTC day avoids DST gaps. Use one formatter for all 24 labels
        // to retain each locale’s short time style, including leading zeros.
        let utc = TimeZone(secondsFromGMT: 0)!
        let formatter = DateFormatter()
        formatter.calendar = StatisticsZone.calendar(zone: utc)
        formatter.timeZone = utc
        formatter.locale = locale
        formatter.timeStyle = .short
        return (0..<24).map { formatter.string(from: Date(timeIntervalSince1970: Double($0) * 3600)) }
    }

    var body: some View {
        let labels = hourLabels
        let goalMinutes = ReadingDay.normalizedGoal(goal)
        let streak = ReadingStreakCache.shared.compute(older: days.older, recent: days.recent, historyRevision: days.revision,
            minimumSeconds: Double(goalMinutes) * 60, today: readingDate, calendar: calendar, history: goalHistory)
        StatisticsStreakSection(title: "Reading streak", streak: streak, goalMinutes: goalMinutes) {
            StatisticsPreferencesStore.choose(goal: $0)
        }
        Section {
            Picker("Day resets at", selection: Binding(get: { resetHour }, set: { StatisticsPreferencesStore.choose(reset: $0) })) {
                ForEach(0..<24, id: \.self) { hour in Text(labels[hour]).tag(hour) }
            }
            .accessibilityIdentifier("statistics-day-reset")
            let historical = Date.now < ReadingDay.travelCutover(resetHour: resetHour)
            LabeledContent(historical ? "Reading day time zone" : "This device’s time zone",
                           value: StatisticsFormat.zoneName(historical ? StatisticsZone.historyCalendar.timeZone : .current))
                .accessibilityIdentifier("statistics-time-zone")
        } header: {
            Text("Reading day")
        } footer: {
            // Reading of October 2026 and before keeps the time zone it was counted in.
            Text("Reading uses the time zone where you read. Reading before \(labels[min(23, max(0, resetHour))]) counts toward the previous day.")
        }
    }
}

/// Reading and listening share the same presentation. Each source still owns
/// its goal history, its day boundary and the criteria for earning a streak.
struct StatisticsStreakSection: View {
    let title: String
    let streak: ReadingStreakProgress
    let goalMinutes: Int
    var verb = "Read"
    var footer: String? = nil
    var identifierPrefix: String? = nil
    var canEdit = true
    var exactGoalLimit: Int?
    let chooseGoal: (Int) -> Void

    /// The goal while the slider moves; saving (and syncing) happens when it is released.
    @State private var draftGoal: Double?
    @State private var isEditingGoal = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title2) private var flameSize = 34

    private static func minutes(_ value: Int) -> String { value == 1 ? "1 minute" : "\(value) minutes" }

    var body: some View {
        let prefix = identifierPrefix ?? "reading"
        let maximumMinutes = max(120, goalMinutes)
        let goalSeconds = streak.todayGoal
        let todaySeconds = streak.todaySeconds
        let reached = todaySeconds >= goalSeconds
        let onGoal = streak.qualifyingDays
        Section {
            VStack(alignment: .leading, spacing: 14) {
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 14))
                layout {
                    Image(systemName: streak.current > 0 ? "flame.fill" : "flame")
                        .font(.system(size: flameSize))
                        .foregroundStyle(streak.current == 0 ? Color.secondary : reached ? Color.orange : Color.orange.opacity(0.55))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(streak.current > 0 ? "\(streak.current)-day streak" : streak.longest > 0 ? "No current streak" : "No streak yet").font(.title2.bold())
                            .accessibilityIdentifier("\(prefix)-streak-current")
                        if streak.longest > 0 {
                            Text("Longest \(streak.longest == 1 ? "1 day" : "\(streak.longest) days") · \(onGoal) \(onGoal == 1 ? "day" : "days") on goal")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .accessibilityIdentifier("\(prefix)-streak-longest")
                        }
                    }
                }
                .accessibilityElement(children: .combine)
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: min(todaySeconds / goalSeconds, 1)).tint(reached ? .orange : .seiunAccent)
                        .accessibilityLabel("Today's goal")
                        .accessibilityIdentifier("\(prefix)-streak-progress")
                        .accessibilityValue("\(StatisticsMath.readingTime(min(todaySeconds, goalSeconds))) of \(Self.minutes(goalMinutes))")
                    Text(reached && streak.current > 1 && streak.current == streak.longest ? "Today's goal reached · new record"
                         : reached ? "Today's goal reached"
                         : streak.current > 0 ? "\(StatisticsMath.readingTime((goalSeconds - todaySeconds).rounded(.up))) more today keeps your streak"
                         : todaySeconds > 0 ? "\(StatisticsMath.readingTime(todaySeconds)) of \(StatisticsMath.readingTime(goalSeconds)) today"
                         : "\(verb) \(StatisticsMath.readingTime(goalSeconds)) today to start a streak")
                        .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .padding(.vertical, 6)
            let shownGoal = Int(draftGoal ?? Double(goalMinutes))
            let large = typeSize.isAccessibilitySize
            VStack(alignment: .leading, spacing: 6) {
                (large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout())) {
                    Text("Daily goal")
                    if !large { Spacer() }
                    Text(Self.minutes(shownGoal)).foregroundStyle(.secondary).monospacedDigit()
                }
                .accessibilityHidden(true)
                // Rounded here rather than with `step:`, which draws a tick mark for every minute.
                Slider(value: Binding(
                    get: { draftGoal ?? Double(goalMinutes) },
                    set: { value in
                        let rounded = value.rounded()
                        if isEditingGoal {
                            draftGoal = rounded
                        } else {
                            // VoiceOver adjustable gestures do not invoke `onEditingChanged`.
                            draftGoal = nil
                            chooseGoal(Int(rounded))
                        }
                    }
                ), in: 1...Double(maximumMinutes)) {
                    Text("Daily goal")
                } minimumValueLabel: {
                    if !large { Text("1 min").font(.caption).foregroundStyle(.secondary) }
                } maximumValueLabel: {
                    if !large { Text("\(maximumMinutes) min").font(.caption).foregroundStyle(.secondary) }
                } onEditingChanged: { editing in
                    isEditingGoal = editing
                    if !editing, let draftGoal {
                        chooseGoal(Int(draftGoal))
                        self.draftGoal = nil
                    }
                }
                .accessibilityValue(Self.minutes(shownGoal))
                .accessibilityIdentifier("\(prefix)-streak-goal")
                .disabled(!canEdit)
            }
            if let exactGoalLimit {
                Picker("Set exact goal", selection: Binding(get: { goalMinutes }, set: { chooseGoal($0) })) {
                    ForEach(1...exactGoalLimit, id: \.self) { Text(Self.minutes($0)).tag($0) }
                }
                .pickerStyle(.navigationLink)
                .disabled(!canEdit)
                .accessibilityIdentifier("\(prefix)-streak-exact-goal")
            }
        } header: {
            Text(title)
        } footer: {
            if let footer { Text(footer) }
        }
    }
}

private struct BookReadingRow: View {
    let item: BookReadingListItem
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        let details = [item.pages > 0 ? StatisticsFormat.count(item.pages, "page read", "pages read") : nil,
                       StatisticsFormat.count(item.characters, "character read", "characters read"),
                       item.lastRead.map { "Last read \(StatisticsFormat.date($0))" },
                       item.book.folder == nil ? "Not on this device" : nil].compactMap { $0 }
        HStack(spacing: 12) {
            // At accessibility sizes the title and figures need the cover's width more than it does.
            if !typeSize.isAccessibilitySize { StatisticsBookCover(book: item.book, width: 40) }
            StatisticsSummaryRow(title: item.book.title ?? "Untitled", subtitle: details.joined(separator: " · "), value: StatisticsMath.readingTime(item.seconds))
        }
    }
}

private struct StatisticsBookCover: View {
    let book: BookMetadata
    let width: CGFloat
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        CoverImage(url: book.coverURL, maxPixelSize: Int(ceil(width * 1.4 * displayScale))) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            Image(systemName: "book.closed").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.tertiarySystemFill))
        }
        .frame(width: width, height: width * 1.4)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .accessibilityHidden(true)
    }
}

struct BookStatisticsDetailView: View {
    let bookId: UUID
    @State private var model = StatisticsOverview()
    @State private var showAllHistory = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage(ReadingDay.resetKey) private var resetHour = 3
    private var item: BookReadingSummary? { model.books.first { $0.id == bookId } }
    var body: some View {
        List {
            if let item {
                let days = item.days
                let read = days.filter { $0.seconds > 0 }
                Section {
                    HStack(spacing: 14) {
                        if !typeSize.isAccessibilitySize { StatisticsBookCover(book: item.book, width: 56) }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Reading time").font(.subheadline).foregroundStyle(.secondary)
                            Text(StatisticsMath.readingTime(item.seconds)).font(.largeTitle.weight(.semibold)).monospacedDigit()
                            Text([item.isManga ? StatisticsFormat.count(item.pages, "page", "pages") : nil,
                                  StatisticsFormat.count(item.characters, "character", "characters")].compactMap { $0 }.joined(separator: " · "))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    .padding(.vertical, 4)
                } footer: {
                    if item.book.folder == nil { Text("Not on this device") }
                }
                Section("Details") {
                    if let first = read.first { LabeledContent("Started", value: StatisticsFormat.date(first.date)) }
                    if let last = read.last {
                        LabeledContent(item.finished ? "Finished" : "Last read", value: StatisticsFormat.date(last.date))
                    }
                    LabeledContent("Days read", value: read.count.formatted())
                    if !read.isEmpty { LabeledContent("Average per day", value: StatisticsMath.readingTime(item.seconds / Double(read.count))) }
                    if let best = read.max(by: { $0.seconds < $1.seconds }) {
                        LabeledContent("Best day", value: "\(StatisticsFormat.date(best.date)) · \(StatisticsMath.readingTime(best.seconds))")
                    }
                    let count = item.isManga ? item.pages : item.characters
                    LabeledContent(item.isManga ? "Pages per hour" : "Characters per hour", value: StatisticsNumbers.speed(count: count, seconds: item.seconds).formatted())
                    if count > 0 {
                        LabeledContent(item.isManga ? "Time per page" : "Time per 100 characters",
                                       value: StatisticsMath.readingTime(item.seconds / Double(count) * (item.isManga ? 1 : 100)))
                    }
                }
                Section("Last 16 weeks") { ReadingHeatmap(days: days) }
                DeviceReadingSection(devices: item.devices)
                Section("History") {
                    let history = Array(read.reversed())
                    ForEach(showAllHistory ? history : Array(history.prefix(7))) { day in
                        StatisticsSummaryRow(title: StatisticsFormat.weekdayDay(day.date),
                                             subtitle: day.characters > 0 ? StatisticsFormat.count(day.characters, "character", "characters") : nil,
                                             value: StatisticsMath.readingTime(day.seconds), titleLines: 1)
                            .accessibilityElement(children: .combine)
                    }
                    if history.count > 7 {
                        Button(showAllHistory ? "Show Fewer" : "Show All \(history.count) Days") { withAnimation { showAllHistory.toggle() } }
                    }
                }
            }
        }
        .modifier(StatisticsReadableWidth())
        .environment(\.calendar, StatisticsZone.calendar)
        .environment(\.timeZone, StatisticsZone.calendar.timeZone)
        .seiunGroupedScreen()
        .navigationTitle(item?.book.title ?? "Book")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.scheduleReload(resetHour: resetHour) }
        .onChange(of: resetHour) { _, _ in model.scheduleReload(resetHour: resetHour) }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in model.scheduleReload(resetHour: resetHour) }
        .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in model.scheduleReload(resetHour: resetHour) }
        .onReceive(NotificationCenter.default.publisher(for: .readingStatisticsChanged)) { _ in model.scheduleReload(resetHour: resetHour) }
    }
}

/// One row per device, as on Android: name, what it read, and its reading time.
struct DeviceReadingSection: View {
    let devices: [DeviceReadingSummary]
    var showBookCount = false
    var body: some View {
        if !devices.isEmpty {
            Section("By device") {
                ForEach(devices) { device in
                    let name = device.name ?? "Earlier history"
                    let details = [device.pages > 0 ? StatisticsFormat.count(device.pages, "page read", "pages read") : nil,
                                   StatisticsFormat.count(device.characters, "character read", "characters read"),
                                   device.lastRead.map { "Last read \(StatisticsFormat.date($0))" },
                                   showBookCount ? StatisticsFormat.count(device.books, "book", "books") : nil].compactMap { $0 }
                    StatisticsSummaryRow(title: device.deviceId == ReadingDevice.current.id ? "\(name) · This device" : name,
                                         subtitle: details.joined(separator: " · "), value: StatisticsMath.readingTime(device.seconds))
                        .accessibilityElement(children: .combine)
                }
            }
        }
    }
}
