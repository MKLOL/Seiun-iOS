// SPDX-License-Identifier: GPL-3.0-or-later

import CHoshiDicts
import Foundation

nonisolated extension JapaneseTap {
    /// Productive suffixes. Retain the dictionary entry and native inflection
    /// behind each added step. This path never queries another dictionary.
    static func ending(top: String, rest: String, complete: Bool, hits: [LookupResult]) -> LookupResult? {
        guard let initial = rest.unicodeScalars.first, "んのこへ子達た円本後前間号かだなで年に".unicodeScalars.contains(initial),
              let first = hits.first else { return nil }
        if initial == "だ" || initial == "な" || initial == "で" {
            return predicate(top: top, rest: rest, complete: complete, hits: hits)
        }
        if initial == "に" {
            guard top.utf16.count >= 2, ["に行", "に来", "にいく", "にきた"].contains(where: rest.hasPrefix) else { return nil }
            for row in hits {
                guard matched(row) == top else { break }
                if trace(row) == ["continuative"], !expression(row).isEmpty {
                    return extending(row, to: top + "に", steps: [Step("目的のに", "に marks the purpose of going or coming.")])
                }
            }
            return nil
        }
        if rest.hasPrefix("から"), top.hasSuffix("て") || top.hasSuffix("で"), trace(first).first == "-て" {
            return extending(first, to: top + "から", steps: [Step("〜てから", "After doing.")])
        }
        guard let suffix = suffix(top: top, rest: rest, first: first), !expression(first).isEmpty else { return nil }
        let definition: String
        switch suffix {
        case "たち", "達": definition = "Plural or group including this person."
        case "円": definition = "Amount in yen."
        case "本": definition = "Counter for long objects and certain other items."
        case "号": definition = "Issue or identifying number."
        case "間": definition = "時間 counts hours of duration."
        case "間後": definition = "That many hours later."
        case "間前": definition = "That many hours earlier."
        case "年生": definition = "Student in the indicated school year."
        case "年後": definition = "That many years later."
        case "年前": definition = "That many years earlier."
        case "前": definition = "Before this interval."
        case "のか": definition = "Explanatory の with the question particle か."
        case "後": definition = "After this interval."
        case "子": definition = "Child or young person indicated by the preceding word."
        case "へん": definition = "Approximate place or area."
        case "こと": definition = "Thing or fact, turning the preceding description into a noun."
        case "の": definition = "Nominalizing or explanatory の."
        case "か": definition = "Question marker or indefinite か after a question word."
        case "んだ": definition = "Explanatory のだ in speech."
        case "んです": definition = "Polite explanatory のです in speech."
        default: return nil
        }
        return extending(first, to: top + suffix, steps: [Step("〜" + suffix, definition)])
    }

    private static func predicate(top: String, rest: String, complete: Bool, hits: [LookupResult]) -> LookupResult? {
        // いいん is often 委員 in isolation. Require the actual adjective.
        if top == "いいん", rest.hasPrefix("だ") || rest.hasPrefix("です"),
           !rest.hasPrefix("だっ"), !rest.hasPrefix("だろ"),
           let adjective = hits.first(where: { matched($0) == "いい" && expression($0) == "いい" && $0.trace.isEmpty }) {
            let ending = rest.first == "だ" ? "んだ" : "んです"
            return extending(adjective, to: "いい" + ending, steps: [
                Step("〜" + ending, ending == "んだ" ? "Explanatory のだ in speech." : "Polite explanatory のです in speech.")
            ])
        }
        guard top.utf16.count >= 2, let c = rest.first, c != "で" else { return nil }
        if let next = rest.dropFirst().first {
            if c == "な" ? "らんっいのでにるかくさ".contains(next) : !"よねなぞわいと。！？!?…」".contains(next) {
                return nil
            }
        } else if !complete { return nil }
        if top == "はず", c == "だ", expression(hits[0]) == "筈" {
            return extending(hits[0], to: "はずだ", steps: [Step("はず＋だ", "だ states the expectation indicated by はず.")])
        }
        for hit in hits {
            guard matched(hit) == top else { break }
            guard hit.trace.isEmpty, hasTag(hit, "adj-na") else { continue }
            let lemma = expression(hit)
            switch (top, lemma) {
            case ("いや", "嫌"), ("だいじ", "大事"), ("だめ", "駄目"), ("きれい", "綺麗"), ("むり", "無理"), ("ばか", "馬鹿"):
                break
            default: if top != lemma { continue }
            }
            let meaning = c == "だ" ? "Plain predicative form of a な-adjective." : "Links a な-adjective to a noun."
            return extending(hit, to: top + String(c), steps: [Step("な形容詞＋" + String(c), meaning)])
        }
        return nil
    }

    private static func suffix(top: String, rest: String, first: LookupResult) -> String? {
        func numeral(_ s: Substring) -> Bool {
            !s.isEmpty && s.allSatisfy { $0.isWholeNumber || "一二三四五六七八九十百千万億兆半何".contains($0) }
        }
        func final() -> Bool {
            rest.dropFirst().first.map { "。？?!！…」』".contains($0) } ?? true
        }

        guard let c = rest.first else { return nil }
        switch c {
        case "た", "達":
            guard c == "達" || rest.hasPrefix("たち") else { return nil }
            switch top {
            case "僕", "ぼく", "ボク", "私", "わたし", "あたし", "オレ", "俺", "おれ", "うち", "彼", "彼女",
                 "きみ", "君", "子供", "子ども", "こども", "お前", "おまえ", "オマエ", "あなた", "あんた", "みんな":
                return c == "た" ? "たち" : "達"
            default: return nil
            }
        case "円", "本", "号":
            if c == "号", top.last == "月", numeral(top.dropLast()) { return "号" }
            guard numeral(top[...]), rest.unicodeScalars.dropFirst().first?.properties.isIdeographic != true else { return nil }
            return String(c)
        case "間":
            guard top.last == "時", numeral(top.dropLast()) else { return nil }
            return ["間後", "間前", "間"].first(where: rest.hasPrefix)
        case "年":
            return numeral(top[...]) ? ["年生", "年後", "年前"].first(where: rest.hasPrefix) : nil
        case "後", "前":
            guard let unit = top.last, "日年週分秒".contains(unit),
                  numeral(top.dropLast()), !rest.hasPrefix("後半"), !rest.hasPrefix("前半") else { return nil }
            return String(c)
        case "か":
            if top == "どっち", !rest.hasPrefix("から") { return "か" }
            if final(), !first.trace.isEmpty, ["ます", "ません", "ました", "ましょう"].contains(where: top.hasSuffix) {
                return "か"
            }
            return nil
        default: break
        }

        let koto = rest.hasPrefix("こと") && !rest.hasPrefix("ことば")
        switch top {
        case "その", "あの", "この", "どの":
            if c == "子", !rest.hasPrefix("子供"), !rest.hasPrefix("子ども") { return "子" }
            if rest.hasPrefix("へん"), !rest.hasPrefix("へんな") { return "へん" }
            return koto ? "こと" : nil
        case "そんな", "こんな", "あんな", "どんな":
            if c == "の", !rest.hasPrefix("ので"), !rest.hasPrefix("のに") { return "の" }
            return koto ? "こと" : nil
        default: break
        }

        guard top.utf16.count >= 2,
              koto || rest == "のか" || (c == "の" && final()) || rest.hasPrefix("んだ") || rest.hasPrefix("んです") else { return nil }
        // Only finite forms can supply an explanatory predicate here.
        if !first.trace.isEmpty {
            guard ["た", "ない", "てる", "でる", "たい"].contains(where: top.hasSuffix) ||
                (top.last == "だ" && trace(first).first == "-た") else { return nil }
        } else if !["いい", "じゃない", "する", "ある", "いる", "いう"].contains(top) {
            let term = expression(first)
            if koto, top.last == "い", term.last == "い", term.unicodeScalars.first?.properties.isIdeographic == true {
                return "こと"
            }
            guard top.unicodeScalars.first?.properties.isIdeographic == true, term == top,
                  let last = top.last, "いうくすつぬぶむるぐ".contains(last) else { return nil }
        }
        if koto { return "こと" }
        if c == "の" { return rest == "のか" ? "のか" : "の" }
        if rest.hasPrefix("んです") { return "んです" }
        if let after = rest.dropFirst(2).first, "ろっけか".contains(after) { return nil }
        return "んだ"
    }
}
