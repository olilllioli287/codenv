import AppKit
import SwiftUI

/// 單字學習畫面（呼應截圖 27.png 正面、28.png 背面）：
/// 頂端置中「N / M」＋右上 X；正面大字單字＋Enter 提示；
/// 背面顯示解釋／詞性／義項、例句英中與雙朗讀鈕、詞素表、記憶串連、三顆評分按鈕與按鍵圖例。
struct VocabStudyView: View {
    @Environment(\.uiScale) private var s
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: VocabViewModel
    @ObservedObject var store: VocabStore
    let item: VocabItem
    var onRequestCardFocus: () -> Void = {}

    @State private var isNoteExpanded = false

    private var card: VocabCard { item.card }

    private var cardSurface: Color {
        colorScheme == .dark
            ? Color(red: 0.135, green: 0.135, blue: 0.145)
            : Color(nsColor: .controlBackgroundColor)
    }

    private var cardBorder: Color {
        if model.isCardFocused {
            return colorScheme == .dark ? Color.white.opacity(0.14) : Color.accentColor.opacity(0.45)
        }
        return colorScheme == .dark ? Color.white.opacity(0.07) : Color.primary.opacity(0.08)
    }

    private var tagBackground: Color {
        colorScheme == .dark ? Color.white.opacity(0.10) : Color.primary.opacity(0.08)
    }

    private var keycapBorder: Color {
        colorScheme == .dark ? Color.white.opacity(0.22) : Color.primary.opacity(0.22)
    }

    private var morphemeBlue: Color {
        colorScheme == .dark ? Color(red: 0.37, green: 0.57, blue: 0.96) : Color.accentColor
    }

    private var displaySenses: [VocabSense] {
        if let senses = card.senses, !senses.isEmpty {
            return senses
        }
        guard !card.meaning.isEmpty else { return [] }
        return [VocabSense(pos: card.partOfSpeech, meanings: [card.meaning])]
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            if model.isFlipped {
                backBody
            } else {
                frontBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 12 * s, style: .continuous)
                .fill(cardSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12 * s, style: .continuous)
                .stroke(cardBorder, lineWidth: 1)
        )
        .padding(10 * s)
        .onChange(of: item.id) { _, _ in
            isNoteExpanded = !model.noteDraft.isEmpty
        }
        .onAppear {
            isNoteExpanded = !model.noteDraft.isEmpty
        }
    }

    // MARK: - Top Bar（置中 N / M、右上 X）

    private var topBar: some View {
        ZStack {
            Text("\(model.displayIndex) / \(model.sessionTotal)")
                .font(InterfaceFont.swiftUIFont(size: 13.5 * s, weight: .medium).monospacedDigit())
                .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))

            HStack {
                Spacer()
                Button {
                    model.exitDeck()
                    onRequestCardFocus()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13.5 * s, weight: .medium))
                        .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                        .frame(width: 28 * s, height: 28 * s)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("關閉學習畫面"))
            }
        }
        .padding(.horizontal, 18 * s)
        .padding(.top, 14 * s)
        .padding(.bottom, 8 * s)
    }

    // MARK: - Front（截圖 27.png）

    private var frontBody: some View {
        VStack(spacing: 0) {
            Spacer()

            Text(card.word)
                .font(.system(size: 56 * s, weight: .bold))
                .foregroundStyle(Color.primary.opacity(0.95))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .padding(.horizontal, 28 * s)

            Spacer()

            Button {
                model.flipToBack()
                onRequestCardFocus()
            } label: {
                HStack(spacing: 8 * s) {
                    Text(L("輸入鍵（Enter）"))
                        .font(InterfaceFont.swiftUIFont(size: 12.5 * s, weight: .medium))
                        .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                        .padding(.horizontal, 10 * s)
                        .padding(.vertical, 4 * s)
                        .background(
                            RoundedRectangle(cornerRadius: 5 * s, style: .continuous)
                                .fill(Color.primary.opacity(0.04))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5 * s, style: .continuous)
                                .stroke(keycapBorder, lineWidth: 1)
                        )
                    Text(L("看答案"))
                        .font(InterfaceFont.swiftUIFont(size: 13 * s))
                        .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.bottom, 22 * s)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Back（截圖 28.png）

    private var backBody: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16 * s) {
                    wordHeaderSection
                    if !displaySenses.isEmpty {
                        sensesSection
                    }
                    if !card.examples.isEmpty {
                        examplesSection
                    }
                    if let morphemes = card.morphemes, !morphemes.isEmpty {
                        morphemesSection(morphemes)
                    }
                    if let mnemonic = card.mnemonic, !mnemonic.isEmpty {
                        mnemonicSection(mnemonic)
                    }
                    noteSection
                    if let status = model.statusMessage {
                        Text(status)
                            .font(InterfaceFont.swiftUIFont(size: 12 * s))
                            .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 28 * s)
                .padding(.top, 8 * s)
                .padding(.bottom, 18 * s)
            }

            backFooter
        }
    }

    private var wordHeaderSection: some View {
        VStack(alignment: .leading, spacing: 4 * s) {
            Text(card.word)
                .font(.system(size: 32 * s, weight: .bold))
                .foregroundStyle(Color.primary.opacity(0.95))
                .textSelection(.enabled)
            if let phonetic = card.phonetic, !phonetic.isEmpty {
                Text(phonetic)
                    .font(InterfaceFont.swiftUIFont(size: 14 * s))
                    .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                    .textSelection(.enabled)
            }
        }
    }

    private var sensesSection: some View {
        VStack(alignment: .leading, spacing: 12 * s) {
            ForEach(Array(displaySenses.enumerated()), id: \.offset) { idx, sense in
                VStack(alignment: .leading, spacing: 8 * s) {
                    HStack(alignment: .center, spacing: 10 * s) {
                        pillBadge(L("解釋 \(idx + 1)"))
                        if let pos = sense.pos, !pos.isEmpty {
                            Text(pos)
                                .font(InterfaceFont.swiftUIFont(size: 14.5 * s, weight: .medium))
                                .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                        }
                    }
                    VStack(alignment: .leading, spacing: 4 * s) {
                        ForEach(Array(sense.meanings.enumerated()), id: \.offset) { _, meaning in
                            HStack(alignment: .firstTextBaseline, spacing: 6 * s) {
                                Text("·")
                                    .font(InterfaceFont.swiftUIFont(size: 15 * s, weight: .bold))
                                    .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                                Text(meaning)
                                    .font(InterfaceFont.swiftUIFont(size: 15 * s))
                                    .foregroundStyle(Color.primary.opacity(0.92))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
        }
    }

    private var examplesSection: some View {
        VStack(alignment: .leading, spacing: 10 * s) {
            pillBadge(L("例句"))
            VStack(alignment: .leading, spacing: 10 * s) {
                ForEach(Array(card.examples.enumerated()), id: \.offset) { _, example in
                    VStack(alignment: .leading, spacing: 6 * s) {
                        HStack(alignment: .top, spacing: 8 * s) {
                            speakerButton(help: L("朗讀英文例句")) {
                                _ = model.playExampleEnglish(example)
                                onRequestCardFocus()
                            }
                            Text(VocabTextHighlight.attributedExample(example.en, targetWord: card.word, fontSize: 14.5 * s))
                                .foregroundStyle(Color.primary.opacity(0.92))
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        if let zh = example.zh, !zh.isEmpty {
                            HStack(alignment: .top, spacing: 8 * s) {
                                speakerButton(help: L("朗讀中文翻譯")) {
                                    _ = model.playExampleChinese(example)
                                    onRequestCardFocus()
                                }
                                Text(zh)
                                    .font(InterfaceFont.swiftUIFont(size: 14.5 * s))
                                    .foregroundStyle(Color.primary.opacity(0.84))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
        }
    }

    private func morphemesSection(_ morphemes: [VocabMorpheme]) -> some View {
        let leftColumnWidth = 96 * s
        return VStack(alignment: .leading, spacing: 10 * s) {
            HStack(spacing: 0) {
                Text(L("詞素"))
                    .font(InterfaceFont.swiftUIFont(size: 14 * s, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.9))
                    .frame(width: leftColumnWidth, alignment: .center)
                Text(L("解析"))
                    .font(InterfaceFont.swiftUIFont(size: 14 * s, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.9))
                    .padding(.leading, 14 * s)
                Spacer(minLength: 0)
            }

            VStack(spacing: 8 * s) {
                ForEach(Array(morphemes.enumerated()), id: \.offset) { _, morpheme in
                    HStack(spacing: 0) {
                        Text(morpheme.part)
                            .font(InterfaceFont.swiftUIFont(size: 15 * s, weight: .medium))
                            .foregroundStyle(morphemeBlue)
                            .multilineTextAlignment(.center)
                            .frame(width: leftColumnWidth)
                            .padding(.vertical, 10 * s)
                            .background(Color.primary.opacity(colorScheme == .dark ? 0.05 : 0.04))

                        Rectangle()
                            .fill(Color.primary.opacity(0.14))
                            .frame(width: 1)

                        Text(morpheme.meaning)
                            .font(InterfaceFont.swiftUIFont(size: 14.5 * s))
                            .foregroundStyle(Color.primary.opacity(0.88))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 16 * s)
                            .padding(.vertical, 10 * s)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .background(Color.primary.opacity(colorScheme == .dark ? 0.025 : 0.02))
                    .clipShape(RoundedRectangle(cornerRadius: 20 * s, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20 * s, style: .continuous)
                            .stroke(Color.primary.opacity(0.16), lineWidth: 1)
                    )
                }
            }
        }
    }

    private func mnemonicSection(_ mnemonic: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8 * s) {
            Text("→")
                .font(InterfaceFont.swiftUIFont(size: 15 * s, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.9))
            Text(mnemonic)
                .font(InterfaceFont.swiftUIFont(size: 14.5 * s))
                .foregroundStyle(Color.primary.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(.top, 2 * s)
    }

    @ViewBuilder
    private var noteSection: some View {
        if isNoteExpanded || !model.noteDraft.isEmpty {
            VStack(alignment: .leading, spacing: 6 * s) {
                HStack {
                    Text(L("筆記"))
                        .font(InterfaceFont.swiftUIFont(size: 12 * s, weight: .medium))
                        .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                    Spacer()
                    Button(L("完成筆記")) {
                        if model.saveNote(), model.noteDraft.isEmpty {
                            isNoteExpanded = false
                        }
                        onRequestCardFocus()
                    }
                    .buttonStyle(.plain)
                    .font(InterfaceFont.swiftUIFont(size: 11.5 * s))
                    .foregroundStyle(Color.accentColor)
                }
                TextField(L("寫下聯想、用法或易錯點…"), text: $model.noteDraft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(InterfaceFont.swiftUIFont(size: 13 * s))
                    .lineLimit(2...4)
                    .disabled(store.progressLocked)
                    .onSubmit {
                        model.saveNote()
                        onRequestCardFocus()
                    }
                    .onChange(of: model.noteDraft) { _, _ in
                        model.saveNote()
                    }
            }
            .padding(.top, 4 * s)
        } else {
            Button {
                isNoteExpanded = true
            } label: {
                Label(L("新增筆記"), systemImage: "square.and.pencil")
                    .font(InterfaceFont.swiftUIFont(size: 11.5 * s))
                    .foregroundStyle(Color(nsColor: Theme.secondaryTextColor).opacity(0.75))
            }
            .buttonStyle(.plain)
            .disabled(store.progressLocked)
            .padding(.top, 2 * s)
        }
    }

    // MARK: - Footer（三按鈕＋五項按鍵圖例與 R／E）

    private var backFooter: some View {
        VStack(spacing: 14 * s) {
            HStack(spacing: 12 * s) {
                ratingButton(title: L("我會了"), rating: .good)
                ratingButton(title: L("不太熟"), rating: .hard)
                ratingButton(title: L("不記得"), rating: .again)
            }

            VocabWrapLayout(horizontalSpacing: 14 * s, verticalSpacing: 8 * s) {
                legendItem(key: "1", label: L("單字發音（美式）"), highlighted: model.selectedAccent == .us) {
                    _ = model.playWord(accent: .us)
                    onRequestCardFocus()
                }
                legendItem(key: "2", label: L("單字發音（英式）"), highlighted: model.selectedAccent == .uk) {
                    _ = model.playWord(accent: .uk)
                    onRequestCardFocus()
                }
                legendItem(key: "←", label: L("我會了"), highlighted: false, disabled: store.progressLocked) {
                    _ = model.rate(.good)
                    onRequestCardFocus()
                }
                legendItem(key: "↓", label: L("不太熟"), highlighted: false, disabled: store.progressLocked) {
                    _ = model.rate(.hard)
                    onRequestCardFocus()
                }
                legendItem(key: "→", label: L("不記得"), highlighted: false, disabled: store.progressLocked) {
                    _ = model.rate(.again)
                    onRequestCardFocus()
                }
                legendItem(key: "R", label: L("重播"), highlighted: false) {
                    _ = model.replayAudio()
                    onRequestCardFocus()
                }
                legendItem(key: "E", label: L("問 AI"), highlighted: false) {
                    _ = model.askAI()
                    onRequestCardFocus()
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 24 * s)
        .padding(.top, 12 * s)
        .padding(.bottom, 18 * s)
    }

    private func ratingButton(title: String, rating: VocabRating) -> some View {
        VocabRatingActionButton(title: title, disabled: store.progressLocked) {
            _ = model.rate(rating)
            onRequestCardFocus()
        }
    }

    private func legendItem(
        key: String,
        label: String,
        highlighted: Bool,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6 * s) {
                Text(key)
                    .font(InterfaceFont.swiftUIFont(size: 11 * s, weight: .medium))
                    .foregroundStyle(highlighted ? Color.primary.opacity(0.95) : Color(nsColor: Theme.secondaryTextColor))
                    .frame(minWidth: 22 * s, minHeight: 22 * s)
                    .padding(.horizontal, 4 * s)
                    .background(
                        RoundedRectangle(cornerRadius: 4 * s, style: .continuous)
                            .fill(highlighted ? Color.primary.opacity(0.10) : Color.primary.opacity(0.03))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4 * s, style: .continuous)
                            .stroke(highlighted ? Color.primary.opacity(0.38) : keycapBorder, lineWidth: 1)
                    )
                Text(label)
                    .font(InterfaceFont.swiftUIFont(size: 12 * s))
                    .foregroundStyle(highlighted ? Color.primary.opacity(0.9) : Color(nsColor: Theme.secondaryTextColor))
                    .fixedSize()
            }
            .opacity(disabled ? 0.45 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private func pillBadge(_ title: String) -> some View {
        Text(title)
            .font(InterfaceFont.swiftUIFont(size: 12.5 * s, weight: .medium))
            .foregroundStyle(Color.primary.opacity(0.84))
            .padding(.horizontal, 12 * s)
            .padding(.vertical, 4 * s)
            .background(Capsule().fill(tagBackground))
    }

    private func speakerButton(help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "speaker.wave.2")
                .font(.system(size: 13 * s))
                .foregroundStyle(Color(nsColor: Theme.secondaryTextColor))
                .frame(width: 20 * s, height: 20 * s)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .padding(.top, 1 * s)
    }
}

private struct VocabRatingActionButton: View {
    @Environment(\.uiScale) private var s
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let disabled: Bool
    let action: () -> Void

    @State private var isHovering = false

    private var fill: Color {
        if colorScheme == .dark {
            return isHovering ? Color.white.opacity(0.09) : Color.white.opacity(0.03)
        }
        return isHovering ? Color.primary.opacity(0.09) : Color.primary.opacity(0.03)
    }

    private var stroke: Color {
        if colorScheme == .dark {
            return isHovering ? Color.white.opacity(0.30) : Color.white.opacity(0.18)
        }
        return isHovering ? Color.primary.opacity(0.30) : Color.primary.opacity(0.18)
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(InterfaceFont.swiftUIFont(size: 14 * s, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(disabled ? 0.4 : 0.94))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11 * s)
                .background(
                    RoundedRectangle(cornerRadius: 7 * s, style: .continuous)
                        .fill(fill)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7 * s, style: .continuous)
                        .stroke(stroke, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7 * s, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovering in
            isHovering = hovering
        }
    }
}

/// 置中換行排版：寬版面單列置中、窄分欄自動折行不截斷按鍵圖例。
private struct VocabWrapLayout: Layout {
    var horizontalSpacing: CGFloat = 12
    var verticalSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        let rows = computeRows(maxWidth: maxWidth, subviews: subviews)
        let height = rows.reduce(CGFloat(0)) { partial, row in
            partial + row.height
        } + CGFloat(max(0, rows.count - 1)) * verticalSpacing
        let width = proposal.width ?? (rows.map(\.width).max() ?? 0)
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = computeRows(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX + max(0, (bounds.width - row.width) / 2)
            for item in row.items {
                let yOffset = (row.height - item.size.height) / 2
                item.subview.place(
                    at: CGPoint(x: x, y: y + yOffset),
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private struct RowItem {
        let subview: LayoutSubview
        let size: CGSize
    }

    private struct Row {
        var items: [RowItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func computeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let needed = current.items.isEmpty ? size.width : current.width + horizontalSpacing + size.width
            if !current.items.isEmpty && needed > maxWidth {
                rows.append(current)
                current = Row()
            }
            current.width = current.items.isEmpty ? size.width : current.width + horizontalSpacing + size.width
            current.height = max(current.height, size.height)
            current.items.append(RowItem(subview: subview, size: size))
        }
        if !current.items.isEmpty {
            rows.append(current)
        }
        return rows
    }
}
