import Foundation

public struct Versioned<Value: Codable & Sendable>: Codable, Sendable {
    public var value: Value
    public var date: Date
    public var writer: String
    public init(_ value: Value, date: Date = .distantPast, writer: String = "") {
        self.value = value; self.date = date; self.writer = writer
    }
    public func merged(with other: Self) -> Self {
        if other.date != date { return other.date > date ? other : self }
        return other.writer > writer ? other : self
    }
}

extension Versioned: Equatable where Value: Equatable {}

public struct MovieState: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var title: String
    public var position = Versioned(0.0)
    public var duration = Versioned(0.0)
    public var delay = Versioned(0.0)
    public var speed = Versioned(1.0)
    public var fontSize = Versioned(28.0)
    public var furigana: Versioned<Bool>? = Versioned(true)
    public static let defaultSubtitleInset = 4.0
    public var subtitleInset: Versioned<Double>? = Versioned(defaultSubtitleInset)
    /// Upgrade the old, unstamped factory default while preserving even a manual 16 pt choice.
    public var effectiveSubtitleInset: Double {
        guard let subtitleInset, subtitleInset != Versioned(16.0) else { return Self.defaultSubtitleInset }
        return subtitleInset.value
    }
    public var audioTrack = Versioned("")
    public var subtitleHash = Versioned("")
    /// Visible region of the frame and an extra zoom; optional so older records and builds interoperate.
    public var crop: Versioned<PictureCrop>? = Versioned(.full)
    public var zoom: Versioned<Double>? = Versioned(1.0)
    /// Opacity of the box behind subtitles, 0...1.
    public var subtitleOpacity: Versioned<Double>? = Versioned(0.58)
    /// Former per-movie linger flag. The app now keeps one global preference and no longer reads
    /// or writes this; it stays so records from older builds and other devices still merge.
    public var keepLastSubtitle: Versioned<Bool>? = Versioned(false)
    public init(id: String, title: String) { self.id = id; self.title = title }
    /// True until some build or device has chosen this movie's picture, including "as encoded":
    /// a default or legacy record carries the placeholder stamp, a choice carries a real date.
    /// The player may then look for encoded bars itself the first time the movie plays.
    public var pictureNeverChosen: Bool { (crop?.date ?? .distantPast) == .distantPast }
    /// The stamp for a crop the app detected on its own: later than the placeholder, so nobody
    /// detects again, but earlier than any action a person could take, so a choice made on any
    /// device at any time outranks it in a merge, and two devices' detections tie-break by writer.
    public static let automaticChoiceDate = Date(timeIntervalSince1970: 1)
    public func merged(with other: Self) -> Self {
        guard id == other.id else { return self }
        var result = self
        result.position = position.merged(with: other.position)
        result.duration = duration.merged(with: other.duration)
        result.delay = delay.merged(with: other.delay)
        result.speed = speed.merged(with: other.speed)
        result.fontSize = fontSize.merged(with: other.fontSize)
        result.furigana = (furigana ?? Versioned(true)).merged(with: other.furigana ?? Versioned(true))
        result.subtitleInset = (subtitleInset ?? Versioned(Self.defaultSubtitleInset))
            .merged(with: other.subtitleInset ?? Versioned(Self.defaultSubtitleInset))
        result.audioTrack = audioTrack.merged(with: other.audioTrack)
        result.subtitleHash = subtitleHash.merged(with: other.subtitleHash)
        result.crop = (crop ?? Versioned(.full)).merged(with: other.crop ?? Versioned(.full))
        result.zoom = (zoom ?? Versioned(1.0)).merged(with: other.zoom ?? Versioned(1.0))
        result.subtitleOpacity = (subtitleOpacity ?? Versioned(0.58)).merged(with: other.subtitleOpacity ?? Versioned(0.58))
        result.keepLastSubtitle = (keepLastSubtitle ?? Versioned(false)).merged(with: other.keepLastSubtitle ?? Versioned(false))
        return result
    }
}

/// Decodes to `nil` instead of failing the whole container when one element is unreadable,
/// so a library written by another build keeps every record this build still understands.
public struct Lossy<Value: Decodable>: Decodable {
    public let value: Value?
    public init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

public struct TranslationEntry: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let movieID: String
    public let subtitleHash: String
    public let cueID: String
    public let start: Double
    public let japanese: String
    public let translation: String
    public let model: String
    public let promptHash: String
    public private(set) var createdAt: Date
    public init(movieID: String, subtitleHash: String, cue: SubtitleCue, translation: String, model: String, prompt: String, createdAt: Date = Date()) {
        self.movieID = movieID; self.subtitleHash = subtitleHash; cueID = cue.id; start = cue.start
        japanese = cue.text; self.translation = translation; self.model = model
        promptHash = ContentHash.text(prompt); self.createdAt = createdAt
        id = Self.key(movieID: movieID, subtitleHash: subtitleHash, cueID: cue.id, model: model, prompt: prompt)
    }
    public static func key(movieID: String, subtitleHash: String, cueID: String, model: String, prompt: String) -> String {
        ContentHash.text([movieID, subtitleHash, cueID, model, ContentHash.text(prompt)].joined(separator: "|"))
    }
    /// A local re-save must outrank the copy it replaces even when device clocks disagree.
    public func renewed(after date: Date) -> TranslationEntry {
        var copy = self
        copy.createdAt = max(Date(), date.addingTimeInterval(0.001))
        return copy
    }
}

public enum TimeLabel {
    public static func format(_ seconds: Double) -> String {
        let clamped = seconds.isFinite ? max(0, min(seconds, Double(Int.max / 2))) : 0
        let value = Int(clamped)
        if value >= 3600 { return String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60) }
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}
