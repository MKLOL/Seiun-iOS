// SPDX-License-Identifier: GPL-3.0-or-later

import CHoshiDicts
import CxxStdlib
import Foundation

/// Small fallback glossary for readers without a name dictionary. Never
/// replaces a dictionary entry that already covers the entire name and title.
nonisolated enum JapaneseNames {
    private struct Name {
        let spelling: String
        let reading: String
        let gloss: String
    }

    private static let names: [UInt16: [Name]] = {
        var index: [UInt16: [Name]] = [:]
        func add(_ spelling: String, _ reading: String, _ gloss: String) {
            guard let initial = spelling.utf16.first else { return }
            index[initial, default: []].append(Name(spelling: spelling, reading: reading, gloss: gloss))
        }
        add("順平", "じゅんぺい", "Junpei")
        add("美鶴", "みつる", "Mitsuru")
        add("アイギス", "あいぎす", "Aigis")
        add("天田", "あまだ", "Amada")
        add("荒垣", "あらがき", "Aragaki")
        add("桐条", "きりじょう", "Kirijō")
        add("友近", "ともちか", "Tomochika")
        add("コロマル", "ころまる", "Koromaru")
        add("沙織", "さおり", "Saori")
        add("岳羽", "たけば", "Takeba")
        add("ニュクス", "にゅくす", "Nyx")
        add("伊織", "いおり", "Iori")
        add("明彦", "あきひこ", "Akihiko")
        add("綾時", "りょうじ", "Ryōji")
        add("宮本", "みやもと", "Miyamoto")
        add("理緒", "りお", "Rio")
        add("風花", "ふうか", "Fūka")
        add("山岸", "やまぎし", "Yamagishi")
        add("真田", "さなだ", "Sanada")
        add("真次郎", "しんじろう", "Shinjirō")
        add("幾月", "いくつき", "Ikutsuki")
        add("健二", "けんじ", "Kenji")
        add("結子", "ゆうこ", "Yūko")
        add("タルタロス", "たるたろす", "Tartarus")
        add("エリザベス", "えりざべす", "Elizabeth")
        add("テオドア", "ておどあ", "Theodore")
        add("千尋", "ちひろ", "Chihiro")
        add("パオフゥ", "ぱおふぅ", "Baofu")
        add("克哉", "かつや", "Katsuya")
        add("達哉", "たつや", "Tatsuya")
        add("南条", "なんじょう", "Nanjō")
        add("エリー", "えりー", "Elly")
        add("マーヤ", "まーや", "Maya")
        add("天野", "あまの", "Amano")
        add("舞耶", "まや", "Maya")
        add("ギンコ", "ぎんこ", "Ginko")
        add("栄吉", "えいきち", "Eikichi")
        add("周防", "すおう", "Suō")
        add("麗子", "れいこ", "Reiko")
        add("銀次", "ぎんじ", "Ginji")
        add("須藤", "すどう", "Sudō")
        add("竜蔵", "たつぞう", "Tatsuzō")
        add("新世塾", "しんせいじゅく", "Shinseijuku")
        add("七咲", "ななさき", "Nanasaki")
        add("梨穂子", "りほこ", "Rihoko")
        add("中多", "なかた", "Nakata")
        add("梅原", "うめはら", "Umehara")
        add("森島", "もりしま", "Morishima")
        add("絢辻", "あやつじ", "Ayatsuji")
        add("紗江", "さえ", "Sae")
        add("美也", "みや", "Miya")
        add("桜井", "さくらい", "Sakurai")
        add("棚町", "たなまち", "Tanamachi")
        add("正吉", "まさよし", "Masayoshi")
        add("藤崎", "ふじさき", "Fujisaki")
        add("詩織", "しおり", "Shiori")
        add("紐緒", "ひもお", "Himō")
        add("結奈", "ゆいな", "Yuina")
        add("美樹原", "みきはら", "Mikihara")
        add("如月", "きさらぎ", "Kisaragi")
        add("未緒", "みお", "Mio")
        add("虹野", "にじの", "Nijino")
        add("沙希", "さき", "Saki")
        add("清川", "きよかわ", "Kiyokawa")
        add("早乙女", "さおとめ", "Saotome")
        add("優美", "ゆみ", "Yumi")
        add("好雄", "よしお", "Yoshio")
        add("外井", "そとい", "Sotoi")
        add("雪之丞", "ゆきのじょう", "Yukinojō")
        add("古式", "こしき", "Koshiki")
        add("伊集院", "いじゅういん", "Ijūin")
        add("片桐", "かたぎり", "Katagiri")
        add("彩子", "あやこ", "Ayako")
        add("朝日奈", "あさひな", "Asahina")
        add("魅羅", "みら", "Mira")
        add("大神", "おおがみ", "Ōgami")
        add("一郎", "いちろう", "Ichirō")
        add("真宮寺", "しんぐうじ", "Shingūji")
        add("神崎", "かんざき", "Kanzaki")
        add("カンナ", "かんな", "Kanna")
        add("アイリス", "あいりす", "Iris")
        add("マリア", "まりあ", "Maria")
        add("紅蘭", "こうらん", "Kōran")
        add("米田", "よねだ", "Yoneda")
        add("藤枝", "ふじえだ", "Fujieda")
        add("華撃団", "かげきだん", "Combat Revue")
        add("帝撃", "ていげき", "Imperial Combat Revue (abbreviation)")
        add("光武", "こうぶ", "Kōbu")
        add("翔鯨丸", "しょうげいまる", "Shōgeimaru")
        add("ちよ", "ちよ", "Chiyo")
        add("しず", "しず", "Shizu")
        add("のび", "のび", "Nobi")
        add("セワシ", "せわし", "Sewashi")
        add("のび太", "のびた", "Nobita")
        add("ドラえもん", "どらえもん", "Doraemon")
        add("ジャイアン", "じゃいあん", "Gian")
        add("スネ夫", "すねお", "Suneo")
        add("ドラミ", "どらみ", "Dorami")
        add("出木杉", "できすぎ", "Dekisugi")
        add("のび助", "のびすけ", "Nobisuke")
        add("野比", "のび", "Nobi")
        add("剛田", "ごうだ", "Gōda")
        add("ジャイ子", "じゃいこ", "Jaiko")
        add("アーニャ", "あーにゃ", "Anya")
        add("ロイド", "ろいど", "Loid")
        add("フォージャー", "ふぉーじゃー", "Forger")
        add("フランキー", "ふらんきー", "Franky")
        add("ユーリ", "ゆーり", "Yuri")
        add("ベッキー", "べっきー", "Becky")
        add("ダミアン", "だみあん", "Damian")
        add("ヘンダーソン", "へんだーそん", "Henderson")
        add("ヨル", "よる", "Yor")
        add("イーデン", "いーでん", "Eden")
        add("エミール", "えみーる", "Emile")
        add("ドノバン", "どのばん", "Donovan")
        add("デズモンド", "でずもんど", "Desmond")
        add("シルヴィア", "しるゔぃあ", "Sylvia")
        add("ブライア", "ぶらいあ", "Briar")
        add("真琴", "まこと", "Makoto")
        add("千夏", "ちなつ", "Chinatsu")
        add("木幡", "こわた", "Kowata")
        add("倉本", "くらもと", "Kuramoto")
        add("犬養", "いぬかい", "Inukai")
        add("チト", "ちと", "Chito")
        add("杏子", "あんず", "Anzu")
        add("風香", "ふうか", "Fūka")
        add("恵那", "えな", "Ena")
        add("よつば", "よつば", "Yotsuba")
        add("みうら", "みうら", "Miura")
        add("綾瀬", "あやせ", "Ayase")
        add("木村", "きむら", "Kimura")
        add("黒沢", "くろさわ", "Kurosawa")
        add("谷崎", "たにざき", "Tanizaki")
        add("にゃも", "にゃも", "Nyamo")
        add("神楽", "かぐら", "Kagura")
        add("西表島", "いりおもてじま", "Iriomote Island")
        add("芹沢", "せりざわ", "Serizawa")
        add("イゴール", "いごーる", "Igor")
        add("平賀", "ひらが", "Hiraga")
        add("末光", "すえみつ", "Suemitsu")
        add("リサ", "りさ", "Lisa")
        add("塚原", "つかはら", "Tsukahara")
        add("珠閒瑠", "すまる", "Sumaru")
        add("千鶴", "ちづる", "Chizuru")
        add("西脇", "にしわき", "Nishiwaki")
        add("月光館", "げっこうかん", "Gekkōkan")
        add("ニャルラトホテプ", "にゃるらとほてぷ", "Nyarlathotep")
        add("松岡", "まつおか", "Matsuoka")
        add("タカヤ", "たかや", "Takaya")
        add("ベルベットルーム", "べるべっとるーむ", "Velvet Room")
        add("屋久島", "やくしま", "Yakushima")
        add("ポロニアンモール", "ぽろにあんもーる", "Paulownia Mall")
        add("牧村", "まきむら", "Makimura")
        add("水野", "みずの", "Mizuno")
        add("フィレモン", "ふぃれもん", "Philemon")
        add("小田桐", "おだぎり", "Odagiri")
        add("鳥海", "とりうみ", "Toriumi")
        add("長谷川", "はせがわ", "Hasegawa")
        add("杏奈", "あんな", "Anna")
        add("ストレガ", "すとれが", "Strega")
        add("ジニー", "じにー", "Ginny")
        add("トリッシュ", "とりっしゅ", "Trish")
        add("高橋", "たかはし", "Takahashi")
        add("田中", "たなか", "Tanaka")
        add("江戸川", "えどがわ", "Edogawa")
        add("麻希", "まき", "Maki")
        add("竜也", "たつや", "Tatsuya")
        add("杉本", "すぎもと", "Sugimoto")
        add("壬氏", "じんし", "Jinshi")
        add("猫猫", "まおまお", "Maomao")
        add("神取", "かんどり", "Kandori")
        add("神木", "かみき", "Kamiki")
        add("秋成", "あきなり", "Akinari")
        add("望美", "のぞみ", "Nozomi")
        add("美浜", "みはま", "Mihama")
        return index
    }()

    private static func katakana(_ unit: Unicode.Scalar) -> Bool {
        (0x30A1...0x30FA).contains(unit.value) || unit == "ー"
    }

    // One-kanji given names only confirm the preceding family name.
    private static let families: [Unicode.Scalar: String] = [
        "逢": "七咲", "詞": "絢辻", "薫": "棚町", "乾": "天田",
        "愛": "美樹原", "望": "清川", "桜": "真宮寺", "圭": "倉本"
    ]

    static func match(_ scan: String, native: String) -> LookupResult? {
        guard let initial = scan.utf16.first, let options = names[initial] else { return nil }
        var winner: Name?
        for name in options where scan.hasPrefix(name.spelling) {
            // Common phrases that would otherwise cross a word boundary.
            if ["にゃもう", "にゃもっと", "にゃもの", "中多く", "中多い", "セワシい"].contains(where: scan.hasPrefix) { continue }
            let length = name.spelling.utf16.count
            guard length > (winner?.spelling.utf16.count ?? 0) else { continue }
            let tail = scan.dropFirst(name.spelling.count)
            if let next = tail.unicodeScalars.first {
                // Avoid the beginning of a longer loanword or kanji compound.
                if katakana(next), name.spelling.unicodeScalars.last.map(katakana) == true { continue }
                if next.properties.isIdeographic, !"君様殿達姉兄家氏嬢".unicodeScalars.contains(next),
                   !tail.hasPrefix("先生"), !tail.hasPrefix("先輩"),
                   !tail.hasPrefix("隊長"), !tail.hasPrefix("大佐"), families[next] != name.spelling,
                   let nextInitial = tail.utf16.first,
                   names[nextInitial]?.contains(where: { tail.hasPrefix($0.spelling) }) != true { continue }
            }
            winner = name
        }
        guard let name = winner else { return nil }
        let remainder = scan.dropFirst(name.spelling.count)
        let suffix = ["ちゃん", "くん", "さん", "さま"].first {
            remainder.hasPrefix($0) && !($0 == "ちゃん" && remainder.hasPrefix("ちゃんと"))
        }
        if suffix == nil, ["しず", "のび", "ちよ"].contains(name.spelling) { return nil }
        let surface = name.spelling + (suffix ?? "")
        guard native.utf16.count < surface.utf16.count else { return nil }

        var result = LookupResult()
        result.matched = std.string(surface)
        result.deinflected = std.string(name.spelling)
        result.term.expression = result.deinflected
        if let suffix {
            let description: String
            switch suffix {
            case "ちゃん": description = "Affectionate or familiar name suffix."
            case "くん": description = "Familiar suffix for a peer or junior."
            case "さま": description = "Highly respectful name suffix."
            default: description = "Polite name suffix."
            }
            result.trace.push_back(JapaneseTap.Step("〜" + suffix, description).group)
        }
        result.term.reading = std.string(name.reading)
        var definition = GlossaryEntry()
        definition.dict_name = std.string("Proper names")
        definition.glossary = std.string(name.gloss)
        result.term.glossaries.push_back(definition)
        return result
    }
}
