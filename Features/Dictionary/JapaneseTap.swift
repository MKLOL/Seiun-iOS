// SPDX-License-Identifier: GPL-3.0-or-later

import CHoshiDicts
import CxxStdlib
import Foundation

extension LookupEngine {
    /// Keep native lookups and the occasional second query off the reader's main actor.
    @concurrent
    func lookupTapAsync(_ text: String, maxResults: Int, scanLength: Int,
                        precedingText: String = "", hint: String? = nil) async -> LookupSnapshot {
        guard scanLength > 0, maxResults > 0 else { return LookupSnapshot(results: [], styles: [:]) }
        let scan = String(text.unicodeScalars.prefix(scanLength))
        // The user limit controls what is shown. A homophone can hide the verb below that limit.
        let native = await lookupAsync(scan, maxResults: max(16, maxResults), scanLength: scanLength)
        guard !Task.isCancelled else { return native }
        let ranked = JapaneseTap.rank(scan, precedingText: precedingText, scanLength: scanLength,
                                      hint: hint, hits: native.results) { query in
            // しよう and したい have many higher-ranked literal homophones.
            let limit = query == "しよう" || query == "したい" ? 64 : max(16, maxResults)
            return self.lookup(query, maxResults: limit, scanLength: query.unicodeScalars.count)
        }
        return LookupSnapshot(results: Array(ranked.prefix(maxResults)), styles: native.styles)
    }
}

/// A dictionary hit owns its glosses, reading, headword and trace. Extend only the hit
/// whose native trace proves the construction, even when another homophone ranked first.
nonisolated enum JapaneseTap {
    struct Step {
        let name: String
        let meaning: String
        init(_ name: String, _ meaning: String) {
            self.name = name
            self.meaning = meaning
        }
        var group: TransformGroup {
            var group = TransformGroup()
            group.name = std.string(name)
            group.description = std.string(meaning)
            return group
        }
    }

    static func matched(_ hit: LookupResult) -> String { cxxStringToSwift(hit.matched) }
    static func expression(_ hit: LookupResult) -> String { cxxStringToSwift(hit.term.expression) }
    static func trace(_ hit: LookupResult) -> [String] { hit.trace.map { cxxStringToSwift($0.name) } }

    private static func sameSpelling(_ word: String, _ term: String) -> Bool {
        func folded(_ c: Unicode.Scalar) -> UInt32 {
            (0x30A1...0x30F6).contains(c.value) ? c.value - 0x60 : c.value
        }
        return word.unicodeScalars.elementsEqual(term.unicodeScalars) { folded($0) == folded($1) }
    }

    private static func canEmphasize(_ hit: LookupResult, top: String, ending: Substring) -> Bool {
        guard !top.allSatisfy({ "ーっッ".contains($0) }), !expression(hit).isEmpty else { return false }
        if ending.first == "ー", top.unicodeScalars.allSatisfy({
            (0x30A1...0x30FA).contains($0.value) || $0.value == 0x30FC
        }) { return false } // The vowel may be part of a katakana name.
        guard let outer = hit.trace.first else {
            let term = expression(hit)
            switch (top, term) {
            case ("みんな", "皆"), ("みな", "皆"), ("あなた", "貴方"), ("あなた", "貴女"),
                 ("あんた", "貴方"), ("やつ", "奴"), ("ぼく", "僕"), ("だめ", "駄目"),
                 ("ほんと", "本当"), ("ほんとう", "本当"), ("ばか", "馬鹿"), ("ばか", "莫迦"):
                return true
            default: break
            }
            return sameSpelling(top, term) ||
                (ending.first == "ー" && top.utf16.count >= 3 && (top.unicodeScalars.last?.value ?? 0) <= 0x3096 &&
                 term.last == top.last)
        }
        return ["-た", "-て", "-ます", "negative", "imperative", "volitional", "-いる", "-たい", "-ください", "-え"]
            .contains(cxxStringToSwift(outer.name))
    }

    static func clauseEnd(_ tail: Substring) -> Bool {
        let end = tail.first == "っ" || tail.first == "か" ? tail.dropFirst() : tail
        return end.first.map { "。！？!?…．、，」』）ー〜～".contains($0) } ?? true
    }

    /// In the absence of a lesson, try a dropped う only at a clause boundary.
    private static func clippedVolitional(scan: String, top: String, lookup: (String) -> [LookupResult]) -> LookupResult? {
        guard scan.utf8.count > top.utf8.count else { return nil }
        let short: Substring
        let polite: Bool
        if top.utf16.count < 2, let first = scan.unicodeScalars.first, first.properties.isIdeographic,
           let vowel = scan.dropFirst().first, "こごそぼろお".contains(vowel) {
            short = scan.prefix(2)
            polite = false
        } else if !top.isEmpty, scan.utf8.dropFirst(top.utf8.count).starts(with: "ましょ".utf8) {
            short = scan.prefix(top.count + 3)
            polite = true
        } else { return nil }
        guard clauseEnd(scan.dropFirst(short.count)) else { return nil }
        let full = String(short) + "う"
        for verb in lookup(full) where matched(verb) == full && !expression(verb).isEmpty {
            let steps = trace(verb)
            if polite ? steps.starts(with: ["volitional", "-ます"]) : steps == ["volitional"] {
                return extending(verb, to: String(short), steps: [
                    Step("〜う省略", "Casual volitional with final う dropped.")
                ])
            }
        }
        return nil
    }

    /// Native order is outside-in. DictionaryEntry reverses it for the popup.
    static func extending(_ hit: LookupResult, to surface: String, steps: [Step],
                                  replacing count: Int = 0) -> LookupResult {
        var result = hit
        result.matched = std.string(surface)
        result.trace.clear()
        for step in steps { result.trace.push_back(step.group) }
        for group in hit.trace.dropFirst(count) { result.trace.push_back(group) }
        return result
    }

    /// WebKit reports UTF-16 offsets. Keep the three immediately preceding units
    /// unless the first unit is the trailing half of a supplementary character.
    static func context(_ prefix: String) -> String {
        let tail = prefix.utf16.suffix(3)
        guard let first = tail.first else { return "" }
        let start = (0xDC00...0xDFFF).contains(first) ? 1 : 0
        return String(decoding: tail.dropFirst(start), as: UTF16.self)
    }

    /// Without a frequency dictionary, 行る and 繰る can appear first. Resolve
    /// these ties before attaching an ending, keeping both native entries.
    private static func preferCommonVerb(top: String, hits: [LookupResult]) -> [LookupResult] {
        guard top.hasPrefix("行っ") || top == "くれば", let first = hits.first, !first.trace.isEmpty else { return hits }
        let preferred: String
        switch (top == "くれば", expression(first)) {
        case (true, "繰る"): preferred = "来る"
        case (false, "行る"): preferred = "行く"
        default: return hits
        }
        let steps = trace(first)
        guard let index = hits.firstIndex(where: {
            matched($0) == top && expression($0) == preferred && trace($0) == steps
        }) else { return hits }
        var ordered = hits
        let verb = ordered.remove(at: index)
        ordered.insert(verb, at: 0)
        return ordered
    }

    static func rank(_ scan: String, precedingText: String = "", scanLength: Int = 16,
                     hint: String?, hits: [LookupResult],
                     lookup: (String) -> [LookupResult]) -> [LookupResult] {
        let hint = hint.flatMap { !$0.isEmpty && scan.hasPrefix($0) ? $0 : nil }
        let top = hits.first.map(matched) ?? ""
        guard scan.hasPrefix(top) else { return hits }
        if hint == nil, let name = JapaneseNames.match(scan, native: top) {
            return [name] + hits
        }
        let hits = preferCommonVerb(top: top, hits: hits)
        func promote(_ hit: LookupResult) -> [LookupResult] {
            var result = [hit]
            result.reserveCapacity(hits.count + 1)
            for index in hits.indices where hits[index].term.expression != hit.term.expression ||
                hits[index].term.reading != hit.term.reading {
                result.append(hits[index])
            }
            return result
        }

        if scan.hasPrefix("でした"), top.count < 3,
           let copula = lookup("です").first(where: { matched($0) == "です" && expression($0) == "です" }) {
            return promote(extending(copula, to: "でした", steps: [Step("〜でした", "Polite past of です.")]))
        }

        let complete = scan.unicodeScalars.count < scanLength
        if hint == nil, complete, let verb = clippedVolitional(scan: scan, top: top, lookup: lookup) {
            return promote(verb)
        }
        // With a verified lesson, its exact boundary can also justify a mid-clause form.
        if let hint, top.count < hint.count, !scan.dropFirst(hint.count).hasPrefix("う"),
           hint.range(of: #"[一-龯].*[こごそとぼもろおよ]$"#, options: .regularExpression) != nil {
            let full = hint + "う"
            if let verb = lookup(full).first(where: { matched($0) == full && trace($0).first == "volitional" }) {
                return promote(extending(verb, to: hint, steps: [Step("〜う省略", "Casual volitional with final う dropped.")]))
            }
        }
        guard let first = hits.first, !top.isEmpty else { return hits }

        if let hint, top.count > hint.count {
            // A fully aligned particle row can precede a separate verb (に + なった).
            // A verb stem followed by an auxiliary must keep its native analysis.
            let particle = ["に", "が", "は", "を", "も", "の", "と", "で", "へ", "から", "まで", "か", "よ", "ね"].contains(hint)
            let ending = String(top.dropFirst(hint.count))
            let splitStem = ["る", "い", "する", "した", "して", "た"].contains(ending)
                || (ending == "だ" && hint.hasSuffix("ん"))
            if particle || (!splitStem && first.trace.isEmpty),
               let alternative = hits.first(where: { matched($0) == hint })
                    ?? lookup(hint).first(where: { matched($0) == hint }) {
                return promote(alternative)
            }
        }
        let rest = String(scan.dropFirst(top.count))
        // In 聞いてよかった the よ starts よかった, whereas 入れてよ is
        // a complete request. Confirm the same verb has an actual plain て-form.
        if (top.hasSuffix("てよ") || top.hasSuffix("でよ")),
           ["かった", "くない", "ければ"].contains(where: rest.hasPrefix),
           trace(first).starts(with: ["imperative", "-いる", "-て"]) {
            let plain = String(top.dropLast())
            if let verb = lookup(plain).first(where: {
                matched($0) == plain && expression($0) == expression(first) && trace($0).first == "-て"
            }) { return promote(verb) }
        }
        // Avoid copying native rows and inspecting traces on ordinary taps.
        let contracted = top.hasSuffix("なくちゃ") || top.hasSuffix("なくっちゃ")
        if contracted || rest.unicodeScalars.first.map({ "っちでとにもしはなやづいたほ欲".unicodeScalars.contains($0) }) == true {
            for row in hits {
                let base = matched(row)
                guard base == top || (contracted && base.hasSuffix("なく")) else { break }
                guard !row.trace.isEmpty else { continue }
                let tail = base == top ? rest : String(scan.dropFirst(base.count))
                if let result = extended(row, top: base, rest: tail, hint: hint),
                   matched(result).count >= top.count { return promote(result) }
            }
        }

        if let hint, hint.count > top.count, let next = rest.first, "しすさせ".contains(next),
           top.range(of: #"^[一-龯々ァ-ヺー]{2,12}$"#, options: .regularExpression) != nil {
            let suffix = String(hint.dropFirst(top.count))
            if let suru = lookup(suffix).first(where: { matched($0) == suffix && expression($0) == "する" }) {
                var noun = first
                noun.matched = std.string(hint)
                noun.trace = suru.trace
                noun.trace.push_back(Step("〜する", "する turns this noun into a verb.").group)
                return promote(noun)
            }
        }
        // Without a verified row, a final っ can mark a clipped utterance. Never
        // swallow the start of a following word or a scan truncated at its limit.
        if let next = rest.unicodeScalars.first, "ーっッぁぃぅぇぉ".unicodeScalars.contains(next),
           let kana = top.unicodeScalars.last, (0x3041...0x30ff).contains(kana.value) {
            var ending = (hint ?? scan).dropFirst(top.count)
            if hint == nil, next == "ー", top.utf16.count >= 2, kana.value <= 0x3096 {
                let marks = ending.prefix(while: { $0 == "ー" })
                if let after = ending.dropFirst(marks.count).unicodeScalars.first, after != "ッ",
                   after.properties.isIdeographic || (0x30A1...0x30FA).contains(after.value) {
                    ending = marks
                }
            }
            if !ending.isEmpty, ending.count <= 4, hint != nil || complete || ending.count < rest.count,
               ending.allSatisfy({ "ーっッ".contains($0) }) || drawnOut(ending, after: top.last),
               hint != nil || canEmphasize(first, top: top, ending: ending) {
                let label = Step("〜" + ending, ending.first == "っ" || ending.first == "ッ"
                    ? "The final sound is cut short for emphasis."
                    : "The final sound is drawn out for emphasis.")
                return promote(extending(first, to: top + ending, steps: [label]))
            }
        }
        if let hint, hint.count > top.count {
            let ending = String(hint.dropFirst(top.count))
            if ending == "な", let verb = hits.first(where: {
                matched($0) == top && $0.trace.isEmpty && cxxStringToSwift($0.term.rules)
                    .split(separator: " ").contains { ["v1", "v5", "vk", "vs"].contains($0) }
            }) {
                return promote(extending(verb, to: hint, steps: [
                    Step("〜な", "After a dictionary-form verb, な can express a prohibition.")
                ]))
            }
            if top == "だ" || top == "です" {
                let meanings = ["ね": "Seeks agreement.", "よ": "Emphasizes information for the listener.",
                                "ぞ": "Adds force to an assertion.", "な": "Expresses reflection or emphasis.",
                                "よね": "Asks the listener to confirm an assertion."]
                if let meaning = meanings[ending],
                   let copula = hits.first(where: { matched($0) == top && expression($0) == top }) {
                    return promote(extending(copula, to: hint, steps: [Step("〜" + ending, meaning)]))
                }
            }
        }
        if let expected = suruTransform(top, rest: rest, hint: hint) {
            func verified(_ row: LookupResult) -> Bool {
                matched(row) == top && expression(row) == "する" && trace(row).first == expected
            }
            if let verb = hits.first(where: verified) ?? lookup(top).first(where: verified) {
                return promote(verb)
            }
        }
        if hint == nil || (hint?.count ?? 0) > top.count,
           let spoken = spoken(top: top, rest: rest, complete: complete, hits: hits, lookup: lookup),
           hint == nil || matched(spoken) == hint {
            return promote(spoken)
        }
        if hint == nil, let suffix = ending(top: top, rest: rest, complete: complete, hits: hits) {
            return promote(suffix)
        }
        if hint == nil, let ending = grammarEnding(complete: complete, precedingText: precedingText,
                                                    top: top, scan: scan, hits: hits) {
            return promote(ending)
        }
        if hint == nil, let preferred = preferredForm(top: top, scan: scan, hits: hits) {
            return promote(preferred)
        }
        if hint == nil, let candidate = JapaneseBoundary.shared?.select(
            scan: scan, precedingText: precedingText, top: top, hits: hits, lookup: lookup
        ) {
            return promote(candidate)
        }
        if hint == nil, first.trace.isEmpty, let form = grammarForm(top: top, scan: scan, hits: hits) {
            return promote(form)
        }
        return hits
    }

    /// A literal homophone like 以内 can hide いる + negative. Require an actual
    /// analysis for the same surface, retaining that entry's own headword and trace.
    private static func preferredForm(top: String, scan: String, hits: [LookupResult]) -> LookupResult? {
        var form = top
        let lemma: String
        switch top {
        case "んだ", "んです", "じゃない":
            guard let expressionRow = hits.first(where: {
                matched($0) == top && expression($0) == top && $0.trace.isEmpty
            }) else { return nil }
            let gloss = top == "じゃない" ? "Conversational contraction of ではない."
                : top == "んだ" ? "Contraction of the explanatory のだ." : "Polite contraction of the explanatory のです."
            return extending(expressionRow, to: top, steps: [Step("〜" + top, gloss)])
        case "したん", "したんで":
            form = "した"
            lemma = "する"
        case "した", "して", "したい", "したら", "したり", "しない", "しよう", "すれば", "します":
            lemma = "する"
        case "いた", "いて", "いない", "いれば", "います":
            lemma = "いる"
        case "きた", "きて", "きてる", "こない":
            lemma = "来る"
        case "できた", "できて", "できれば":
            lemma = "出来る"
        case "行った", "行って", "行ってた", "行ってる", "行っている":
            guard hits.first?.trace.isEmpty == true else { return nil }
            lemma = "行く"
        case "やった", "やって":
            lemma = "やる"
        case "だった", "だったら", "だろう":
            guard let copula = hits.first(where: {
                matched($0) == "だ" && expression($0) == "だ" && $0.trace.isEmpty
            }) else { return nil }
            let gloss = top == "だった" ? "Plain past of the copula だ."
                : top == "だったら" ? "Conditional of だ. If that is the case."
                : "Tentative judgment or a request for confirmation."
            return extending(copula, to: top, steps: [Step("〜" + top, gloss)])
        default: return nil
        }
        for row in hits where matched(row) == form && expression(row) == lemma && !row.trace.isEmpty {
            if trace(row) == ["continuative"] { continue }
            let tail = String(scan.dropFirst(form.count))
            return extended(row, top: form, rest: tail, hint: nil) ?? row
        }
        return nil
    }

    private static func suruTransform(_ top: String, rest: String, hint: String?) -> String? {
        let label: String
        let context: [String]
        switch top {
        case "しない": (label, context) = ("negative", ["で", "と", "よう", "こと", "んだ", "です", "ほう"])
        case "した": (label, context) = ("-た", ["こと", "ほう", "方が", "んだ", "んです", "のに", "あと"])
        case "して": (label, context) = ("-て", ["ほしい", "欲しい", "ください", "下さい", "もいい", "もら", "くれ"])
        case "したい": (label, context) = ("-たい", ["です", "んだ", "と思", "こと", "のに"])
        case "しよう": (label, context) = ("volitional", ["と", "か", "ぜ", "よ", "ね"])
        default: return nil
        }
        return hint == top || context.contains(where: rest.hasPrefix) ? label : nil
    }

    static func extended(_ hit: LookupResult, top: String, rest: String, hint: String?) -> LookupResult? {
        let names = trace(hit)
        let separate = top == hint
        func extend(_ extra: String, _ step: Step, replacing count: Int = 0) -> LookupResult {
            extending(hit, to: top + extra, steps: [step], replacing: count)
        }
        func obligation(_ tail: String) -> String? {
            ["いけません", "なりません", "いけない", "ならない"].first(where: tail.hasPrefix)
        }
        func duty(_ ending: String) -> Step {
            Step("〜" + ending, "With a negative conditional, expresses an obligation to do something.")
        }
        if top.hasSuffix("なく"), rest.hasPrefix("たって"), names.starts(with: ["-く", "negative"]) {
            return extend("たって", Step("〜なくたって", "Informal なくても, even without doing."), replacing: 1)
        }
        if top.hasSuffix("なく"), names.starts(with: ["-く", "negative"]),
           let suffix = ["っちゃ", "ちゃ"].first(where: rest.hasPrefix) {
            let conditional = Step("〜なく" + suffix, "Contraction of なくては. Often implies “have to” on its own.")
            if let tail = obligation(String(rest.dropFirst(suffix.count))) {
                return extending(hit, to: top + suffix + tail, steps: [duty(tail), conditional], replacing: 1)
            }
            return extend(suffix, conditional, replacing: 1)
        }
        if top.hasSuffix("く"), names.first == "-く", rest.hasPrefix("って") {
            return extend("って", Step("〜くって", "Colloquial connective form of an い-adjective, like くて."), replacing: 1)
        }
        guard !separate else { return nil }
        if (top.hasSuffix("なきゃ") || top.hasSuffix("なければ")), names.contains("negative"),
           names.contains("-ば"), let ending = obligation(rest) {
            return extend(ending, duty(ending))
        }
        if top.hasSuffix("ない"), names.first == "negative" {
            if rest.hasPrefix("で"), !["です", "でし", "では", "でも"].contains(where: rest.hasPrefix) {
                if rest.hasPrefix("でください") {
                    return extend("でください", Step("〜ないでください", "Polite request not to do something."))
                }
                if rest.hasPrefix("でくれ"), !["でくれる", "でくれた", "でくれて"].contains(where: rest.hasPrefix) {
                    return extend("でくれ", Step("〜ないでくれ", "Direct request not to do something."))
                }
                return extend("で", Step("〜ないで", "Without doing something, or a negative request."))
            }
            if rest.hasPrefix("と"), let tail = obligation(String(rest.dropFirst())) {
                return extending(hit, to: top + "と" + tail, steps: [
                    duty(tail), Step("〜ないと", "If one does not.")
                ])
            }
            if rest.hasPrefix("と"), hint == top + "と" {
                return extend("と", Step("〜ないと", "If one does not. Often implies “must” when the consequence is left unsaid."))
            }
        }
        if top.hasSuffix("ず"), names.first == "-ず", rest.hasPrefix("に") {
            return extend("に", Step("〜ずに", "Without doing something."), replacing: 1)
        }
        if names.first == "-ば", top.hasSuffix("ば"), rest.hasPrefix("いい"), hint == nil || hint == top + "いい" {
            return extend("いい", Step("〜ばいい", "Suggests what someone should do, or asks for advice."))
        }
        if names.first == "-て", top.hasSuffix("て") || top.hasSuffix("で") {
            if let ending = ["もいい", "ほしい", "欲しい"].first(where: rest.hasPrefix),
               hint == nil || hint == top + ending {
                return extend(ending, Step("〜て" + ending, ending == "もいい"
                    ? "Gives or asks for permission." : "Expresses a wish for someone to do something."))
            }
            if rest.hasPrefix("も"), hint == top + "も" {
                return extend("も", Step("〜ても／でも", "Even if, or even though."))
            }
            if let ending = ["はいけません", "はいけない"].first(where: rest.hasPrefix) {
                return extend(ending, Step("〜" + top.suffix(1) + ending, "Prohibition. One must not do this."))
            }
        }
        if names.first == "continuative", let stem = ["やす", "にく", "づら"].first(where: rest.hasPrefix) {
            let ease = Step("〜" + stem + "い", stem == "やす" ? "Easy to do." : "Difficult to do.")
            let endings = [
                ("くなかった", "Negative past."), ("かった", "Past."), ("くない", "Negative."),
                ("くて", "Connective form."), ("ければ", "Conditional."), ("い", ""), ("く", "Adverbial form.")
            ]
            let ending = rest.dropFirst(stem.count)
            for (suffix, meaning) in endings where ending.hasPrefix(suffix) {
                let steps = suffix == "い" ? [ease] : [Step("〜" + suffix, meaning), ease]
                return extending(hit, to: top + stem + suffix, steps: steps)
            }
        }
        return nil
    }
}
