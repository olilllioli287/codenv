import Foundation

struct VocabExample: Codable, Equatable {
    let en: String
    var zh: String? = nil
    var audio: VocabAudio? = nil
}

struct VocabCard: Codable, Identifiable, Equatable {
    let id: String
    let word: String
    var phonetic: String? = nil
    var partOfSpeech: String? = nil
    let meaning: String
    let examples: [VocabExample]
    let audioPath: String?
    let senses: [VocabSense]?
    let morphemes: [VocabMorpheme]?
    let mnemonic: String?
    let audio: VocabAudio?
    let seedScore: Int?

    init(id: String, word: String, phonetic: String? = nil, partOfSpeech: String? = nil,
         meaning: String, examples: [VocabExample], audioPath: String? = nil,
         senses: [VocabSense]? = nil, morphemes: [VocabMorpheme]? = nil,
         mnemonic: String? = nil, audio: VocabAudio? = nil, seedScore: Int? = nil) {
        self.id = id
        self.word = word
        self.phonetic = phonetic
        self.partOfSpeech = partOfSpeech
        self.meaning = meaning
        self.examples = examples
        self.senses = senses
        self.morphemes = morphemes
        self.mnemonic = mnemonic
        var merged = audio
        if merged?.us == nil, let audioPath {
            merged = VocabAudio(us: audioPath, uk: merged?.uk)
        }
        self.audio = merged
        self.audioPath = self.audio?.us
        self.seedScore = seedScore
    }
}

struct VocabDeck: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let source: String
    let cards: [VocabCard]
    var cover: String? = nil
    var key: VocabDeckKey { VocabDeckKey(source: source, deckID: id) }
}

struct VocabKey: Codable, Hashable {
    let source, deckID, cardID: String
}

struct VocabItem: Identifiable, Equatable {
    let id: VocabKey
    let card: VocabCard
}

struct VocabProgress: Codable, Equatable {
    var state: VocabSRS?
    var firstReviewed: Date?
    var note = ""
    var seeded: Bool?
}

struct VocabReview: Codable, Equatable {
    let key: VocabKey
    let date: Date
    let rating: VocabRating
    let state: VocabSRS
}

struct VocabAudio: Codable, Equatable {
    var us: String?
    var uk: String?
}

struct VocabSense: Codable, Equatable {
    var pos: String?
    let meanings: [String]
}

struct VocabMorpheme: Codable, Equatable {
    let part: String
    let meaning: String
}

struct VocabDeckKey: Codable, Hashable {
    let source, deckID: String
}

struct VocabSettings: Codable, Equatable {
    var deckOrder: [VocabDeckKey] = []
    var sessionSize = 15
    var dailyLimit = 20
    var autoPlayWord: Bool? = nil

    var isAutoPlayWordEnabled: Bool {
        autoPlayWord ?? true
    }

    var isValid: Bool {
        sessionSize > 0 && dailyLimit >= 0 && Set(deckOrder).count == deckOrder.count
    }
}

struct VocabSession {
    let items: [VocabItem]
    let dailyLimitReached: Bool
}

extension VocabExample {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            en: try c.decode(String.self, forKey: .en),
            zh: try c.decodeIfPresent(String.self, forKey: .zh),
            audio: try c.decodeIfPresent(VocabAudio.self, forKey: .audio)
        )
    }
}

extension VocabCard {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            word: try c.decode(String.self, forKey: .word),
            phonetic: try c.decodeIfPresent(String.self, forKey: .phonetic),
            partOfSpeech: try c.decodeIfPresent(String.self, forKey: .partOfSpeech),
            meaning: try c.decode(String.self, forKey: .meaning),
            examples: try c.decode([VocabExample].self, forKey: .examples),
            audioPath: try c.decodeIfPresent(String.self, forKey: .audioPath),
            senses: try c.decodeIfPresent([VocabSense].self, forKey: .senses),
            morphemes: try c.decodeIfPresent([VocabMorpheme].self, forKey: .morphemes),
            mnemonic: try c.decodeIfPresent(String.self, forKey: .mnemonic),
            audio: try c.decodeIfPresent(VocabAudio.self, forKey: .audio),
            seedScore: try c.decodeIfPresent(Int.self, forKey: .seedScore)
        )
        if let seedScore, !(0...100).contains(seedScore) { throw VocabError.invalid }
        // 舊欄位即使被新版音檔取代，仍須檢查原始路徑。
        if let legacy = try c.decodeIfPresent(String.self, forKey: .audioPath),
           legacy != audioPath { throw VocabError.invalid }
    }
}

extension VocabDeck {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            name: try c.decode(String.self, forKey: .name),
            source: try c.decode(String.self, forKey: .source),
            cards: try c.decode([VocabCard].self, forKey: .cards),
            cover: try c.decodeIfPresent(String.self, forKey: .cover)
        )
    }
}

extension VocabProgress {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            state: try c.decodeIfPresent(VocabSRS.self, forKey: .state),
            firstReviewed: try c.decodeIfPresent(Date.self, forKey: .firstReviewed),
            note: try c.decode(String.self, forKey: .note),
            seeded: try c.decodeIfPresent(Bool.self, forKey: .seeded)
        )
    }
}

extension VocabAudio {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            us: try c.decodeIfPresent(String.self, forKey: .us),
            uk: try c.decodeIfPresent(String.self, forKey: .uk)
        )
    }
}

extension VocabSense {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            pos: try c.decodeIfPresent(String.self, forKey: .pos),
            meanings: try c.decode([String].self, forKey: .meanings)
        )
    }
}

extension VocabSettings {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            deckOrder: try c.decodeIfPresent([VocabDeckKey].self, forKey: .deckOrder) ?? VocabSettings().deckOrder,
            sessionSize: try c.decodeIfPresent(Int.self, forKey: .sessionSize) ?? VocabSettings().sessionSize,
            dailyLimit: try c.decodeIfPresent(Int.self, forKey: .dailyLimit) ?? VocabSettings().dailyLimit,
            autoPlayWord: try c.decodeIfPresent(Bool.self, forKey: .autoPlayWord)
        )
        guard isValid else { throw VocabError.invalid }
    }
}
