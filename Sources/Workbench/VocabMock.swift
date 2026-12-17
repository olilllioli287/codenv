enum VocabMock {
    static let deck = VocabDeck(id: "coding", name: "程式設計", source: "mock", cards: [
        card("array", "/əˈreɪ/", "陣列", "Store the scores in an array.", "把分數存進陣列。"),
        card("loop", "/luːp/", "迴圈", "The loop runs twice.", "這個迴圈執行兩次。"),
        card("variable", "/ˈveriəbəl/", "變數", "Give the variable a clear name.", "給變數取個清楚的名字。"),
        card("branch", "/bræntʃ/", "分支", "Create a branch for this fix.", "為這次修正建立分支。"),
        card("cache", "/kæʃ/", "快取", "The cache holds recent results.", "快取保存近期的結果。")
    ])

    private static func card(_ word: String, _ ipa: String, _ meaning: String,
                             _ en: String, _ zh: String) -> VocabCard {
        VocabCard(id: word, word: word, phonetic: ipa, partOfSpeech: "n.", meaning: meaning,
                  examples: [VocabExample(en: en, zh: zh)])
    }
}
