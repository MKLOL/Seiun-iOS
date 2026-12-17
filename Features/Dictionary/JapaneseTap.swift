// SPDX-License-Identifier: GPL-3.0-or-later

import CHoshiDicts
import CxxStdlib
import Foundation

extension LookupEngine {
    /// Keep native lookups and the occasional second query off the reader's main actor.
    @concurrent
    func lookupTapAsync(_ text: String, maxResults: Int, scanLength: Int, hint: String? = nil) async -> LookupSnapshot {
        guard scanLength > 0, maxResults > 0 else { return LookupSnapshot(results: [], styles: [:]) }
        let scan = String(text.unicodeScalars.prefix(scanLength))
        // The user limit controls what is shown. A homophone can hide the verb below that limit.
        let native = await lookupAsync(scan, maxResults: max(16, maxResults), scanLength: scanLength)
        guard !Task.isCancelled else { return native }
        let ranked = JapaneseTap.rank(scan, hint: hint, hits: native.results) { query in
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
    private struct Step {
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

    private static func matched(_ hit: LookupResult) -> String { cxxStringToSwift(hit.matched) }
    private static func expression(_ hit: LookupResult) -> String { cxxStringToSwift(hit.term.expression) }
    private static func trace(_ hit: LookupResult) -> [String] { hit.trace.map { cxxStringToSwift($0.name) } }

    /// Native order is outside-in. DictionaryEntry reverses it for the popup.
    private static func extending(_ hit: LookupResult, to surface: String, steps: [Step],
                                  replacing count: Int = 0) -> LookupResult {
        var result = hit
        result.matched = std.string(surface)
        result.trace.clear()
        for step in steps { result.trace.push_back(step.group) }
        for group in hit.trace.dropFirst(count) { result.trace.push_back(group) }
        return result
    }

    static func rank(_ scan: String, hint: String?, hits: [LookupResult],
                     lookup: (String) -> [LookupResult]) -> [LookupResult] {
        let hint = hint.flatMap { !$0.isEmpty && scan.hasPrefix($0) ? $0 : nil }
        let top = hits.first.map(matched) ?? ""
        guard scan.hasPrefix(top) else { return hits }
        func promote(_ hit: LookupResult) -> [LookupResult] {
            [hit] + hits.filter { $0.term.expression != hit.term.expression || $0.term.reading != hit.term.reading }
        }

        if scan.hasPrefix("でした"), top.count < 3,
           let copula = lookup("です").first(where: { matched($0) == "です" && expression($0) == "です" }) {
            return promote(extending(copula, to: "でした", steps: [Step("〜でした", "Polite past of です.")]))
        }

        // A clipped volitional needs both an exact lesson boundary and a native analysis.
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
        for hit in hits.prefix(while: { matched($0) == top }) where !hit.trace.isEmpty {
            if let result = extended(hit, top: top, rest: rest, hint: hint) { return promote(result) }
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
        if let hint, hint.count > top.count {
            let ending = String(hint.dropFirst(top.count))
            if ending.count <= 4, ending.allSatisfy({ "ーっッ".contains($0) }),
               let kana = top.unicodeScalars.last, (0x3041...0x30ff).contains(kana.value) {
                let label = Step("〜" + ending, ending.hasPrefix("ー")
                    ? "The final sound is drawn out for emphasis."
                    : "The final sound is cut short for emphasis.")
                return promote(extending(first, to: hint, steps: [label]))
            }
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
        return hits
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

    private static func extended(_ hit: LookupResult, top: String, rest: String, hint: String?) -> LookupResult? {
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
            if rest.hasPrefix("で"), !["です", "でした", "でしょう", "でも"].contains(where: rest.hasPrefix) {
                if rest.hasPrefix("でください") {
                    return extend("でください", Step("〜ないでください", "Polite request not to do something."))
                }
                if rest.hasPrefix("でくれ"), !["でくれる", "でくれた", "でくれて"].contains(where: rest.hasPrefix) {
                    return extend("でくれ", Step("〜ないでくれ", "Direct request not to do something."))
                }
                return extend("で", Step("〜ないで", "Without doing something, or a negative request."))
            }
            if rest.hasPrefix("と"), hint == top + "と" {
                return extend("と", Step("〜ないと", "If one does not. Often implies “must” when the consequence is left unsaid."))
            }
        }
        if top.hasSuffix("ず"), names.first == "-ず", rest.hasPrefix("に") {
            return extend("に", Step("〜ずに", "Without doing something."), replacing: 1)
        }
        if names.first == "-て", top.hasSuffix("て") || top.hasSuffix("で") {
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
